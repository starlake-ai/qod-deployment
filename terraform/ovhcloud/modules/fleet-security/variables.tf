variable "name" {
  description = "Name prefix"
  type        = string
}

variable "subnet_cidr" {
  description = "Private subnet CIDR: the only source admitted"
  type        = string
}
