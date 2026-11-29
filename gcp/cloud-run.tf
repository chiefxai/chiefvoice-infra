# Cloud Run application runtime and managed PostgreSQL. The existing VM stack is
# retained during cutover so Terraform does not destroy production data or hosts.
resource "google_project_service" "cloud_sql_api" {
  project            = var.project_id
  service            = "sqladmin.googleapis.com"
  disable_on_destroy = false
}

resource "random_password" "cloud_run_database" {
  length  = 40
  special = false
}

resource "google_sql_database_instance" "cloud_run" {
  name                = "chiefvoice-cloudrun"
  project             = var.project_id
  region              = var.region
  database_version    = "POSTGRES_16"
  deletion_protection = true

  settings {
    tier              = var.cloud_sql_tier
    availability_type = var.cloud_sql_availability_type
    disk_type         = "PD_SSD"
    disk_size         = var.cloud_sql_disk_gb
    disk_autoresize   = true

    backup_configuration {
      enabled                        = true
      point_in_time_recovery_enabled = true
      transaction_log_retention_days = 7
      backup_retention_settings {
        retained_backups = 14
        retention_unit   = "COUNT"
      }
    }

    ip_configuration {
      ipv4_enabled                                  = true
      enable_private_path_for_google_cloud_services = true
      ssl_mode                                      = "ENCRYPTED_ONLY"
    }
    insights_config { query_insights_enabled = true }
    user_labels = var.labels
  }

  depends_on = [google_project_service.cloud_sql_api]
  lifecycle { prevent_destroy = true }
}

resource "google_sql_database" "cloud_run" {
  project  = var.project_id
  name     = "chiefvoice"
  instance = google_sql_database_instance.cloud_run.name
}

resource "google_sql_user" "cloud_run" {
  project  = var.project_id
  name     = "chiefvoice"
  instance = google_sql_database_instance.cloud_run.name
  password = random_password.cloud_run_database.result
}

locals {
  cloud_run_database_url = "postgresql+asyncpg://chiefvoice:${urlencode(random_password.cloud_run_database.result)}@/chiefvoice?host=/cloudsql/${google_sql_database_instance.cloud_run.connection_name}"
  cloud_run_secret_names = toset(["database-url", "credentials", "post-call", "recordings", "backup", "vobiz-webhook", "vobiz-route"])
  cloud_run_plain_environment = {
    APP_ENV                           = "production"
    OBJECT_STORAGE_PROVIDER           = "gcs"
    OBJECT_STORAGE_BUCKET             = google_storage_bucket.objects.name
    OBJECT_STORAGE_PREFIX             = "chiefvoice"
    RECORDINGS_STORAGE_BACKEND        = "gcs"
    BACKUP_STORAGE_BACKEND            = "gcs"
    RECORDINGS_ENABLED                = "true"
    OIDC_ISSUER                       = var.oidc_issuer
    OIDC_AUDIENCE                     = var.oidc_audience
    OIDC_JWKS_URL                     = var.oidc_jwks_url
    OIDC_TENANT_CLAIM                 = var.oidc_tenant_claim
    PLATFORM_ADMIN_SUBJECTS           = join(",", var.platform_admin_subjects)
    VERTEX_PROJECT_ID                 = var.project_id
    VERTEX_LOCATION                   = var.vertex_location
    VERTEX_MODEL                      = var.vertex_model
    POST_CALL_LOCATION                = var.post_call_location
    POST_CALL_MODEL                   = var.post_call_model
    POST_CALL_EXECUTION_BACKEND       = "gcp_cloud_tasks"
    POST_CALL_CLOUD_TASKS_QUEUE       = google_cloud_tasks_queue.post_call_cloud_run.id
    GCP_CLOUD_TASKS_SERVICE_ACCOUNT   = google_service_account.task_invoker.email
    VOBIZ_MEDIA_START_TIMEOUT_SECONDS = "8"
  }
  cloud_run_secret_environment = {
    DATABASE_URL               = google_secret_manager_secret.cloud_run_database_url.secret_id
    CREDENTIALS_ENCRYPTION_KEY = google_secret_manager_secret.vm_runtime["credentials"].secret_id
    POST_CALL_ENCRYPTION_KEY   = google_secret_manager_secret.vm_runtime["post-call"].secret_id
    RECORDINGS_ENCRYPTION_KEY  = google_secret_manager_secret.vm_runtime["recordings"].secret_id
    BACKUP_ENCRYPTION_KEY      = google_secret_manager_secret.vm_runtime["backup"].secret_id
    VOBIZ_WEBHOOK_SECRET       = google_secret_manager_secret.vm_runtime["vobiz-webhook"].secret_id
    VOBIZ_INBOUND_ROUTE_TOKEN  = google_secret_manager_secret.vm_runtime["vobiz-route"].secret_id
  }
}

