variable "name" {
  description = "Name prefix"
  type        = string
}

variable "zone" {
  description = "Zone of the instance (zonal disks attach in their own zone only)"
  type        = string
}

variable "size_gb" {
  description = "Disk size in GB"
  type        = number
}

variable "type" {
  description = "Disk type (pd-balanced, pd-ssd, ...)"
  type        = string
}
