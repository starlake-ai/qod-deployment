output "public_ip" {
  description = "Static external IPv4, null in private network mode"
  value       = var.public ? google_compute_address.public[0].address : null
}

output "private_ip" {
  description = "Internal IPv4 on the subnet"
  value       = google_compute_instance.qod.network_interface[0].network_ip
}

output "instance_name" {
  value = google_compute_instance.qod.name
}

output "zone" {
  value = google_compute_instance.qod.zone
}
