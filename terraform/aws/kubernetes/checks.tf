# Rules that span several variables: preconditions of this no-op resource, so
# a plan that breaks one fails before anything is created.
resource "terraform_data" "inputs" {
  lifecycle {
    precondition {
      # Two CIDRs overlap exactly when one holds the other's first address.
      condition = !(
        cidrhost("${cidrhost(var.service_cidr, 0)}/${split("/", var.vpc_cidr)[1]}", 0) == cidrhost(var.vpc_cidr, 0) ||
        cidrhost("${cidrhost(var.vpc_cidr, 0)}/${split("/", var.service_cidr)[1]}", 0) == cidrhost(var.service_cidr, 0)
      )
      error_message = "service_cidr must not overlap vpc_cidr: EKS refuses it, and pod and Service addresses would collide."
    }
  }
}
