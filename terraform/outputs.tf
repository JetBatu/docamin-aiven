output "service_uri" {
  description = "Direct PostgreSQL URI (avnadmin, for migrations)"
  value       = aiven_pg.docamin.service_uri
  sensitive   = true
}

output "pool_uri" {
  description = "Pooled PgBouncer URI (docamin_app, transaction mode)"
  value       = aiven_connection_pool.app.connection_uri
  sensitive   = true
}

output "service_host" {
  description = "PostgreSQL host"
  value       = aiven_pg.docamin.service_host
}

output "service_port" {
  description = "Direct PostgreSQL port"
  value       = aiven_pg.docamin.service_port
}

output "pool_port" {
  description = "PgBouncer pool port"
  value       = aiven_pg.docamin.pg[0].port
}

output "ca_cert" {
  description = "Aiven Project CA certificate"
  value       = aiven_pg.docamin.pg[0].sslrootcert
  sensitive   = true
}
