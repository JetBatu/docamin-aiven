# Aiven for PostgreSQL 17 Service
# Note: pg_stat_statements is enabled by default on Aiven PG.
# Note: Point-in-Time Recovery (PITR) retention depends on plan (Startup vs Business/Premium).
resource "aiven_pg" "docamin" {
  project                = var.aiven_project
  cloud_name             = var.cloud_name
  plan                   = var.plan
  service_name           = var.service_name
  termination_protection = var.termination_protection

  pg_user_config {
    pg_version    = "17"
    backup_hour   = var.backup_hour
    backup_minute = var.backup_minute

    dynamic "ip_filter_object" {
      for_each = var.ip_filter
      content {
        network = ip_filter_object.value
      }
    }

    pg {
      log_min_duration_statement = 1000
    }
  }
}

resource "aiven_pg_database" "app" {
  project       = var.aiven_project
  service_name  = aiven_pg.docamin.service_name
  database_name = var.database_name
}

resource "aiven_pg_user" "app" {
  project               = var.aiven_project
  service_name          = aiven_pg.docamin.service_name
  username              = var.app_username
  pg_allow_replication  = false
}

resource "aiven_connection_pool" "app" {
  project       = var.aiven_project
  service_name  = aiven_pg.docamin.service_name
  database_name = aiven_pg_database.app.database_name
  pool_mode     = "transaction"
  pool_name     = var.pool_name
  pool_size     = var.pool_size
  username      = aiven_pg_user.app.username
}
