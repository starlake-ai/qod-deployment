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

variable "public" {
  description = "true: public IP + Elastic IP. false: private IP only (private subnet behind a NAT gateway)."
  type        = bool
  default     = true
}

variable "attach_data_volume" {
  description = "Attach data_volume_id (a plain bool: count cannot depend on the id, which is unknown until apply)"
  type        = bool
  default     = false
}

variable "data_volume_id" {
  description = "EBS volume to attach for local data; empty for none"
  type        = string
  default     = ""
}
