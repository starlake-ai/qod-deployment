variable "name" {
  type = string
}

variable "instance_type" {
  type = string
}

variable "sg_id" {
  type = string
}

variable "ssh_public_key" {
  type = string
}

# Plain numbers and lists, not one list of objects: the rendered cloud-init
# carries secrets, and a count derived from a sensitive value is refused.
variable "vm_count" {
  type = number
}

variable "manager_count" {
  description = "VMs 0 .. manager_count-1 also run a manager (tag only; cloud-init does the work)"
  type        = number
}

variable "subnet_ids" {
  description = "Subnet of each VM, index order"
  type        = list(string)
}

variable "private_ips" {
  description = "Fixed private IP of each VM, index order"
  type        = list(string)
}

variable "user_data" {
  description = "Rendered cloud-init of each VM, index order"
  type        = list(string)
  sensitive   = true
}

variable "ami_arch" {
  description = "Ubuntu image architecture: amd64, or arm64 for Graviton instance types"
  type        = string
  default     = "amd64"
}

variable "iam_instance_profile" {
  description = "Instance profile of the VMs (null: none)"
  type        = string
  default     = null
}
