variable "name" {
  description = "Name prefix for all resources in this module"
  type        = string
}

variable "cluster_version" {
  description = "EKS Kubernetes minor version"
  type        = string
  default     = "1.31"
}

variable "subnet_ids" {
  description = "Private subnet IDs for the worker nodes and control-plane ENIs"
  type        = list(string)
}

variable "public_subnet_ids" {
  description = "Public subnet IDs added to the control-plane ENI set for multi-AZ reach"
  type        = list(string)
}

variable "endpoint_public_access_cidrs" {
  description = "CIDRs allowed to reach the public EKS API endpoint (operator + kube/helm clients)"
  type        = list(string)
}

variable "instance_types" {
  description = "Instance-store-NVMe node instance types for the managed node group"
  type        = list(string)
  default     = ["r6id.4xlarge"]
}

variable "node_count" {
  description = "Fixed node count (desired = min = max; no autoscaler, for reproducible benchmarks)"
  type        = number
  default     = 3
}

variable "node_root_volume_gb" {
  description = "EBS gp3 root volume size for the OS + container images (node-pod spill goes to NVMe, not here)"
  type        = number
  default     = 100
}
