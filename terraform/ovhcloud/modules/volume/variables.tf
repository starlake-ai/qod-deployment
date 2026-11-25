variable "name" {
  description = "Name prefix"
  type        = string
}

variable "size_gb" {
  description = "Volume size in GB"
  type        = number
}

variable "volume_type" {
  description = "Block Storage volume type (classic, high-speed, high-speed-gen2...)"
  type        = string
}
