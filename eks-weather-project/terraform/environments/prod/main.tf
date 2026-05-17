###############################################################################
# BHARAT SKIES — Production Infrastructure
# Region: ap-south-1 (Mumbai) | Free Tier Optimized | Enterprise Grade
###############################################################################

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.24"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.12"
    }
  }

  backend "s3" {
    bucket         = "bharat-skies-tfstate"     # Change to your bucket name
    key            = "prod/terraform.tfstate"
    region         = "ap-south-1"
    encrypt        = true
    dynamodb_table = "bharat-skies-tfstate-lock" # DynamoDB for state locking
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "bharat-skies"
      Environment = "production"
      ManagedBy   = "terraform"
      Owner       = var.team_email
    }
  }
}

###############################################################################
# DATA SOURCES
###############################################################################

data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_caller_identity" "current" {}

###############################################################################
# VPC MODULE
###############################################################################

module "vpc" {
  source = "../../modules/vpc"

  project_name        = var.project_name
  environment         = var.environment
  vpc_cidr            = var.vpc_cidr
  availability_zones  = slice(data.aws_availability_zones.available.names, 0, 2)
  private_subnets     = var.private_subnets
  public_subnets      = var.public_subnets
  enable_nat_gateway  = true
  single_nat_gateway  = true   # Free-tier cost saving: 1 NAT GW instead of per-AZ
  enable_dns_hostnames = true
  enable_dns_support   = true
}

###############################################################################
# SECURITY GROUPS MODULE
###############################################################################

module "security_groups" {
  source = "../../modules/security_groups"

  project_name = var.project_name
  environment  = var.environment
  vpc_id       = module.vpc.vpc_id
  vpc_cidr     = var.vpc_cidr
}

###############################################################################
# EKS MODULE
###############################################################################

module "eks" {
  source = "../../modules/eks"

  project_name            = var.project_name
  environment             = var.environment
  cluster_name            = "${var.project_name}-${var.environment}"
  cluster_version         = var.eks_cluster_version
  vpc_id                  = module.vpc.vpc_id
  private_subnet_ids      = module.vpc.private_subnet_ids
  public_subnet_ids       = module.vpc.public_subnet_ids
  cluster_sg_id           = module.security_groups.eks_cluster_sg_id
  node_sg_id              = module.security_groups.eks_node_sg_id

  # Free-tier optimized node group
  node_groups = {
    main = {
      instance_types = ["t3.medium"]     # Free-tier eligible: t2.micro/t3.micro for testing
      min_size       = 1
      max_size       = 2
      desired_size   = 1
      disk_size      = 20
      capacity_type  = "ON_DEMAND"
    }
  }

  aws_account_id = data.aws_caller_identity.current.account_id
}

###############################################################################
# ECR MODULE
###############################################################################

module "ecr" {
  source = "../../modules/ecr"

  project_name    = var.project_name
  environment     = var.environment
  repository_name = "${var.project_name}-weather-app"
}

###############################################################################
# OUTPUTS
###############################################################################

output "vpc_id" {
  description = "VPC ID"
  value       = module.vpc.vpc_id
}

output "eks_cluster_endpoint" {
  description = "EKS Cluster Endpoint"
  value       = module.eks.cluster_endpoint
  sensitive   = true
}

output "eks_cluster_name" {
  description = "EKS Cluster Name"
  value       = module.eks.cluster_name
}

output "ecr_repository_url" {
  description = "ECR Repository URL"
  value       = module.ecr.repository_url
}

output "private_subnet_ids" {
  description = "Private Subnet IDs (EKS nodes)"
  value       = module.vpc.private_subnet_ids
}

output "public_subnet_ids" {
  description = "Public Subnet IDs (Load Balancer)"
  value       = module.vpc.public_subnet_ids
}
