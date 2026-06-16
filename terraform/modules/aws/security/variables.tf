variable "name" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "operator_cidr" {
  description = "CIDR allowed SSH access"
  type        = string
}
