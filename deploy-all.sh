#!/usr/bin/env bash
set -euo pipefail

export AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:-<YOUR_AWS_ACCESS_KEY_ID>}"
export AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:-<YOUR_AWS_SECRET_ACCESS_KEY>}"
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-us-east-1}"
export KUBECONFIG="${KUBECONFIG:-./kubeconfig}"
ACCOUNT_ID="${ACCOUNT_ID:-<YOUR_AWS_ACCOUNT_ID>}"

echo "=== 1. Route 53 Public Hosted Zone (srinivaskona.online) ==="
HZ_OUT=$(aws route53 create-hosted-zone --name srinivaskona.online --caller-reference "srinivaskona-$(date +%s)")
HZ_ID=$(echo "$HZ_OUT" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['HostedZone']['Id'])")
echo "HostedZoneId: $HZ_ID"
echo "$HZ_OUT" | python3 -c "import sys,json; d=json.load(sys.stdin); print('NameServers:', ', '.join(d['DelegationSet']['NameServers']))"

echo "=== 2. Import KeyPair & Create eksClusterRole ==="
aws ec2 import-key-pair --key-name node-key-pair --public-key-material fileb:///Users/sri/Documents/aws-key-pair-all/node-key-pair.pub >/dev/null
aws iam create-role --role-name eksClusterRole --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"eks.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
aws iam attach-role-policy --role-name eksClusterRole --policy-arn arn:aws:iam::aws:policy/AmazonEKSClusterPolicy

echo "=== 3. Create Secure VPC ==="
VPC_ID=$(aws ec2 create-vpc --cidr-block 10.0.0.0/16 --query 'Vpc.VpcId' --output text)
aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames '{"Value":true}'
aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-support '{"Value":true}'
aws ec2 create-tags --resources "$VPC_ID" --tags Key=Name,Value=eks-secure-vpc
echo "VPC: $VPC_ID"

IGW_ID=$(aws ec2 create-internet-gateway --query 'InternetGateway.InternetGatewayId' --output text)
aws ec2 attach-internet-gateway --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID"

PUB1=$(aws ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block 10.0.1.0/24 --availability-zone us-east-1a --query 'Subnet.SubnetId' --output text)
PUB2=$(aws ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block 10.0.2.0/24 --availability-zone us-east-1b --query 'Subnet.SubnetId' --output text)
aws ec2 modify-subnet-attribute --subnet-id "$PUB1" --map-public-ip-on-launch
aws ec2 modify-subnet-attribute --subnet-id "$PUB2" --map-public-ip-on-launch
aws ec2 create-tags --resources "$PUB1" "$PUB2" --tags Key=kubernetes.io/role/elb,Value=1

PRIV1=$(aws ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block 10.0.11.0/24 --availability-zone us-east-1a --query 'Subnet.SubnetId' --output text)
PRIV2=$(aws ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block 10.0.12.0/24 --availability-zone us-east-1b --query 'Subnet.SubnetId' --output text)
aws ec2 create-tags --resources "$PRIV1" "$PRIV2" --tags Key=kubernetes.io/role/internal-elb,Value=1

PUB_RT=$(aws ec2 create-route-table --vpc-id "$VPC_ID" --query 'RouteTable.RouteTableId' --output text)
aws ec2 create-route --route-table-id "$PUB_RT" --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW_ID" >/dev/null
aws ec2 associate-route-table --route-table-id "$PUB_RT" --subnet-id "$PUB1" >/dev/null
aws ec2 associate-route-table --route-table-id "$PUB_RT" --subnet-id "$PUB2" >/dev/null

EIP_ALLOC=$(aws ec2 allocate-address --domain vpc --query 'AllocationId' --output text)
NAT_ID=$(aws ec2 create-nat-gateway --subnet-id "$PUB1" --allocation-id "$EIP_ALLOC" --query 'NatGateway.NatGatewayId' --output text)
aws ec2 wait nat-gateway-available --nat-gateway-ids "$NAT_ID"
echo "NAT Gateway: $NAT_ID"

PRIV_RT=$(aws ec2 create-route-table --vpc-id "$VPC_ID" --query 'RouteTable.RouteTableId' --output text)
aws ec2 create-route --route-table-id "$PRIV_RT" --destination-cidr-block 0.0.0.0/0 --nat-gateway-id "$NAT_ID" >/dev/null
aws ec2 associate-route-table --route-table-id "$PRIV_RT" --subnet-id "$PRIV1" >/dev/null
aws ec2 associate-route-table --route-table-id "$PRIV_RT" --subnet-id "$PRIV2" >/dev/null

echo "=== 4. Create KMS Key & EKS Cluster demo-eks ==="
KMS_ARN=$(aws kms create-key --description "EKS Secrets Encryption Key" --query 'KeyMetadata.Arn' --output text)
sleep 10

aws eks create-cluster \
  --name demo-eks \
  --kubernetes-version 1.37 \
  --role-arn "arn:aws:iam::${ACCOUNT_ID}:role/eksClusterRole" \
  --resources-vpc-config "subnetIds=$PUB1,$PUB2,$PRIV1,$PRIV2,endpointPublicAccess=true,endpointPrivateAccess=true" \
  --logging '{"clusterLogging":[{"types":["api","audit","authenticator","controllerManager","scheduler"],"enabled":true}]}' \
  --access-config '{"authenticationMode":"API_AND_CONFIG_MAP"}' \
  --encryption-config "[{\"resources\":[\"secrets\"],\"provider\":{\"keyArn\":\"$KMS_ARN\"}}]" >/dev/null

