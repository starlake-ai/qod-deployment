# Cross-variable rules, as preconditions of a no-op resource: a plan that
# breaks one fails before anything is created.
resource "terraform_data" "inputs" {
  lifecycle {
    precondition {
      condition     = startswith(local.zone, "${var.region}-")
      error_message = "zone must be a zone of region, for example europe-west1-b in europe-west1."
    }
  }
}
