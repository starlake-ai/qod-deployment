variable "name" {
  type = string
}

variable "vpc_cidr" {
  type = string
}

variable "enable_private_subnets" {
  description = "Create 2 private subnets + a NAT gateway (required for EKS nodes and private RDS). Off keeps the original public-only layout used by aws-single-node."
  type        = bool
  default     = false
}

variable "cluster_name" {
  description = "EKS cluster name used for subnet discovery tags. Empty disables the kubernetes.io/role and kubernetes.io/cluster tags."
  type        = string
  default     = ""
}

variable "enable_s3_endpoint" {
  description = "Attach a free S3 gateway VPC endpoint to all route tables so S3 traffic bypasses the NAT gateway."
  type        = bool
  default     = true
}
