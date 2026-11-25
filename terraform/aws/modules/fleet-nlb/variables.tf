variable "name" {
  type = string
}

variable "internal" {
  description = "true: internal NLB (private address in the VPC). false: internet-facing."
  type        = bool
}

variable "subnet_ids" {
  description = "Subnets the NLB lives in (public subnets when internet-facing)"
  type        = list(string)
}

variable "vpc_id" {
  type = string
}

variable "manager_count" {
  description = "How many manager instances sit behind the client listeners (a plain number: for_each keys must be known at plan)"
  type        = number
}

variable "manager_instance_ids" {
  description = "Manager instance ids, index 0 first (manager 0 also takes the SSH listener)"
  type        = list(string)
}

variable "rest_ui_public" {
  description = "Add a 20900 (REST/UI) listener"
  type        = bool
}
