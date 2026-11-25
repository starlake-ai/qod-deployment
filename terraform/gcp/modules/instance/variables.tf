variable "name" {
  description = "Name prefix"
  type        = string
}

variable "region" {
  description = "GCP region (for the static address)"
  type        = string
}

variable "zone" {
  description = "GCP zone"
  type        = string
}

variable "machine_type" {
  description = "Machine type"
  type        = string
}

variable "image" {
  description = "Boot image (project/family)"
  type        = string
}

variable "local_ssd_count" {
  description = "Local NVMe SSDs for scratch (0 = spill on the boot disk)"
  type        = number
  default     = 0
}

variable "target_tag" {
  description = "Network tag the firewall rules target"
  type        = string
}

variable "subnet_id" {
  description = "Subnetwork for the only NIC"
  type        = string
}

variable "public" {
  description = "true: static external IP. false: internal IP only (Cloud NAT egress)."
  type        = bool
  default     = true
}

variable "attach_data_volume" {
  description = "Attach data_disk_self_link (a plain bool: dynamic blocks cannot depend on an id that is unknown until apply)"
  type        = bool
  default     = false
}

variable "data_disk_self_link" {
  description = "Persistent data disk to attach; empty for none"
  type        = string
  default     = ""
}

variable "ssh_public_key" {
  description = "SSH public key material for the ubuntu login user"
  type        = string
}

variable "user_data" {
  description = "Rendered cloud-init script"
  type        = string
}
