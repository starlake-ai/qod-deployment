variable "name" {
  type = string
}

variable "subnet_ids" {
  type = list(string)
}

variable "sg_id" {
  type = string
}

variable "availability_zone" {
  description = "Zone of the database, one of the subnets'; null lets AWS pick one. Read at creation only: an existing database keeps its zone."
  type        = string
  default     = null
}

variable "instance_class" {
  type = string
}

variable "username" {
  type = string
}

variable "db_name" {
  description = "Initial database created by RDS"
  type        = string
  default     = "qod"
}

variable "allocated_storage" {
  description = "RDS storage in GiB (DuckLake catalog metadata + headroom/IOPS)"
  type        = number
  default     = 20
}

variable "max_allocated_storage" {
  description = "Upper bound for RDS storage autoscaling in GiB; 0 disables autoscaling"
  type        = number
  default     = 0
}

variable "skip_final_snapshot" {
  description = "Skip the final snapshot on destroy. true = no snapshot (fast teardown, DATA LOST); set false to retain a snapshot for any catalog you care about."
  type        = bool
  default     = true
}
