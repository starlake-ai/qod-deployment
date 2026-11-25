variable "name" {
  description = "Name prefix; VM i is <name>-w<i>"
  type        = string
}

variable "zone" {
  description = "Zone of every fleet VM"
  type        = string
}

variable "machine_type" {
  description = "Machine type of every fleet VM"
  type        = string
}

variable "image" {
  description = "Boot image (project/family)"
  type        = string
}

variable "local_ssd_count" {
  description = "Local NVMe SSDs per VM for spill (e2 types cannot carry them)"
  type        = number
}

variable "target_tag" {
  description = "Network tag the fleet firewall rules target"
  type        = string
}

variable "subnet_id" {
  description = "Subnet of every VM"
  type        = string
}

variable "ips" {
  description = "Fixed internal IP of each VM, in VM order (managers first)"
  type        = list(string)
}

variable "user_data" {
  description = "Rendered cloud-init script of each VM, same order as ips"
  type        = list(string)
}

variable "ssh_public_key" {
  description = "SSH public key for the ubuntu user"
  type        = string
}

variable "manager_tag" {
  description = "Extra network tag of the manager VMs (the first manager_count), which the client and health-check firewall rules target"
  type        = string
}

variable "manager_count" {
  description = "How many of the VMs, from the first, run a manager"
  type        = number
}