resource "google_secret_manager_secret" "cloud_run_database_url" {
  project   = var.project_id
  secret_id = "chiefvoice-cloud-run-database-url"
  replication { auto {} }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_version" "cloud_run_database_url" {
  secret      = google_secret_manager_secret.cloud_run_database_url.id
  secret_data = local.cloud_run_database_url
  depends_on  = [google_sql_database.cloud_run, google_sql_user.cloud_run]
}

resource "google_cloud_tasks_queue" "post_call_cloud_run" {
  name     = "chiefvoice-post-call-cloudrun"
  location = var.region
  rate_limits {
    max_dispatches_per_second = 10
    max_concurrent_dispatches = 10
  }
  retry_config {
    max_attempts  = 5
    min_backoff   = "10s"
    max_backoff   = "300s"
    max_doublings = 5
  }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_iam_member" "cloud_run_post_call_database_access" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.cloud_run_database_url.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.post_call_function.email}"
}

resource "google_service_account" "cloud_run_api" {
  project      = var.project_id
  account_id   = "chiefvoice-cloudrun-api"
  display_name = "Chiefvoice Cloud Run API runtime"
}

resource "google_service_account" "cloud_run_frontend" {
  project      = var.project_id
  account_id   = "chiefvoice-cloudrun-ui"
  display_name = "Chiefvoice Cloud Run frontend proxy"
}

resource "google_service_account_iam_member" "github_infra_cloud_run_act_as" {
  service_account_id = google_service_account.cloud_run_api.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.github_infra_terraform.email}"
}

resource "google_service_account_iam_member" "cloud_build_cloud_run_act_as" {
  service_account_id = google_service_account.cloud_run_api.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.cloud_build.email}"
}

resource "google_service_account_iam_member" "cloud_build_frontend_act_as" {
  service_account_id = google_service_account.cloud_run_frontend.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.cloud_build.email}"
}

resource "google_project_iam_member" "cloud_run_vertex_user" {
  project = var.project_id
  role    = "roles/aiplatform.user"
  member  = "serviceAccount:${google_service_account.cloud_run_api.email}"
}

resource "google_project_iam_member" "cloud_run_service_usage" {
  project = var.project_id
  role    = "roles/serviceusage.serviceUsageConsumer"
  member  = "serviceAccount:${google_service_account.cloud_run_api.email}"
}

resource "google_project_iam_member" "cloud_run_tasks_enqueuer" {
  project = var.project_id
  role    = "roles/cloudtasks.enqueuer"
  member  = "serviceAccount:${google_service_account.cloud_run_api.email}"
}

resource "google_service_account_iam_member" "cloud_run_can_use_task_invoker" {
  service_account_id = google_service_account.task_invoker.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.cloud_run_api.email}"
}

resource "google_storage_bucket_iam_member" "cloud_run_objects" {
  bucket = google_storage_bucket.objects.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.cloud_run_api.email}"
}

resource "google_project_iam_member" "cloud_run_sql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.cloud_run_api.email}"
}

