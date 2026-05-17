# 📘 Bharat Skies — Enterprise Runbook

**Project:** Bharat Skies — Real-Time India Weather Forecast  
**Infrastructure:** AWS EKS (ap-south-1) | Free Tier Optimized  
**Stack:** React → Docker → ECR → EKS (Private Nodes) → ALB (Public)  
**Last Updated:** 2025

---

## Table of Contents

1. [Architecture Overview](#1-architecture-overview)
2. [Prerequisites & Tools](#2-prerequisites--tools)
3. [AWS Account Setup](#3-aws-account-setup)
4. [Terraform State Bootstrap](#4-terraform-state-bootstrap)
5. [Terraform: Deploy Infrastructure](#5-terraform-deploy-infrastructure)
6. [Build & Push Docker Image to ECR](#6-build--push-docker-image-to-ecr)
7. [Install AWS Load Balancer Controller](#7-install-aws-load-balancer-controller)
8. [Deploy to Kubernetes](#8-deploy-to-kubernetes)
9. [GitHub Actions CI/CD Setup](#9-github-actions-cicd-setup)
10. [Verify Deployment](#10-verify-deployment)
11. [Monitoring & Observability](#11-monitoring--observability)
12. [Cost Optimization (Free Tier)](#12-cost-optimization-free-tier)
13. [Troubleshooting Guide](#13-troubleshooting-guide)
14. [Rollback Procedures](#14-rollback-procedures)
15. [Cleanup / Destroy](#15-cleanup--destroy)

---

## 1. Architecture Overview

```
Internet
    │
    ▼
┌─────────────────────────────────────────────────────┐
│              AWS ap-south-1 (Mumbai)                 │
│                                                      │
│  ┌─────────────── VPC (10.0.0.0/16) ─────────────┐  │
│  │                                                 │  │
│  │  PUBLIC SUBNETS (ALB lives here)               │  │
│  │  ┌───────────────┐  ┌───────────────┐          │  │
│  │  │ pub-1a        │  │ pub-1b        │          │  │
│  │  │ 10.0.101.0/24 │  │ 10.0.102.0/24│          │  │
│  │  └───────┬───────┘  └───────┬───────┘          │  │
│  │          └──────────────────┘                  │  │
│  │                   │                            │  │
│  │         ┌─────────▼─────────┐                 │  │
│  │         │  Application LB   │  ← internet-    │  │
│  │         │  (AWS ALB)        │    facing        │  │
│  │         └─────────┬─────────┘                 │  │
│  │                   │                            │  │
│  │  PRIVATE SUBNET (EKS Nodes — no public IP)     │  │
│  │  ┌─────────────────────────────────────────┐  │  │
│  │  │ priv-1a  10.0.1.0/24                    │  │  │
│  │  │                                         │  │  │
│  │  │  ┌──────────┐  ┌──────────┐             │  │  │
│  │  │  │  Pod 1   │  │  Pod 2   │  (t3.medium)│  │  │
│  │  │  │  :3000   │  │  :3000   │             │  │  │
│  │  │  └──────────┘  └──────────┘             │  │  │
│  │  │                   │ NAT Gateway          │  │  │
│  │  └───────────────────┼─────────────────────┘  │  │
│  └─────────────────────────────────────────────────┘  │
│                         │                              │
│                    ECR Registry                        │
└────────────────────────────────────────────────────────┘

GitHub → CI/CD → ECR → EKS Rolling Deploy
```

**Key Design Decisions:**
- EKS nodes in **private subnet only** — no public IP, protected from direct internet access
- ALB in **2 public subnets** across AZs — required by AWS for load balancer redundancy
- **Single NAT Gateway** — cost saving for free tier (outbound traffic from nodes)
- KMS encryption on EKS secrets
- IRSA (IAM Roles for Service Accounts) — zero AWS credentials in pods

---

## 2. Prerequisites & Tools

### Required tools — install all before starting

| Tool | Version | Install |
|------|---------|---------|
| AWS CLI | v2.x | `brew install awscli` / [aws.amazon.com/cli](https://aws.amazon.com/cli/) |
| Terraform | >= 1.6.0 | `brew install terraform` / [terraform.io](https://developer.hashicorp.com/terraform/install) |
| kubectl | >= 1.29 | `brew install kubectl` |
| helm | >= 3.x | `brew install helm` |
| Docker | >= 24.x | [docker.com](https://www.docker.com/products/docker-desktop/) |
| Node.js | >= 20.x | `brew install node` |
| git | any | pre-installed on most systems |

### Verify installations

```bash
aws --version          # aws-cli/2.x.x
terraform --version    # Terraform v1.6.x
kubectl version --client
helm version
docker --version
node --version         # v20.x.x
```

---

## 3. AWS Account Setup

### 3.1 Create IAM User for Terraform

> ⚠️ **NEVER use root account credentials**

1. Go to AWS Console → IAM → Users → **Create user**
2. Username: `bharat-skies-terraform`
3. Attach policies:
   - `AmazonEKSFullAccess`
   - `AmazonEC2FullAccess`
   - `AmazonVPCFullAccess`
   - `AmazonECRFullAccess`
   - `IAMFullAccess`
   - `AmazonS3FullAccess`
   - `AmazonDynamoDBFullAccess`
   - `CloudWatchFullAccess`
   - `AWSKeyManagementServicePowerUser`

4. Go to user → **Security credentials** → **Create access key**
5. Choose "CLI" use case
6. Save the Access Key ID and Secret Access Key

### 3.2 Configure AWS CLI

```bash
aws configure
# AWS Access Key ID: YOUR_ACCESS_KEY_ID
# AWS Secret Access Key: YOUR_SECRET_ACCESS_KEY
# Default region: ap-south-1
# Default output format: json
```

### 3.3 Verify account access

```bash
aws sts get-caller-identity
# Should return your Account ID, UserID, and ARN
```

### 3.4 Get OpenWeatherMap API Key

1. Go to [openweathermap.org](https://openweathermap.org) → Sign up (free)
2. After login: **API Keys** tab → copy your default key
3. Free tier gives: 1,000 calls/day — sufficient for this app
4. **Note:** New API keys take up to 2 hours to activate

---

## 4. Terraform State Bootstrap

Before running Terraform, create the S3 bucket and DynamoDB table for remote state.

```bash
# Set your unique bucket name (must be globally unique)
BUCKET_NAME="bharat-skies-tfstate-$(aws sts get-caller-identity --query Account --output text)"

# Create S3 bucket for Terraform state
aws s3api create-bucket \
  --bucket $BUCKET_NAME \
  --region ap-south-1 \
  --create-bucket-configuration LocationConstraint=ap-south-1

# Enable versioning (allows state history and rollback)
aws s3api put-bucket-versioning \
  --bucket $BUCKET_NAME \
  --versioning-configuration Status=Enabled

# Enable server-side encryption
aws s3api put-bucket-encryption \
  --bucket $BUCKET_NAME \
  --server-side-encryption-configuration '{
    "Rules": [{
      "ApplyServerSideEncryptionByDefault": {
        "SSEAlgorithm": "AES256"
      }
    }]
  }'

# Block all public access
aws s3api put-public-access-block \
  --bucket $BUCKET_NAME \
  --public-access-block-configuration "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true"

# Create DynamoDB table for state locking
aws dynamodb create-table \
  --table-name bharat-skies-tfstate-lock \
  --attribute-definitions AttributeName=LockID,AttributeType=S \
  --key-schema AttributeName=LockID,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST \
  --region ap-south-1

echo "✅ State bucket: $BUCKET_NAME"
echo "✅ DynamoDB lock table: bharat-skies-tfstate-lock"
```

### ⚠️ Required Change

Update `terraform/environments/prod/main.tf` backend block:

```hcl
backend "s3" {
  bucket = "bharat-skies-tfstate-YOUR_ACCOUNT_ID"  # ← Your actual bucket name
  ...
}
```

---

## 5. Terraform: Deploy Infrastructure

### 5.1 Navigate to environment directory

```bash
cd terraform/environments/prod
```

### 5.2 Initialize Terraform

```bash
terraform init
# Expected output:
# Initializing the backend...
# Initializing provider plugins...
# Terraform has been successfully initialized!
```

### 5.3 Validate configuration

```bash
terraform validate
# Success! The configuration is valid.
```

### 5.4 Plan — review what will be created

```bash
terraform plan -out=tfplan
# Review the plan carefully before applying.
# Expected: ~40-50 resources to add
```

> ⏱️ **EKS cluster creation takes 12–18 minutes** — this is normal

### 5.5 Apply infrastructure

```bash
terraform apply tfplan
# Type 'yes' when prompted
```

### 5.6 Save outputs

```bash
# Save all outputs to a file
terraform output -json > tf_outputs.json

# Get individual values
EKS_CLUSTER_NAME=$(terraform output -raw eks_cluster_name)
ECR_URL=$(terraform output -raw ecr_repository_url)
VPC_ID=$(terraform output -raw vpc_id)

echo "EKS Cluster: $EKS_CLUSTER_NAME"
echo "ECR URL: $ECR_URL"
```

### 5.7 Configure kubectl

```bash
aws eks update-kubeconfig \
  --region ap-south-1 \
  --name bharat-skies-prod

# Verify connection
kubectl get nodes
# Should show your node(s) with Ready status
```

---

## 6. Build & Push Docker Image to ECR

### 6.1 Update placeholder values in source files

In `kubernetes/base/deployment.yaml`, replace:
- `YOUR_ACCOUNT_ID` → your 12-digit AWS account ID
- `YOUR_API_KEY_HERE` → your OpenWeatherMap API key
- `PUBLIC_SUBNET_ID_1,PUBLIC_SUBNET_ID_2` → from Terraform output
- `ALB_SG_ID` → security group ID for ALB (from AWS console or Terraform)

In `src/App.jsx`, replace `YOUR_OPENWEATHER_API_KEY` with your actual key (for local development only; in production it comes from the K8s Secret).

### 6.2 Authenticate Docker to ECR

```bash
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

aws ecr get-login-password --region ap-south-1 | \
  docker login --username AWS \
  --password-stdin $AWS_ACCOUNT_ID.dkr.ecr.ap-south-1.amazonaws.com

# Expected: Login Succeeded
```

### 6.3 Build and push

```bash
ECR_URL="$AWS_ACCOUNT_ID.dkr.ecr.ap-south-1.amazonaws.com/bharat-skies-weather-app"

# Build image
docker build \
  --build-arg REACT_APP_OPENWEATHER_API_KEY=YOUR_API_KEY \
  -t $ECR_URL:prod-v1.0.0 \
  -t $ECR_URL:latest \
  .

# Push both tags
docker push $ECR_URL:prod-v1.0.0
docker push $ECR_URL:latest

echo "✅ Image pushed to ECR"
```

### 6.4 Update deployment manifest image

```bash
# Replace the placeholder image with your actual ECR URL
sed -i "s|YOUR_ACCOUNT_ID.dkr.ecr.ap-south-1.amazonaws.com/bharat-skies-weather-app:latest|$ECR_URL:prod-v1.0.0|g" \
  kubernetes/base/deployment.yaml
```

---

## 7. Install AWS Load Balancer Controller

The ALB controller creates the Application Load Balancer automatically based on the Ingress resource.

### 7.1 Create IAM policy for ALB controller

```bash
curl -O https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v2.7.1/docs/install/iam_policy.json

aws iam create-policy \
  --policy-name AWSLoadBalancerControllerIAMPolicy \
  --policy-document file://iam_policy.json
```

### 7.2 Create IAM service account

```bash
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

eksctl create iamserviceaccount \
  --cluster=bharat-skies-prod \
  --namespace=kube-system \
  --name=aws-load-balancer-controller \
  --role-name AmazonEKSLoadBalancerControllerRole \
  --attach-policy-arn=arn:aws:iam::$AWS_ACCOUNT_ID:policy/AWSLoadBalancerControllerIAMPolicy \
  --approve \
  --region ap-south-1

# Note: Install eksctl if needed:
# brew install eksctl
```

### 7.3 Install controller via Helm

```bash
helm repo add eks https://aws.github.io/eks-charts
helm repo update

helm install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n kube-system \
  --set clusterName=bharat-skies-prod \
  --set serviceAccount.create=false \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set region=ap-south-1 \
  --set vpcId=$(aws ec2 describe-vpcs \
    --filters "Name=tag:Name,Values=bharat-skies-prod-vpc" \
    --query "Vpcs[0].VpcId" --output text)

# Verify controller is running
kubectl get pods -n kube-system | grep aws-load-balancer-controller
# Should show 2 pods in Running state
```

---

## 8. Deploy to Kubernetes

### 8.1 Apply all manifests

```bash
kubectl apply -f kubernetes/base/deployment.yaml

# Watch pods come up
kubectl get pods -n bharat-skies -w
# Wait until STATUS = Running
```

### 8.2 Verify all resources

```bash
# Namespace
kubectl get ns bharat-skies

# Pods
kubectl get pods -n bharat-skies

# Service
kubectl get svc -n bharat-skies

# Ingress (ALB provisioning takes 2-3 minutes)
kubectl get ingress -n bharat-skies

# HPA
kubectl get hpa -n bharat-skies
```

### 8.3 Get the ALB URL

```bash
kubectl get ingress bharat-skies-ingress -n bharat-skies \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'
```

Open the URL in your browser — the website should be live! 🎉

---

## 9. GitHub Actions CI/CD Setup

### 9.1 Push code to GitHub

```bash
git init
git add .
git commit -m "feat: initial bharat skies deployment"
git remote add origin https://github.com/YOUR_USERNAME/bharat-skies.git
git push -u origin main
```

### 9.2 Add GitHub Secrets

Go to GitHub repo → **Settings** → **Secrets and variables** → **Actions** → **New repository secret**

| Secret Name | Value |
|-------------|-------|
| `AWS_ACCESS_KEY_ID` | Your IAM user access key |
| `AWS_SECRET_ACCESS_KEY` | Your IAM user secret key |
| `OPENWEATHER_API_KEY` | Your OpenWeatherMap API key |

### 9.3 Trigger pipeline

Any push to `main` branch automatically triggers the pipeline:
- Test → Build Docker → Push ECR → Deploy EKS

Monitor at: `GitHub repo → Actions tab`

---

## 10. Verify Deployment

```bash
# Full health check script
echo "=== 🔍 Deployment Verification ==="

echo ""
echo "--- EKS Nodes ---"
kubectl get nodes -o wide

echo ""
echo "--- Pods (should be Running) ---"
kubectl get pods -n bharat-skies -o wide

echo ""
echo "--- Services ---"
kubectl get svc -n bharat-skies

echo ""
echo "--- Ingress / ALB URL ---"
kubectl get ingress -n bharat-skies

echo ""
echo "--- HPA Status ---"
kubectl get hpa -n bharat-skies

echo ""
echo "--- Recent Events ---"
kubectl get events -n bharat-skies --sort-by='.lastTimestamp' | tail -10

echo ""
echo "=== ✅ Verification Complete ==="
```

---

## 11. Monitoring & Observability

### 11.1 View pod logs

```bash
# Follow logs for all pods
kubectl logs -f -l app=bharat-skies-weather -n bharat-skies

# Logs for specific pod
POD=$(kubectl get pods -n bharat-skies -l app=bharat-skies-weather -o jsonpath='{.items[0].metadata.name}')
kubectl logs -f $POD -n bharat-skies
```

### 11.2 CloudWatch Container Insights (optional — free tier limited)

```bash
# Enable Container Insights on cluster
aws eks update-cluster-config \
  --region ap-south-1 \
  --name bharat-skies-prod \
  --logging '{"clusterLogging":[{"types":["api","audit","authenticator","controllerManager","scheduler"],"enabled":true}]}'
```

### 11.3 Useful monitoring commands

```bash
# Watch HPA scale up/down in real time
kubectl get hpa -n bharat-skies -w

# Pod resource usage
kubectl top pods -n bharat-skies

# Node resource usage
kubectl top nodes

# Describe ingress for ALB events
kubectl describe ingress bharat-skies-ingress -n bharat-skies
```

---

## 12. Cost Optimization (Free Tier)

| Resource | Config | Monthly Cost |
|----------|--------|-------------|
| EKS Control Plane | 1 cluster | ~$0.10/hr = ~$73/mo ⚠️ (not free tier) |
| EC2 Node | t3.medium × 1 | ~$0.04/hr = ~$30/mo |
| NAT Gateway | 1 single | ~$0.045/hr = ~$33/mo |
| ALB | 1 | ~$0.008/hr = ~$6/mo |
| ECR | < 500 MB | Free tier |
| S3 (state) | < 5 GB | Free tier |
| DynamoDB (lock) | On-demand | < $1/mo |

**Total estimate: ~$142/month** (EKS is not fully free tier — plan accordingly)

### Cost saving tips

1. **Delete cluster when not in use:**
   ```bash
   # Scale down to 0 nodes (saves EC2 cost, control plane still charges)
   aws eks update-nodegroup-config \
     --cluster-name bharat-skies-prod \
     --nodegroup-name bharat-skies-prod-main \
     --scaling-config minSize=0,maxSize=2,desiredSize=0 \
     --region ap-south-1
   ```

2. **Use t3.micro for testing** (change `instance_types` in `variables.tf`)

3. **Single NAT Gateway** is already configured (saves ~$66/mo vs per-AZ)

4. **AWS Free Tier credits:** New accounts get $300 credit — EKS is covered for ~2 months

---

## 13. Troubleshooting Guide

### ❌ Pods in `Pending` state

```bash
kubectl describe pod <pod-name> -n bharat-skies
# Look for: "0/1 nodes are available"
```

**Causes & Fixes:**
- **Insufficient CPU/Memory:** Node group at max capacity → increase `max_size` in Terraform
- **Node not ready:** `kubectl get nodes` → if NotReady, check node group in EC2 console
- **Taints:** `kubectl describe node <node>` → check for NoSchedule taints

### ❌ `ImagePullBackOff` or `ErrImagePull`

```bash
kubectl describe pod <pod-name> -n bharat-skies
# Look for: "Failed to pull image"
```

**Fixes:**
1. Verify ECR URL in deployment.yaml matches your actual ECR repository
2. Check node IAM role has `AmazonEC2ContainerRegistryReadOnly` policy
3. Ensure image was actually pushed:
   ```bash
   aws ecr list-images --repository-name bharat-skies-weather-app --region ap-south-1
   ```

### ❌ ALB not created / Ingress stuck

```bash
kubectl describe ingress bharat-skies-ingress -n bharat-skies
kubectl logs -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller
```

**Fixes:**
1. Verify ALB controller pods are running: `kubectl get pods -n kube-system | grep aws-load-balancer`
2. Check subnet annotations — public subnets need tag: `kubernetes.io/role/elb = 1`
3. Verify security group allows inbound 80/443 from 0.0.0.0/0
4. Check IAM policy is attached to the controller's service account

### ❌ `CrashLoopBackOff`

```bash
kubectl logs <pod-name> -n bharat-skies --previous
```

**Fixes:**
- Check environment variables are set correctly
- Verify the API key secret exists: `kubectl get secret weather-api-secrets -n bharat-skies`
- Check application logs for startup errors

### ❌ Terraform `Error: configuring Terraform AWS Provider`

```bash
# Verify credentials
aws sts get-caller-identity

# Re-configure if needed
aws configure
```

### ❌ `terraform init` backend error

```bash
# Verify S3 bucket exists
aws s3 ls | grep bharat-skies-tfstate

# Verify DynamoDB table
aws dynamodb describe-table --table-name bharat-skies-tfstate-lock --region ap-south-1
```

### ❌ kubectl `Unable to connect to server`

```bash
# Refresh kubeconfig
aws eks update-kubeconfig --region ap-south-1 --name bharat-skies-prod

# Check if cluster is running
aws eks describe-cluster --name bharat-skies-prod --region ap-south-1 --query cluster.status
```

### ❌ HPA not scaling

```bash
kubectl describe hpa bharat-skies-hpa -n bharat-skies
# If "unable to fetch metrics": Metrics Server not installed

# Install metrics server
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
```

### ❌ GitHub Actions failing

- **`Error: No credentials found`** → Check secrets `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` are set in GitHub
- **`ECR push denied`** → IAM user needs `AmazonEC2ContainerRegistryFullAccess`
- **`kubectl: command not found`** → Add `uses: azure/setup-kubectl@v3` step before kubectl commands

---

## 14. Rollback Procedures

### Manual rollback to previous image

```bash
# List available images in ECR
aws ecr list-images \
  --repository-name bharat-skies-weather-app \
  --region ap-south-1

# Update deployment to previous tag
kubectl set image deployment/bharat-skies-weather \
  weather-app=YOUR_ACCOUNT_ID.dkr.ecr.ap-south-1.amazonaws.com/bharat-skies-weather-app:prod-PREVIOUS_TAG \
  -n bharat-skies

# Watch rollout
kubectl rollout status deployment/bharat-skies-weather -n bharat-skies
```

### Kubernetes rollout undo

```bash
# View rollout history
kubectl rollout history deployment/bharat-skies-weather -n bharat-skies

# Rollback to previous revision
kubectl rollout undo deployment/bharat-skies-weather -n bharat-skies

# Rollback to specific revision
kubectl rollout undo deployment/bharat-skies-weather -n bharat-skies --to-revision=2
```

### Terraform rollback

```bash
# View state history in S3
aws s3 ls s3://bharat-skies-tfstate/prod/ --versions

# Restore previous state (replace VERSION_ID)
aws s3api copy-object \
  --bucket bharat-skies-tfstate \
  --copy-source "bharat-skies-tfstate/prod/terraform.tfstate?versionId=VERSION_ID" \
  --key prod/terraform.tfstate
```

---

## 15. Cleanup / Destroy

> ⚠️ **This permanently deletes all resources and data**

```bash
# Step 1: Delete Kubernetes resources
kubectl delete -f kubernetes/base/deployment.yaml

# Step 2: Wait for ALB to be deleted (takes 2-3 minutes)
sleep 180

# Step 3: Destroy Terraform infrastructure
cd terraform/environments/prod
terraform destroy
# Type 'yes' when prompted

# Step 4: Delete ECR images (optional)
aws ecr delete-repository \
  --repository-name bharat-skies-weather-app \
  --force \
  --region ap-south-1

# Step 5: Delete state bucket (optional — loses state history)
aws s3 rm s3://bharat-skies-tfstate --recursive
aws s3api delete-bucket --bucket bharat-skies-tfstate --region ap-south-1
aws dynamodb delete-table --table-name bharat-skies-tfstate-lock --region ap-south-1

echo "✅ All resources deleted"
```

---

## Quick Reference Card

```bash
# ── Infrastructure ──────────────────────────────────
terraform init && terraform plan && terraform apply   # Deploy infra
terraform destroy                                     # Destroy infra

# ── Kubernetes ──────────────────────────────────────
kubectl get pods -n bharat-skies                      # Pod status
kubectl logs -f -l app=bharat-skies-weather -n bharat-skies  # Logs
kubectl describe ingress bharat-skies-ingress -n bharat-skies # ALB info
kubectl get hpa -n bharat-skies                       # Autoscaler

# ── Docker / ECR ────────────────────────────────────
aws ecr get-login-password --region ap-south-1 | docker login ...  # ECR auth
docker build -t $ECR_URL:tag . && docker push $ECR_URL:tag          # Build+push

# ── Cluster ─────────────────────────────────────────
aws eks update-kubeconfig --region ap-south-1 --name bharat-skies-prod
kubectl rollout undo deployment/bharat-skies-weather -n bharat-skies  # Rollback
kubectl top pods -n bharat-skies                      # Resource usage
```

---

*Maintained by the Bharat Skies Platform Engineering Team*  
*For issues, open a GitHub issue or contact devops@bharatskies.com*
