output "self_links" {
  description = "Every VM, in VM order (managers first)"
  value       = google_compute_instance.vm[*].self_link
}

output "names" {
  value = google_compute_instance.vm[*].name
}
