# Secure EKS + Istio + Route 53 Architecture (KodeKloud AWS Playground)

## Architecture Diagram

```mermaid
flowchart TB
    User["Client / Browser"] -->|DNS Query| GoDaddy["GoDaddy DNS\n(srinivaskona.online)"]
    GoDaddy -->|NS Delegation| R53["AWS Route 53 Public Hosted Zone\napp.srinivaskona.online\ntest.srinivaskona.online"]
    R53 -->|CNAME| ELB["AWS Classic Load Balancer\n(Public Subnets)"]

    subgraph VPC["Secure VPC (10.0.0.0/16)"]
        subgraph Pub["Public Subnets (10.0.1.0/24, 10.0.2.0/24)"]
            IGW["Internet Gateway"]
            ELB
            NAT["NAT Gateway"]
        end

        subgraph Priv["Private Subnets (10.0.11.0/24, 10.0.12.0/24)"]
            subgraph EKS["Amazon EKS (demo-eks, v1.31)"]
                IGW_Pod["Istio IngressGateway\n(istio-system)"]
                Istiod["Istiod Control Plane\n(istio-system)"]
                App["app-nginx Pod\n(app-svc)"]
                Test["test-nginx Pod\n(test-svc)"]
            end
        end
    end

    ELB -->|HTTP :80| IGW_Pod
    IGW_Pod -->|Host: app.srinivaskona.online| App
    IGW_Pod -->|Host: test.srinivaskona.online| Test
    Priv -->|Outbound Internet| NAT --> IGW
```

## End-to-End Request Flow

1. **DNS Resolution**:
   - Client requests `http://app.srinivaskona.online` or `http://test.srinivaskona.online`.
   - GoDaddy delegates `srinivaskona.online` to the 4 **AWS Route 53** nameservers.
   - Route 53 resolves the `CNAME` record to the **Istio IngressGateway** AWS Load Balancer.
2. **Ingress & Service Mesh Routing**:
   - The AWS Load Balancer (in **Public Subnets**) forwards traffic to the `istio-ingressgateway` pod running on private-subnet worker nodes.
   - **Istio `Gateway` (`srinivaskona-gw`)** accepts HTTP traffic on port `80` for `app.srinivaskona.online` and `test.srinivaskona.online`.
   - **Istio `VirtualService` (`app-vs` / `test-vs`)** routes by `Host` header to `app-svc:80` or `test-svc:80`.
3. **Private Compute & Outbound Access**:
   - EKS worker nodes (`t3.small`, 2 nodes via `eks-cluster-stack` CloudFormation) run exclusively in **Private Subnets** with no public IPs.
   - Outbound image pulls and AWS API calls route through the **NAT Gateway** → **Internet Gateway**.

## Security & Best Practices Implemented

- **Network Isolation**: Worker nodes reside in private subnets (`10.0.11.0/24`, `10.0.12.0/24`); only the Load Balancer and NAT Gateway are in public subnets.
- **KMS Secrets Encryption**: Kubernetes `secrets` are envelope-encrypted at rest using an AWS KMS key.
- **Control Plane Logging**: All 5 EKS control plane log types (`api`, `audit`, `authenticator`, `controllerManager`, `scheduler`) are enabled.
- **Least-Privilege Pod Resources**: Pods run with explicit CPU/memory requests & limits (`200m` CPU / `256Mi` memory) within playground quotas.
- **Direct API Access**: EKS API endpoint configured with `endpointPublicAccess=true` and `endpointPrivateAccess=true` for direct `kubectl` access without a bastion host.

---

## Big-Picture Resource Architecture (Masked IDs)

```mermaid
flowchart TB
    Internet["Internet / Client\napp.srinivaskona.online\ntest.srinivaskona.online"] -->|DNS| GoDaddy["GoDaddy NS Delegation\nns-752 / ns-1182 / ns-1623 / ns-244"]
    GoDaddy -->|HostedZone Z08381081P...| R53["AWS Route 53\nCNAME -> NLB"]

    subgraph AWS["AWS Account 9054181061... (us-east-1)"]
        subgraph VPC["VPC vpc-0ff070... (10.0.0.0/16)"]
            subgraph Pub["Public Subnets (10.0.1.0/24, 10.0.2.0/24)"]
                IGW["Internet Gateway"]
                NLB["Network Load Balancer\nacc55d7286..."]
                NAT["NAT Gateway\nnat-0ee8ed..."]
            end

            subgraph Priv["Private Subnets (10.0.11.0/24, 10.0.12.0/24)"]
                subgraph EKS["EKS demo-eks (v1.31) | SG sg-014b79d..."]
                    Istio["Istio IngressGateway + Istiod\n(istio-system)"]
                    App["app-nginx (2/2)\napp-svc:80"]
                    Test["test-nginx (2/2)\ntest-svc:80"]
                end
                N1["Worker Node 1 (t3.small)\nip-10-0-11..."]
                N2["Worker Node 2 (t3.small)\nip-10-0-12..."]
            end
        end

        KMS["KMS Key (Secrets Encryption)"]
        CFN["CloudFormation\neks-cluster-stack"]
        IAM["IAM Role\neksClusterRole"]
    end

    R53 -->|Port 80| NLB
    NLB -->|TCP Pass-through| Istio
    Istio -->|app-vs| App
    Istio -->|test-vs| Test
    Priv -->|Outbound| NAT --> IGW
    KMS -.->|Envelope Encryption| EKS
    CFN -.->|Provisions| N1 & N2
    IAM -.->|Service Role| EKS
```
