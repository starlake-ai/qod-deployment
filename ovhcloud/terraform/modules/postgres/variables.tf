variable "service_name" {
  description = "OVHcloud Public Cloud project ID"
  type        = string
}

variable "region" {
  description = "Public Cloud region"
  type        = string
}

variable "name" {
  description = "Name prefix"
  type        = string
}

variable "plan" {
  description = "Managed PostgreSQL plan"
  type        = string
}

variable "flavor" {
  description = "Managed PostgreSQL node flavor"
  type        = string
}

variable "pg_version" {
  description = "PostgreSQL major version"
  type        = string
}

variable "deletion_protection" {
  description = "Refuse cluster destroy unless disabled first"
  type        = bool
}

variable "port_override" {
  description = "0 = derive the port from the cluster endpoints; non-zero forces a value"
  type        = number
}

variable "network_openstack_id" {
  description = "Regional OpenStack id of the private network the DB nodes join (FR-2)"
  type        = string
}

variable "subnet_id" {
  description = "Private subnet id for the DB nodes"
  type        = string
}
