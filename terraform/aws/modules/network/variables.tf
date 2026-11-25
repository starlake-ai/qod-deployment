variable "name" {
  type = string
}

variable "vpc_cidr" {
  type = string
}

variable "enable_private_subnets" {
  description = "Create 2 private subnets + a NAT gateway (network_mode = \"private\"). Off keeps the public-only layout."
  type        = bool
  default     = false
}


variable "enable_s3_endpoint" {
  description = "Attach a free S3 gateway VPC endpoint to all route tables so S3 traffic bypasses the NAT gateway."
  type        = bool
  default     = true
}
