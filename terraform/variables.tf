variable "aiven_api_token" {
  type        = string
  description = "Aiven API token (set via TF_VAR_aiven_api_token)"
  sensitive   = true
}

variable "aiven_project" {
  type        = string
  description = "Aiven project name"
}

variable "cloud_name" {
  type        = string
  description = "Aiven cloud region (e.g. aws-eu-central-1)"
  default     = "aws-eu-central-1"
}

variable "plan" {
  type        = string
  description = "Aiven PostgreSQL plan (e.g. startup-4, business-4)"
  default     = "startup-4"
}

variable "service_name" {
  type        = string
  description = "Aiven PostgreSQL service name"
  default     = "docamin-pg"
}

variable "database_name" {
  type        = string
  description = "Application database name"
  default     = "defaultdb"
}

variable "app_username" {
  type        = string
  description = "Non-owner application login user"
  default     = "docamin_app"
}

variable "pool_name" {
  type        = string
  description = "PgBouncer connection pool name"
  default     = "docamin-app-pool"
}

variable "pool_size" {
  type        = number
  description = "PgBouncer pool size (within plan connection limits)"
  default     = 20
}

variable "termination_protection" {
  type        = bool
  description = "Prevent accidental service deletion"
  default     = true
}

variable "ip_filter" {
  type        = list(string)
  description = "Allowed CIDR blocks for PostgreSQL access"
  default     = ["0.0.0.0/0"]
}

variable "backup_hour" {
  type        = number
  description = "UTC hour for daily backups"
  default     = 2
}

variable "backup_minute" {
  type        = number
  description = "UTC minute for daily backups"
  default     = 0
}
