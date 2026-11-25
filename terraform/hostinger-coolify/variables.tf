variable "hostinger_api_token" {
  description = "Hostinger API token (hPanel -> Profile -> API). Prefer TF_VAR_hostinger_api_token over writing it to tfvars."
  type        = string
  sensitive   = true
}

variable "name_prefix" {
  description = "Prefix for named objects (SSH key, post-install script)"
  type        = string
  default     = "qod"
}

variable "plan" {
  description = "VPS plan id. KVM 2 (2 vCPU / 8 GB / 100 GB NVMe) fits Coolify + the minimal demo. List plans: see README."
  type        = string
  default     = "hostingercom-vps-kvm2-usd-1m"
}

variable "data_center_location" {
  description = "Data center picker, matched case-insensitively against each data center's name/location/city/continent (e.g. \"france\", \"phoenix\", \"europe\"). First match (lowest id) wins; a failed match lists the options."
  type        = string
}

variable "template_name" {
  description = "OS template picker, matched case-insensitively against template names. The default targets plain Ubuntu 24.04; Coolify is installed by the post-install script."
  type        = string
  default     = "Ubuntu 24.04"
}

variable "hostname" {
  description = "VPS hostname (FQDN). Empty = Hostinger auto-generates one (srvNNNNNN.hstgr.cloud)."
  type        = string
  default     = ""
}

variable "ssh_public_key" {
  description = "SSH public key material for root login on the VPS"
  type        = string
}

variable "dns_zone" {
  description = "Hostinger-hosted DNS zone (e.g. example.com) to create A records in. Empty = no DNS records managed here."
  type        = string
  default     = ""
}

variable "ui_dns_name" {
  description = "Record name for the quack UI inside dns_zone (\"qod\" -> qod.example.com). Used only when dns_zone is set."
  type        = string
  default     = "qod"
}

variable "flight_dns_name" {
  description = "Record name for FlightSQL inside dns_zone (only needed for the Offload/Passthrough approaches). Used only when dns_zone is set."
  type        = string
  default     = "flight"
}
