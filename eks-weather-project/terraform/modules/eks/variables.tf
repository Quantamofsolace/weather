variable "project_name" { type = string }
variable "environment" { type = string }
variable "cluster_name" { type = string }
variable "cluster_version" { type = string }
variable "vpc_id" { type = string }
variable "private_subnet_ids" { type = list(string) }
variable "public_subnet_ids" { type = list(string) }
variable "cluster_sg_id" { type = string }
variable "node_sg_id" { type = string }
variable "aws_account_id" { type = string }
variable "node_groups" {
  type = map(object({
    instance_types = list(string)
    min_size       = number
    max_size       = number
    desired_size   = number
    disk_size      = number
    capacity_type  = string
  }))
}

output "cluster_name"     { value = aws_eks_cluster.main.name }
output "cluster_endpoint" { value = aws_eks_cluster.main.endpoint; sensitive = true }
output "cluster_ca"       { value = aws_eks_cluster.main.certificate_authority[0].data; sensitive = true }
output "oidc_provider_arn" { value = aws_iam_openid_connect_provider.eks.arn }