resource "google_project_iam_member" "post_call_sql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.post_call_function.email}"
}

resource "google_secret_manager_secret_iam_member" "cloud_run_secrets" {
  for_each  = local.cloud_run_secret_names
  project   = var.project_id
  secret_id = each.key == "database-url" ? google_secret_manager_secret.cloud_run_database_url.secret_id : google_secret_manager_secret.vm_runtime[trimprefix(each.key, "database-url")].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.cloud_run_api.email}"
}

resource "google_cloud_run_v2_service" "api" {
  project  = var.project_id
  name     = "chiefvoice-api"
  location = var.region
  ingress  = "INGRESS_TRAFFIC_ALL"
  labels   = var.labels

  template {
    service_account                  = google_service_account.cloud_run_api.email
    timeout                          = "3600s"
    max_instance_request_concurrency = var.cloud_run_api_concurrency
    scaling {
      min_instance_count = var.cloud_run_api_min_instances
      max_instance_count = var.cloud_run_api_max_instances
    }

    volumes {
      name = "cloudsql"
      cloud_sql_instance { instances = [google_sql_database_instance.cloud_run.connection_name] }
    }

    containers {
      image = "us-docker.pkg.dev/cloudrun/container/hello"
      ports { container_port = 8080 }
      resources {
        limits = { cpu = var.cloud_run_api_cpu, memory = var.cloud_run_api_memory }
      }
      volume_mounts {
        name       = "cloudsql"
        mount_path = "/cloudsql"
      }
      dynamic "env" {
        for_each = local.cloud_run_plain_environment
        content {
          name  = env.key
          value = env.value
        }
      }
      dynamic "env" {
        for_each = local.cloud_run_secret_environment
        content {
          name = env.key
          value_source {
            secret_key_ref {
              secret  = env.value
              version = "latest"
            }
          }
        }
      }
    }
  }

  depends_on = [
    google_project_iam_member.cloud_run_vertex_user,
    google_project_iam_member.cloud_run_tasks_enqueuer,
    google_storage_bucket_iam_member.cloud_run_objects,
    google_service_account_iam_member.cloud_run_can_use_task_invoker,
    google_project_iam_member.cloud_run_sql_client,
    google_secret_manager_secret_iam_member.cloud_run_secrets,
    google_secret_manager_secret_version.cloud_run_database_url,
    google_secret_manager_secret_iam_member.cloud_run_post_call_database_access,
  ]

  lifecycle {
    ignore_changes = [template[0].containers[0].image]
  }
}

resource "google_cloud_run_v2_service" "frontend" {
  project  = var.project_id
  name     = "chiefvoice-console"
  location = var.region
  ingress  = "INGRESS_TRAFFIC_ALL"
  labels   = var.labels

  template {
    service_account = google_service_account.cloud_run_frontend.email
    scaling {
      min_instance_count = 0
      max_instance_count = var.cloud_run_frontend_max_instances
    }
    containers {
      image = "us-docker.pkg.dev/cloudrun/container/hello"
      ports { container_port = 8080 }
      env {
        name  = "API_UPSTREAM"
        value = google_cloud_run_v2_service.api.uri
      }
    }
  }
  depends_on = [google_service_account_iam_member.github_infra_cloud_run_act_as]
  lifecycle {
    ignore_changes = [template[0].containers[0].image]
  }
}

resource "google_cloud_run_v2_service_iam_member" "api_public" {
  project  = var.project_id
  location = google_cloud_run_v2_service.api.location
  name     = google_cloud_run_v2_service.api.name
  role     = "roles/run.invoker"
  member   = "allUsers"
}

resource "google_cloud_run_v2_service_iam_member" "frontend_public" {
  project  = var.project_id
  location = google_cloud_run_v2_service.frontend.location
  name     = google_cloud_run_v2_service.frontend.name
  role     = "roles/run.invoker"
  member   = "allUsers"
}