aws eks wait cluster-active --name demo-eks
CLUSTER_SG=$(aws eks describe-cluster --name demo-eks --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text)
echo "demo-eks ACTIVE! Cluster SG: $CLUSTER_SG"

echo "=== 5. Create CloudFormation eks-cluster-stack ==="
aws cloudformation create-stack \
  --stack-name eks-cluster-stack \
  --template-url https://s3.us-west-2.amazonaws.com/amazon-eks/cloudformation/2022-12-23/amazon-eks-nodegroup.yaml \
  --capabilities CAPABILITY_IAM \
  --parameters \
    ParameterKey=ClusterName,ParameterValue=demo-eks \
    ParameterKey=ClusterControlPlaneSecurityGroup,ParameterValue="$CLUSTER_SG" \
    ParameterKey=NodeGroupName,ParameterValue=eks-demo-node \
    ParameterKey=KeyName,ParameterValue=node-key-pair \
    ParameterKey=VpcId,ParameterValue="$VPC_ID" \
    ParameterKey=Subnets,ParameterValue="$PRIV1\\,$PRIV2" \
    ParameterKey=NodeInstanceType,ParameterValue=t3.small \
    ParameterKey=NodeAutoScalingGroupMinSize,ParameterValue=1 \
    ParameterKey=NodeAutoScalingGroupMaxSize,ParameterValue=2 \
    ParameterKey=NodeAutoScalingGroupDesiredCapacity,ParameterValue=2 \
    ParameterKey=NodeVolumeSize,ParameterValue=20 >/dev/null

aws cloudformation wait stack-create-complete --stack-name eks-cluster-stack
NODE_ROLE=$(aws cloudformation describe-stacks --stack-name eks-cluster-stack --query 'Stacks[0].Outputs[?OutputKey==`NodeInstanceRole`].OutputValue' --output text)

aws eks update-kubeconfig --region us-east-1 --name demo-eks --kubeconfig "$KUBECONFIG"
aws eks create-access-entry --cluster-name demo-eks --principal-arn "$NODE_ROLE" --type EC2_LINUX >/dev/null

echo "=== 6. Install Istio with NLB ==="
istioctl install --set profile=default -y \
  --set 'components.pilot.k8s.resources.requests.cpu=100m' \
  --set 'components.pilot.k8s.resources.requests.memory=128Mi' \
  --set 'components.pilot.k8s.resources.limits.cpu=250m' \
  --set 'components.pilot.k8s.resources.limits.memory=512Mi'

kubectl annotate svc istio-ingressgateway -n istio-system service.beta.kubernetes.io/aws-load-balancer-type="nlb" --overwrite
kubectl label namespace default istio-injection=enabled --overwrite

echo "=== 7. Deploy Apps & Istio Routing ==="
cat <<EOF | kubectl apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app-nginx
spec:
  replicas: 1
  selector:
    matchLabels: {app: app-nginx}
  template:
    metadata:
      labels: {app: app-nginx}
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          ports: [{containerPort: 80}]
          resources:
            requests: {cpu: "50m", memory: "64Mi"}
            limits: {cpu: "200m", memory: "256Mi"}
---
apiVersion: v1
kind: Service
metadata:
  name: app-svc
spec:
  selector: {app: app-nginx}
  ports: [{port: 80, targetPort: 80}]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: test-nginx
spec:
  replicas: 1
  selector:
    matchLabels: {app: test-nginx}
  template:
    metadata:
      labels: {app: test-nginx}
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          ports: [{containerPort: 80}]
          resources:
            requests: {cpu: "50m", memory: "64Mi"}
            limits: {cpu: "200m", memory: "256Mi"}
---
apiVersion: v1
kind: Service
metadata:
  name: test-svc
spec:
  selector: {app: test-nginx}
  ports: [{port: 80, targetPort: 80}]
---
apiVersion: networking.istio.io/v1beta1
kind: Gateway
metadata:
  name: srinivaskona-gw
spec:
  selector: {istio: ingressgateway}
  servers:
    - port: {number: 80, name: http, protocol: HTTP}
      hosts: ["app.srinivaskona.online", "test.srinivaskona.online"]
---
apiVersion: networking.istio.io/v1beta1
kind: VirtualService
metadata:
  name: app-vs
spec:
  hosts: ["app.srinivaskona.online"]
  gateways: [srinivaskona-gw]
  http:
    - route: [{destination: {host: app-svc, port: {number: 80}}}]
---
apiVersion: networking.istio.io/v1beta1
kind: VirtualService
metadata:
  name: test-vs
spec:
  hosts: ["test.srinivaskona.online"]
  gateways: [srinivaskona-gw]
  http:
    - route: [{destination: {host: test-svc, port: {number: 80}}}]
EOF

echo "Waiting for NLB..."
for i in $(seq 1 30); do
  LB=$(kubectl get svc istio-ingressgateway -n istio-system -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
  if [[ "$LB" == *"elb.us-east-1.amazonaws.com"* || "$LB" == *"elb.amazonaws.com"* ]]; then
    echo "NLB: $LB"
    break
  fi
  sleep 5
done

aws route53 change-resource-record-sets --hosted-zone-id "$HZ_ID" --change-batch "{
  \"Changes\": [
    {\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"app.srinivaskona.online\",\"Type\":\"CNAME\",\"TTL\":60,\"ResourceRecords\":[{\"Value\":\"$LB\"}]}},
    {\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"test.srinivaskona.online\",\"Type\":\"CNAME\",\"TTL\":60,\"ResourceRecords\":[{\"Value\":\"$LB\"}]}}
  ]
}"
echo "ALL DONE!"
