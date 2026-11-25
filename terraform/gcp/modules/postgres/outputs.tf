output "host" {
  description = "Private IP of the instance (no public endpoint exists)"
  value       = google_sql_database_instance.pg.private_ip_address
}

output "port" {
  value = 5432
}

output "username" {
  value = google_sql_user.qod.name
}

output "password" {
  value     = random_password.qod.result
  sensitive = true
}

output "instance_name" {
  value = google_sql_database_instance.pg.name
}
