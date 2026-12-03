# EKS Reverse Proxy

An nginx reverse proxy on Amazon EKS that routes traffic to two Ruby (Sinatra) microservices. The infrastructure is built with Terraform. The proxy is exposed through an internet-facing Network Load Balancer, and the AWS Load Balancer Controller provisions that NLB.

> **Status: work in progress.** The infrastructure and Kubernetes manifests work. The CI/CD pipeline is designed (its IAM role, OIDC trust and RBAC are already in place), but the workflow itself has not been written yet. See [Roadmap](#roadmap).

---

## Architecture

```
                         Internet
                            │
                ┌───────────▼───────────┐
                │  Network Load Balancer │  (internet-facing, target-type: ip)
                └───────────┬───────────┘
                            │
   ┌────────────────────────┼──── VPC ───────────────────────────────┐
   │  Public subnets (AZ-a, AZ-b)                                     │
   │    • Internet Gateway   • NAT Gateway (AZ-a only)                │
   │                                                                  │
   │  Private subnets (AZ-a, AZ-b) — EKS managed node group           │
   │   ┌───────────────── namespace: adam-eks-reverse-proxy ───────┐  │
   │   │                                                           │  │
   │   │   nginx (DaemonSet, 1 pod per node)                       │  │
   │   │      ├── /api/sa ──► service-a (ClusterIP :80 → :8080)    │  │
   │   │      └── /api/sb ──► service-b (ClusterIP :80 → :8080)    │  │
   │   └───────────────────────────────────────────────────────────┘  │
   └──────────────────────────────────────────────────────────────────┘

   ECR: eks-reverse-proxy-service-a, eks-reverse-proxy-service-b
```

### Request flow

1. A client calls `http://<nlb-dns>/api/sa`.
2. The NLB forwards the request straight to an nginx pod IP. This is IP target mode, and it works because the VPC CNI gives each pod a VPC IP.
3. nginx matches the `location` and proxies the request to the `service-a` ClusterIP Service.
4. kube-proxy load-balances the request to a `service-a` pod on port 8080.

---

## Repository layout

```
.
├── apps/
│   ├── service-a/          # Sinatra app, GET /api/sa
│   └── service-b/          # Sinatra app, GET /api/sb
├── helm/
│   └── aws-load-balancer-controller-values.yaml
├── k8s/
│   ├── namespace.yaml
│   ├── nginx-configmap.yaml       # nginx.conf with routing rules
│   ├── nginx-daemonset.yaml
│   ├── nginx-service.yaml         # type: LoadBalancer → NLB
│   ├── service-{a,b}-deployment.yaml
│   ├── service-{a,b}-service.yaml # ClusterIP
│   └── github-actions-rbac.yaml   # least-privilege deployer Role
└── terraform/
    ├── main.tf          # providers, VPC, subnets, IGW, NAT, route tables
    ├── eks.tf           # EKS cluster + managed node group
    ├── iam.tf           # cluster/node roles, OIDC provider, IRSA, GitHub role
    ├── data.tf          # trust & permission policy documents
    ├── ecr.tf           # ECR repositories
    ├── eks-access.tf    # EKS access entry for the CI role
    ├── variables.tf
    ├── outputs.tf
    └── policies/aws-load-balancer-controller.json
```

---

## What Terraform provisions

| Area | Resources |
|---|---|
| Network | VPC, 2 public and 2 private subnets in separate AZs, Internet Gateway, 1 NAT Gateway, public and private route tables. The subnets carry the `kubernetes.io/role/elb` and `internal-elb` tags that the LB Controller uses for subnet discovery. |
| EKS | Cluster with `API_AND_CONFIG_MAP` authentication; managed node group (2–3 × `t3.medium`) in the private subnets |
| IAM | Cluster role, node role (worker, CNI and ECR pull-only policies), IAM OIDC provider for the cluster, and an IRSA role for the AWS Load Balancer Controller |
| CI identity | IAM role for GitHub Actions, assumable only from `repo:Winy81/eks-reverse-proxy:ref:refs/heads/main` through GitHub OIDC (no long-lived keys) |
| Registry | Two ECR repositories with scan-on-push |
| Cluster access | EKS access entry mapping the GitHub Actions role to the `github-actions-deployers` Kubernetes group |

---

## Security design

**No static credentials anywhere.**

- **Pods → AWS (IRSA).** The Load Balancer Controller's ServiceAccount is annotated with an IAM role. The role's trust policy only accepts tokens whose `sub` is `system:serviceaccount:kube-system:aws-load-balancer-controller` and whose `aud` is `sts.amazonaws.com`.
- **GitHub Actions → AWS (OIDC).** The CI role is federated to `token.actions.githubusercontent.com` and restricted to the `main` branch of this repository. Its permissions are scoped to:
  - `ecr:GetAuthorizationToken`
  - push actions on the two project ECR repositories only
  - `eks:DescribeCluster` on this cluster only
- **GitHub Actions → Kubernetes (access entry + RBAC).** The CI role maps to a Kubernetes group bound to a namespaced Role. That Role can only `get`, `patch` and `update` the `service-a` and `service-b` Deployments. CI can roll out a new image but cannot create, delete or read anything else.
- **Private workloads.** Worker nodes run in private subnets. Only the NLB is public.

---

## Deployment

### Prerequisites

- An AWS account and credentials with admin rights for the initial bootstrap
- Terraform ≥ 1.5, AWS CLI v2, kubectl, Helm 3, Docker
- A GitHub OIDC identity provider (`token.actions.githubusercontent.com`) already present in the account

### 1. Infrastructure

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars   # set region, CIDRs, AZs
terraform init
terraform plan
terraform apply
```

Example `terraform.tfvars`:

```hcl
aws_region           = "eu-central-1"
project_name         = "eks-reverse-proxy"
vpc_cidr             = "10.0.0.0/16"
availability_zones   = ["eu-central-1a", "eu-central-1b"]
public_subnet_cidrs  = ["10.0.1.0/24", "10.0.2.0/24"]
private_subnet_cidrs = ["10.0.11.0/24", "10.0.12.0/24"]
```

### 2. kubeconfig

```bash
aws eks update-kubeconfig --region eu-central-1 --name eks-reverse-proxy-cluster
kubectl get nodes
```

### 3. AWS Load Balancer Controller

Fill in `vpcId` and the role ARN in `helm/aws-load-balancer-controller-values.yaml` from the Terraform outputs (`vpc_id`, `lb_controller_role_arn`). Then run:

```bash
helm repo add eks https://aws.github.io/eks-charts
helm repo update
helm install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n kube-system -f helm/aws-load-balancer-controller-values.yaml
```

### 4. Build and push images

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REGISTRY=$ACCOUNT_ID.dkr.ecr.eu-central-1.amazonaws.com

aws ecr get-login-password --region eu-central-1 \
  | docker login --username AWS --password-stdin $REGISTRY

for svc in service-a service-b; do
  docker build -t $REGISTRY/eks-reverse-proxy-$svc:latest apps/$svc
  docker push $REGISTRY/eks-reverse-proxy-$svc:latest
done
```

### 5. Kubernetes manifests

```bash
kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/
kubectl -n adam-eks-reverse-proxy get svc nginx   # wait for EXTERNAL-IP (NLB DNS)
```

### 6. Test

```bash
NLB=$(kubectl -n adam-eks-reverse-proxy get svc nginx \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')

curl http://$NLB/api/sa   # Hello from Service A!
curl http://$NLB/api/sb   # Hello from Service B!
```

### Teardown

```bash
kubectl delete -f k8s/                 # deletes the NLB first, which avoids orphaned ENIs and SGs
helm uninstall aws-load-balancer-controller -n kube-system
cd terraform && terraform destroy
```

---

## Design decisions and known trade-offs

### Why a DaemonSet for nginx?

The proxy is the cluster's entry point. A DaemonSet guarantees exactly one proxy per node, so the proxies are spread across every AZ the node group covers, and their number grows automatically with the node count. Because the NLB uses **IP target mode**, it sends traffic directly to the nginx pod IPs. There is no extra NodePort hop.

*Trade-off:* the proxy scales with node count, not with load. A Deployment with an HPA and topology spread constraints would scale on demand instead, which suits a busy entry point better.

### Single NAT Gateway (cost over availability)

One NAT Gateway in AZ-a serves both private subnets. **This is a deliberate cost saving and a single point of failure.** If AZ-a fails:

- Running pods keep serving. Inbound traffic through the NLB does not use the NAT.
- **New pods cannot start.** ECR image pulls go through the NAT, because no VPC endpoints exist.
- **IRSA credential refresh fails.** `AssumeRoleWithWebIdentity` calls the public STS endpoint.
- The LB Controller cannot call AWS APIs, and new nodes cannot join.

*Production fix:* one NAT Gateway per AZ, each with its own private route table, plus VPC endpoints for ECR (api + dkr), S3 (gateway) and STS.

### Why IRSA rather than EKS Pod Identity?

IRSA is the long-established mechanism. Most of the Load Balancer Controller's documentation and examples use it, and building it by hand (OIDC provider, trust conditions on `aud` and `sub`) shows how the trust chain works. For a new EKS-only cluster, **EKS Pod Identity** would be simpler. It needs no per-cluster OIDC provider, it uses a generic trust policy (`pods.eks.amazonaws.com`), and the same role can be reused across clusters. IRSA remains the choice for Fargate or non-EKS clusters.

### Other known shortcuts

| Shortcut | Why it is here | Production fix |
|---|---|---|
| `:latest` image tags, `MUTABLE` ECR | Simple manual flow | Tag with the Git SHA or deploy by digest, and use `IMMUTABLE` repositories |
| `replicas: 1`, no probes, no resource requests or limits | Demo workload | ≥ 2 replicas, readiness and liveness probes, requests and limits, PodDisruptionBudget |
| Public EKS API endpoint | Easy access from a laptop | Private endpoint or a restricted `public_access_cidrs` |
| Local Terraform state | Single developer | S3 backend with state locking |
| No `Gemfile.lock`, single-stage Dockerfile, runs as root | Fast iteration | Commit the lockfile, use a multi-stage build and a non-root user |
| HTTP only | Demo | TLS on the NLB (ACM) or an ALB with HTTPS |
| `nginx:stable` | Convenience | Pin a version or digest |

---

## Roadmap

- [ ] GitHub Actions workflow: OIDC login → build → push to ECR (SHA tag) → `kubectl set image` with the RBAC-limited deployer role
- [ ] Remote state (S3 + locking)
- [ ] NAT per AZ and VPC endpoints
- [ ] Probes, resource limits and HPA for the services
- [ ] Hardened Dockerfiles (multi-stage, non-root, lockfile)
- [ ] Optionally migrate the LB Controller from IRSA to EKS Pod Identity

---

## Tech stack

Terraform (AWS provider ~> 6.0) · Amazon EKS · AWS Load Balancer Controller (Helm) · NLB · ECR · IAM (IRSA, GitHub OIDC, EKS access entries) · Kubernetes RBAC · nginx · Ruby 3.4 / Sinatra · Docker
