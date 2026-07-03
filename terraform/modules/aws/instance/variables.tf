variable "name" {
  type = string
}

variable "subnet_id" {
  type = string
}

variable "sg_id" {
  type = string
}

variable "instance_type" {
  type = string
}

variable "ssh_public_key" {
  type = string
}

variable "user_data" {
  description = "Rendered cloud-init script"
  type        = string
}

variable "instance_profile_name" {
  description = "IAM instance profile to attach (grants the box an AWS role, e.g. for CloudWatch PutMetricData). Empty attaches none."
  type        = string
  default     = ""
}
