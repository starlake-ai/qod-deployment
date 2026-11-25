variable "name" {
  type = string
}

variable "availability_zone" {
  description = "AZ of the instance's subnet (EBS volumes are AZ-bound)"
  type        = string
}

variable "size_gb" {
  type = number
}

variable "type" {
  description = "EBS volume type"
  type        = string
  default     = "gp3"
}
