# -----------------------------------------------------------------------------------------
# Registering vault provider
# -----------------------------------------------------------------------------------------
data "vault_generic_secret" "sql" {
  path = "secret/sql"
}

# -----------------------------------------------------------------------------------------
# Getting project information
# -----------------------------------------------------------------------------------------
data "google_project" "project" {}

data "google_storage_project_service_account" "carshub_gcs_account" {}

data "google_compute_image" "ubuntu_2404" {
  family  = "ubuntu-2404-lts-amd64"
  project = "ubuntu-os-cloud"
}

# -----------------------------------------------------------------------------------------
# Enable APIS
# -----------------------------------------------------------------------------------------
module "carshub_apis" {
  source = "../../../modules/apis"
  apis = [
    "compute.googleapis.com",
    "secretmanager.googleapis.com",
    "artifactregistry.googleapis.com",
    "run.googleapis.com",
    "cloudfunctions.googleapis.com",
    "eventarc.googleapis.com",
    "sqladmin.googleapis.com",
    "monitoring.googleapis.com",
    "logging.googleapis.com",
    "cloudtrace.googleapis.com",
    "cloudprofiler.googleapis.com"
  ]
  disable_on_destroy = false
  project_id         = data.google_project.project.project_id
}

# -----------------------------------------------------------------------------------------
# VPC Configuration
# -----------------------------------------------------------------------------------------
module "carshub_vpc" {
  source                          = "../../../modules/vpc"
  vpc_name                        = "carshub-vpc-${var.environment}"
  delete_default_routes_on_create = false
  auto_create_subnetworks         = false
  routing_mode                    = "REGIONAL"
  subnets = [
    {
      name                     = "carshub-frontend-mig-subnet-${var.environment}"
      region                   = var.location
      purpose                  = "PRIVATE"
      role                     = "ACTIVE"
      private_ip_google_access = true
      ip_cidr_range            = "10.1.20.0/24"
    },
    {
      name                     = "carshub-backend-mig-subnet-${var.environment}"
      region                   = var.location
      purpose                  = "PRIVATE"
      role                     = "ACTIVE"
      private_ip_google_access = true
      ip_cidr_range            = "10.2.20.0/24"
    },
    {
      name                     = "carshub-media-update-function-subnet-${var.environment}"
      region                   = var.location
      private_ip_google_access = true
      ip_cidr_range            = "10.30.0.0/24"
    }
  ]
  firewall_data = [
    {
      name        = "carshub-allow-health-checks-${var.environment}"
      description = "Allow GCP load balancer health checks to frontend and backend MIGs"
      priority    = 1000
      target_tags = ["carshub-frontend", "carshub-backend"]
      source_ranges = [
        "130.211.0.0/22",
        "35.191.0.0/16"
      ]
      allow_list = [
        {
          protocol = "tcp"
          ports    = ["80", "443", "8080"]
        }
      ]
    },
    {
      name        = "carshub-allow-lb-to-frontend-${var.environment}"
      description = "Allow GFE/LB traffic to frontend MIG"
      priority    = 1000
      target_tags = ["carshub-frontend"]
      source_ranges = [
        "130.211.0.0/22",
        "35.191.0.0/16"
      ]
      allow_list = [
        {
          protocol = "tcp"
          ports    = ["80"]
        }
      ]
    },
    {
      name        = "carshub-allow-lb-to-backend-${var.environment}"
      description = "Allow GFE/LB traffic to backend MIG"
      priority    = 1000
      target_tags = ["carshub-backend"]
      source_ranges = [
        "130.211.0.0/22",
        "35.191.0.0/16"
      ]
      allow_list = [
        {
          protocol = "tcp"
          ports    = ["80"]
        }
      ]
    },
    {
      name        = "carshub-allow-frontend-to-backend-${var.environment}"
      description = "Allow frontend instances to call backend API"
      priority    = 1000
      source_tags = ["carshub-frontend"]
      target_tags = ["carshub-backend"]
      allow_list = [
        {
          protocol = "tcp"
          ports    = ["80"]
        }
      ]
    },
    {
      name               = "carshub-allow-backend-to-sql-${var.environment}"
      description        = "Allow backend MIG to reach Cloud SQL via private IP"
      priority           = 1000
      source_tags        = ["carshub-backend"]
      destination_ranges = ["10.0.0.0/8"]
      allow_list = [
        {
          protocol = "tcp"
          ports    = ["3306"]
        }
      ]
    },
    {
      name          = "carshub-allow-vpc-connector-to-backend-${var.environment}"
      description   = "Allow Cloud Function (via VPC connector) to reach backend MIG"
      priority      = 1000
      target_tags   = ["carshub-backend"]
      source_ranges = ["10.8.0.0/28"]
      allow_list = [
        {
          protocol = "tcp"
          ports    = ["80", "8080"]
        }
      ]
    },
    {
      name               = "carshub-allow-vpc-connector-to-sql-${var.environment}"
      description        = "Allow Cloud Function (via VPC connector) to reach Cloud SQL"
      priority           = 1000
      source_ranges      = ["10.8.0.0/28"]
      destination_ranges = ["10.0.0.0/8"]
      allow_list = [
        {
          protocol = "tcp"
          ports    = ["3306"]
        }
      ]
    },
    {
      name          = "carshub-allow-iap-ssh-${var.environment}"
      description   = "Allow SSH via Identity-Aware Proxy tunnel"
      priority      = 1000
      source_ranges = ["35.235.240.0/20"]
      target_tags   = ["carshub-frontend", "carshub-backend"]
      allow_list = [
        {
          protocol = "tcp"
          ports    = ["22"]
        }
      ]
    },
    {
      name          = "carshub-deny-all-ingress-${var.environment}"
      description   = "Explicit catch-all deny for undocumented ingress traffic"
      priority      = 65534
      source_ranges = ["0.0.0.0/0"]
      deny_list = [
        {
          protocol = "all"
        }
      ]
    }
  ]
}

# -----------------------------------------------------------------------------------------
# Serverless VPC Connectors
# -----------------------------------------------------------------------------------------
# module "carshub_vpc_connectors" {
#   source   = "../../../modules/network/vpc-connector"
#   vpc_name = module.carshub_vpc.vpc_name
#   serverless_vpc_connectors = [
#     {
#       name          = "carshub-connector-${var.environment}"
#       ip_cidr_range = "10.8.0.0/28"
#       min_instances = 2
#       max_instances = 3
#       machine_type  = "e2-micro"
#     }
#   ]
# }

# --------------------------------------------------------------------------
# NAT Gateway and Cloud Router Configuration
# --------------------------------------------------------------------------
module "cloud_nat" {
  source = "../../../modules/cloud-nat"

  project_id = var.project_id
  region     = var.location

  create_router = true
  router        = "carshub-router"

  name    = "carshub-nat-router"
  network = module.carshub_vpc.self_link
  type    = "PUBLIC"

  source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"

  subnetworks = [
    {
      name                     = module.carshub_vpc.subnets["carshub-frontend-mig-subnet-${var.environment}"].self_link
      source_ip_ranges_to_nat  = ["ALL_IP_RANGES"]
      secondary_ip_range_names = []
    },
    {
      name                     = module.carshub_vpc.subnets["carshub-backend-mig-subnet-${var.environment}"].self_link
      source_ip_ranges_to_nat  = ["ALL_IP_RANGES"]
      secondary_ip_range_names = []
    }
  ]

  log_config_enable = true
  log_config_filter = "ALL"
}

# -----------------------------------------------------------------------------------------
# Service Accounts
# -----------------------------------------------------------------------------------------
module "carshub_function_app_service_account" {
  source        = "../../../modules/service-account"
  account_id    = "carshub-function-app-sa-${var.environment}"
  display_name  = "CarsHub Service Account"
  project_id    = data.google_project.project.project_id
  member_prefix = "serviceAccount"
  permissions = [
    "roles/run.invoker",
    "roles/eventarc.eventReceiver",
    "roles/cloudsql.client",
    "roles/artifactregistry.reader",
    # "roles/secretmanager.admin",
    "roles/secretmanager.secretAccessor",
    "roles/pubsub.publisher"
  ]
}

# -----------------------------------------------------------------------------------------
# Instance templates
# -----------------------------------------------------------------------------------------
module "carshub_frontend_instance" {
  source                 = "../../../modules/instance-template"
  project_id             = data.google_project.project.project_id
  region                 = var.location
  name_prefix            = "frontend-template-${var.environment}"
  machine_type           = "e2-medium"
  source_image           = data.google_compute_image.ubuntu_2404.self_link
  boot_disk_size_gb      = 50
  boot_disk_type         = "pd-balanced"
  network                = module.carshub_vpc.vpc_id
  subnetwork             = module.carshub_vpc.subnets["carshub-frontend-mig-subnet-${var.environment}"].name
  assign_public_ip       = false
  network_tags           = ["carshub-frontend"]
  create_service_account = true

  service_account_roles = [
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
  ]

  startup_script = templatefile("${path.module}/../../../scripts/user_data_frontend.sh", {
    BASE_URL = "http://${module.backend_lb.lb_ip_address}"
    CDN_URL  = module.carshub_cdn.lb_ip_address
  })

  labels = {
    name        = "frontend-template-${var.environment}"
    environment = var.environment
  }

  depends_on = [module.cloud_nat]
}

module "carshub_backend_instance" {
  source                 = "../../../modules/instance-template"
  project_id             = data.google_project.project.project_id
  region                 = var.location
  name_prefix            = "backend-template-${var.environment}"
  machine_type           = "e2-medium"
  source_image           = data.google_compute_image.ubuntu_2404.self_link
  boot_disk_size_gb      = 50
  boot_disk_type         = "pd-balanced"
  network                = module.carshub_vpc.vpc_id
  subnetwork             = module.carshub_vpc.subnets["carshub-backend-mig-subnet-${var.environment}"].name
  assign_public_ip       = false
  network_tags           = ["carshub-backend"]
  create_service_account = true

  service_account_roles = [
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
    "roles/secretmanager.secretAccessor",
  ]

  startup_script = templatefile("${path.module}/../../../scripts/user_data_backend.sh", {
    PROJECT_ID         = var.project_id
    ENV                = var.environment
    DB_PATH            = module.carshub_db.db_ip_address
    DB_USERNAME_SECRET = module.carshub_sql_username_secret.secret_id
    DB_PASSWORD_SECRET = module.carshub_sql_password_secret.secret_id
  })

  labels = {
    name        = "backend-template-${var.environment}"
    environment = var.environment
  }
  depends_on = [module.cloud_nat]
}

# -----------------------------------------------------------------------------------------
# Managed Instance Groups
# -----------------------------------------------------------------------------------------
module "carshub_frontend_mig" {
  source     = "../../../modules/mig"
  project_id = var.project_id
  name       = "carshub-frontend-mig-${var.environment}"
  region     = var.location

  instance_template = module.carshub_frontend_instance.self_link_unique

  named_ports = [
    { name = "http", port = 80 }
  ]

  health_check = {
    type         = "HTTP"
    port         = 80
    request_path = "/auth/signin"
  }

  autoscaling_enabled = true
  autoscaler_name     = "carshub-frontend-mig-autoscaler"
  min_replicas        = 1
  max_replicas        = 5

  labels = {
    name        = "carshub-frontend-mig-${var.environment}"
    environment = var.environment
  }
  depends_on = [module.carshub_frontend_instance]
}

module "carshub_backend_mig" {
  source     = "../../../modules/mig"
  project_id = var.project_id
  name       = "carshub-backend-mig-${var.environment}"
  region     = var.location

  instance_template = module.carshub_backend_instance.self_link_unique

  named_ports = [
    { name = "http", port = 80 }
  ]

  health_check = {
    type         = "HTTP"
    port         = 80
    request_path = "/"
  }

  autoscaling_enabled = true
  autoscaler_name     = "carshub-backend-mig-autoscaler"
  min_replicas        = 1
  max_replicas        = 5

  labels = {
    name        = "carshub-backend-mig-${var.environment}"
    environment = var.environment
  }
  depends_on = [module.carshub_backend_instance]
}

# -----------------------------------------------------------------------------------------
# Load Balancers
# -----------------------------------------------------------------------------------------
module "frontend_lb" {
  source                   = "../../../modules/lb"
  project_id               = var.project_id
  name                     = "carshub-frontend-lb-${var.environment}"
  load_balancer_type       = "EXTERNAL"
  region                   = var.location
  create_proxy_only_subnet = false

  backends = {
    lb = {
      is_default        = true
      protocol          = "HTTP"
      port_name         = "http"
      is_serverless_neg = false
      health_check = {
        request_path = "/auth/signin"
        port         = 80
      }
      manage_health_check = true
      groups = [
        { group = module.carshub_frontend_mig.instance_group_self_link }
      ]
    }
  }
  enable_ssl              = false
  enable_http             = true
  managed_ssl_certificate = false
  enable_cloud_armor      = false
  labels = {
    name        = "carshub-frontend-lb-${var.environment}"
    environment = var.environment
  }
  depends_on = [module.carshub_frontend_mig]
}

module "backend_lb" {
  source                   = "../../../modules/lb"
  project_id               = var.project_id
  name                     = "carshub-backend-lb-${var.environment}"
  load_balancer_type       = "EXTERNAL"
  region                   = var.location
  create_proxy_only_subnet = false

  backends = {
    lb = {
      is_default        = true
      protocol          = "HTTP"
      port_name         = "http"
      is_serverless_neg = false
      health_check = {
        request_path = "/"
        port         = 80
      }
      manage_health_check = true
      groups = [
        { group = module.carshub_backend_mig.instance_group_self_link }
      ]
    }
  }
  enable_ssl              = false
  enable_http             = true
  managed_ssl_certificate = false
  enable_cloud_armor      = false
  labels = {
    name        = "carshub-backend-lb-${var.environment}"
    environment = var.environment
  }
  depends_on = [module.carshub_backend_mig]
}

# -----------------------------------------------------------------------------------------
# Google Cloud Storage Configuration
# -----------------------------------------------------------------------------------------
module "carshub_media_bucket" {
  source     = "../../../modules/gcs"
  project_id = var.project_id
  location   = var.location
  name       = "carshub-media-${var.environment}"
  cors = [
    {
      origin          = ["*"]
      max_age_seconds = 3600
      method          = ["GET", "POST", "PUT", "DELETE"]
      response_header = ["*"]
    }
  ]
  versioning = true
  lifecycle_rules = [
    {
      condition = {
        age = 1
      }
      action = {
        type          = "AbortIncompleteMultipartUpload"
        storage_class = null
      }
    },
    {
      condition = {
        age = 1095
      }
      action = {
        storage_class = "ARCHIVE"
        type          = "SetStorageClass"
      }
    }
  ]
  contents = [
    {
      name        = "images/"
      content     = " "
      source_path = ""
    },
    {
      name        = "documents/"
      content     = " "
      source_path = ""
    }
  ]
  notifications = [
    {
      payload_format = "JSON_API_V1"
      topic_id       = module.carshub_media_bucket_pubsub.topic_id
    }
  ]
  force_destroy               = true
  uniform_bucket_level_access = true
  depends_on = [
    google_pubsub_topic_iam_binding.binding
  ]
}

module "carshub_media_bucket_code" {
  source     = "../../../modules/gcs"
  project_id = var.project_id
  location   = var.location
  name       = "carshub-media-code-${var.environment}"
  cors       = []
  contents = [
    {
      name        = "carshub_media_function_code.zip"
      source_path = "${path.root}/../../../files/code.zip"
      content     = ""
    }
  ]
  force_destroy               = true
  uniform_bucket_level_access = true
}

# Cloud storage IAM binding
resource "google_storage_bucket_iam_binding" "storage_iam_binding" {
  bucket = module.carshub_media_bucket.bucket_name
  role   = "roles/storage.objectViewer"

  members = [
    "allUsers"
  ]
}

# -----------------------------------------------------------------------------------------
# Secret Manager Configuration
# -----------------------------------------------------------------------------------------
module "carshub_sql_password_secret" {
  source              = "../../../modules/secret-manager"
  is_regional         = false
  deletion_protection = false
  secret_data         = tostring(data.vault_generic_secret.sql.data["password"])
  secret_id           = "carshub-db-password-secret-${var.environment}"
  depends_on          = [module.carshub_apis]
}

module "carshub_sql_username_secret" {
  source              = "../../../modules/secret-manager"
  is_regional         = false
  deletion_protection = false
  secret_data         = tostring(data.vault_generic_secret.sql.data["username"])
  secret_id           = "carshub-db-username-secret-${var.environment}"
  depends_on          = [module.carshub_apis]
}

# -----------------------------------------------------------------------------------------
# Cloud SQL Configuration
# -----------------------------------------------------------------------------------------
module "carshub_db" {
  source                      = "../../../modules/cloud-sql"
  name                        = "carshub-db-instance-${var.environment}"
  db_name                     = "carshub-${var.environment}"
  db_user                     = module.carshub_sql_username_secret.secret_data
  db_version                  = "MYSQL_8_0"
  location                    = var.location
  tier                        = "db-f1-micro"
  availability_type           = "REGIONAL"
  disk_size                   = 10 # GB
  disk_type                   = "PD_SSD"
  disk_autoresize             = true
  disk_autoresize_limit       = 50 # GB
  ipv4_enabled                = false
  deletion_protection_enabled = false # true for production

  backup_configuration = [
    {
      enabled                        = true
      binary_log_enabled             = true
      start_time                     = "03:00"
      location                       = var.location
      point_in_time_recovery_enabled = false
      backup_retention_settings = [
        {
          retained_backups = 30
          retention_unit   = "COUNT"
        }
      ]
    }
  ]

  database_flags = [
    {
      name  = "general_log"
      value = "off"
    },
    {
      name  = "log_queries_not_using_indexes"
      value = "on"
    },
    {
      name  = "max_connections"
      value = "1000"
    },
    {
      name  = "skip_show_database"
      value = "on"
    },
    {
      name  = "slow_query_log"
      value = "on"
    },
    {
      name  = "long_query_time"
      value = "2"
    },
    {
      name  = "log_output"
      value = "FILE"
    }
  ]
  vpc_self_link = module.carshub_vpc.self_link
  vpc_id        = module.carshub_vpc.vpc_id
  password      = module.carshub_sql_password_secret.secret_data
  depends_on    = [module.carshub_sql_password_secret]
}

# -----------------------------------------------------------------------------------------
# CDN Configuration
# -----------------------------------------------------------------------------------------
module "carshub_cdn" {
  source     = "../../../modules/lb"
  project_id = var.project_id
  name       = "carshub-media-cdn-${var.environment}"

  backend_buckets = {
    website = {
      is_default  = true
      bucket_name = module.carshub_media_bucket.bucket_name
    }
  }

  enable_ssl              = false
  enable_http             = true
  managed_ssl_certificate = false
  enable_cloud_armor      = false
  depends_on              = [module.carshub_media_bucket]
}

# -----------------------------------------------------------------------------------------
# PubSub Configuration
# -----------------------------------------------------------------------------------------
resource "google_pubsub_topic_iam_binding" "binding" {
  topic   = module.carshub_media_bucket_pubsub.topic_id
  role    = "roles/pubsub.publisher"
  members = ["serviceAccount:${data.google_storage_project_service_account.carshub_gcs_account.email_address}"]
}

module "carshub_media_bucket_pubsub" {
  source     = "../../../modules/pubsub"
  topic_name = "carshub-media-bucket-events-${var.environment}"
}

# -----------------------------------------------------------------------------------------
# Cloud Run Function Configuration
# -----------------------------------------------------------------------------------------
module "carshub_media_update_function" {
  source               = "../../../modules/cloud-run-function"
  function_name        = "carshub-media-function-${var.environment}"
  function_description = "A function to update media details in SQL database after the upload trigger"
  location             = var.location
  project_id           = var.project_id

  build_config = {
    handler = "handler"
    runtime = "python312"
    storage_source = {
      bucket = module.carshub_media_bucket_code.bucket_name
      object = module.carshub_media_bucket_code.bucket_objects["carshub_media_function_code.zip"].name
    }

    build_environment_variables = {
      DB_USER     = module.carshub_db.db_user
      DB_NAME     = module.carshub_db.db_name
      SECRET_NAME = module.carshub_sql_password_secret.name
      DB_PATH     = module.carshub_db.db_ip_address
    }
  }

  service_config = {
    max_instance_count               = 10
    min_instance_count               = 2
    available_memory                 = "256M"
    timeout_seconds                  = 60
    max_instance_request_concurrency = 80
    available_cpu                    = "1" # <-- Changed from "4" to "1"
    ingress_settings                 = "ALLOW_INTERNAL_ONLY"
    all_traffic_on_latest_revision   = true
    service_account_email            = module.carshub_function_app_service_account.sa_email
    # vpc_connector                    = module.carshub_vpc_connectors.vpc_connectors[0].id
    # vpc_connector_egress_settings = "PRIVATE_RANGES_ONLY"

    direct_vpc_egress = "VPC_EGRESS_PRIVATE_RANGES_ONLY"
    direct_vpc_network_interface = [
      {
        network    = module.carshub_vpc.vpc_id
        subnetwork = module.carshub_vpc.subnets["carshub-media-update-function-subnet-${var.environment}"].name
      }
    ]
  }

  event_trigger = {
    service_account_email = module.carshub_function_app_service_account.sa_email
    event_type            = "google.cloud.pubsub.topic.v1.messagePublished"
    pubsub_topic          = module.carshub_media_bucket_pubsub.topic_id
    retry_policy          = "RETRY_POLICY_RETRY"
    event_filters         = []
  }

  depends_on = [module.carshub_function_app_service_account]
}

# -----------------------------------------------------------------------------------------
# Uptime checks
# -----------------------------------------------------------------------------------------
module "frontend_uptime_check" {
  source              = "../../../modules/observability/uptime_checks"
  display_name        = "Frontend Uptime Check"
  timeout             = "30s"
  period              = "60s"
  http_path           = "/auth/signin"
  http_port           = "80"
  http_request_method = "GET"
  http_validate_ssl   = false
  resource_type       = "uptime_url"
  resource_host       = module.frontend_lb.lb_ip_address
  checker_type        = "STATIC_IP_CHECKERS"
}

module "backend_uptime_check" {
  source              = "../../../modules/observability/uptime_checks"
  display_name        = "Backend Uptime Check"
  timeout             = "30s"
  period              = "60s"
  http_path           = "/"
  http_port           = "80"
  http_request_method = "GET"
  http_validate_ssl   = false
  resource_type       = "uptime_url"
  resource_host       = module.backend_lb.lb_ip_address
  checker_type        = "STATIC_IP_CHECKERS"
}

# -----------------------------------------------------------------------------------------
# Email notification channel
# -----------------------------------------------------------------------------------------
resource "google_monitoring_notification_channel" "email_alerts" {
  display_name = "Email Alerts"
  type         = "email"
  labels = {
    email_address = "mohitfury1997@gmail.com"
  }
  enabled = true
}

# -----------------------------------------------------------------------------------------
# Observability Metrics for Production Monitoring
# -----------------------------------------------------------------------------------------
module "http_4xx_errors" {
  source       = "../../../modules/observability/metrics"
  name         = "http_4xx_errors"
  filter       = <<-EOT
    resource.type="http_load_balancer"
    httpRequest.status>=400
    httpRequest.status<500
  EOT
  metric_kind  = "DELTA"
  value_type   = "INT64"
  display_name = "HTTP 4xx Errors"
  label_extractors = {
    "status_code" = "EXTRACT(httpRequest.status)"
    "url_map"     = "EXTRACT(resource.labels.url_map_name)"
  }
}

module "http_5xx_errors" {
  source       = "../../../modules/observability/metrics"
  name         = "http_5xx_errors"
  filter       = <<-EOT
    resource.type="http_load_balancer"
    httpRequest.status>=500
  EOT
  metric_kind  = "DELTA"
  value_type   = "INT64"
  display_name = "HTTP 5xx Errors"
  label_extractors = {
    "status_code" = "EXTRACT(httpRequest.status)"
    "url_map"     = "EXTRACT(resource.labels.url_map_name)"
  }
}

module "database_connection_errors" {
  source           = "../../../modules/observability/metrics"
  name             = "database_connection_errors"
  filter           = <<-EOT
    resource.type="cloudsql_database"
    (textPayload:"connection" OR textPayload:"timeout" OR textPayload:"failed")
    severity="ERROR"
  EOT
  metric_kind      = "DELTA"
  value_type       = "INT64"
  display_name     = "Database Connection Errors"
  label_extractors = {}
}

# Response Time Tracking
# module "response_time_metric" {
#   source            = "../../../modules/observability/metrics"
#   name              = "http_response_time"
#   filter            = <<-EOT
#     resource.type="http_load_balancer"
#     httpRequest.latency>0
#   EOT
#   metric_kind       = "DELTA"
#   value_type        = "DISTRIBUTION"
#   value_extractor   = "EXTRACT(httpRequest.latency)"
#   display_name      = "HTTP Response Time"
#   bucket_options = {
#     linear_buckets = {
#       num_finite_buckets = 50
#       width              = 0.05
#       offset             = 0
#     }
#   }
#   label_extractors = {
#     "url_map" = "EXTRACT(resource.labels.url_map_name)"
#     "backend" = "EXTRACT(resource.labels.backend_service_name)"
#   }
# }

# Request Rate Tracking
module "request_rate_metric" {
  source       = "../../../modules/observability/metrics"
  name         = "http_request_rate"
  filter       = <<-EOT
    resource.type="http_load_balancer"
  EOT
  metric_kind  = "DELTA"
  value_type   = "INT64"
  display_name = "HTTP Request Rate"
  label_extractors = {
    "url_map"     = "EXTRACT(resource.labels.url_map_name)"
    "status_code" = "EXTRACT(httpRequest.status)"
    "method"      = "EXTRACT(httpRequest.requestMethod)"
  }
}

# Cloud SQL Performance Metrics
module "sql_query_duration" {
  source       = "../../../modules/observability/metrics"
  name         = "sql_slow_query_count"
  filter       = <<-EOT
    resource.type="cloudsql_database"
    (textPayload:"query" OR textPayload:"SELECT" OR textPayload:"UPDATE")
    jsonPayload.duration>1000
  EOT
  metric_kind  = "DELTA"
  value_type   = "INT64"
  display_name = "Slow SQL Query Count"
  label_extractors = {
    "database" = "EXTRACT(resource.labels.database_id)"
  }
}

# Database Connection Pool Metrics
module "db_connection_pool_exhaustion" {
  source           = "../../../modules/observability/metrics"
  name             = "db_connection_pool_exhaustion"
  filter           = <<-EOT
    resource.type="cloudsql_database"
    (textPayload:"pool" OR textPayload:"max connections")
    severity="WARNING"
  EOT
  metric_kind      = "DELTA"
  value_type       = "INT64"
  display_name     = "Database Connection Pool Exhaustion"
  label_extractors = {}
}

# Cloud Function Execution Metrics
module "function_execution_errors" {
  source       = "../../../modules/observability/metrics"
  name         = "function_execution_errors"
  filter       = <<-EOT
    resource.type="cloud_function"
    severity="ERROR"
  EOT
  metric_kind  = "DELTA"
  value_type   = "INT64"
  display_name = "Cloud Function Execution Errors"
  label_extractors = {
    "function_name" = "EXTRACT(resource.labels.function_name)"
  }
}

# Cloud Function Cold Start Metrics
module "function_cold_starts" {
  source       = "../../../modules/observability/metrics"
  name         = "function_cold_starts"
  filter       = <<-EOT
    resource.type="cloud_function"
    textPayload:"cold start"
  EOT
  metric_kind  = "DELTA"
  value_type   = "INT64"
  display_name = "Cloud Function Cold Starts"
  label_extractors = {
    "function_name" = "EXTRACT(resource.labels.function_name)"
  }
}

# Security Metrics - WAF Blocks
module "waf_blocked_requests" {
  source       = "../../../modules/observability/metrics"
  name         = "waf_blocked_requests"
  filter       = <<-EOT
    resource.type="http_load_balancer"
    httpRequest.status=403
    jsonPayload.enforcedSecurityPolicy.name:"carshub-security-policy"
  EOT
  metric_kind  = "DELTA"
  value_type   = "INT64"
  display_name = "WAF Blocked Requests"
  label_extractors = {
    "rule_name" = "EXTRACT(jsonPayload.enforcedSecurityPolicy.name)"
  }
}

# CDN Cache Hit Ratio
module "cdn_cache_hits" {
  source           = "../../../modules/observability/metrics"
  name             = "cdn_cache_hits"
  filter           = <<-EOT
    resource.type="http_load_balancer"
    jsonPayload.cacheId!=""
    jsonPayload.cacheHit=true
  EOT
  metric_kind      = "DELTA"
  value_type       = "INT64"
  display_name     = "CDN Cache Hits"
  label_extractors = {}
}

module "cdn_cache_misses" {
  source           = "../../../modules/observability/metrics"
  name             = "cdn_cache_misses"
  filter           = <<-EOT
    resource.type="http_load_balancer"
    jsonPayload.cacheId!=""
    jsonPayload.cacheHit=false
  EOT
  metric_kind      = "DELTA"
  value_type       = "INT64"
  display_name     = "CDN Cache Misses"
  label_extractors = {}
}

# User Authentication Failures
module "auth_failures" {
  source       = "../../../modules/observability/metrics"
  name         = "authentication_failures"
  filter       = <<-EOT
    resource.type="http_load_balancer"
    httpRequest.requestUrl:"/auth/"
    httpRequest.status=401
  EOT
  metric_kind  = "DELTA"
  value_type   = "INT64"
  display_name = "Authentication Failures"
  label_extractors = {
    "path" = "EXTRACT(httpRequest.requestUrl)"
  }
}

# PubSub Message Processing Metrics
module "pubsub_message_failures" {
  source       = "../../../modules/observability/metrics"
  name         = "pubsub_message_failures"
  filter       = <<-EOT
    resource.type="cloud_pubsub_subscription"
    severity="ERROR"
  EOT
  metric_kind  = "DELTA"
  value_type   = "INT64"
  display_name = "PubSub Message Processing Failures"
  label_extractors = {
    "subscription" = "EXTRACT(resource.labels.subscription_id)"
  }
}

# Alerting Policies
# module "high_error_rate_alert" {
#   source                = "../../../modules/observability/alerts"
#   display_name          = "High Error Rate Alert"
#   combiner              = "OR"
#   notification_channels = [google_monitoring_notification_channel.email_alerts.id]
#   conditions = [
#     {
#       display_name = "HTTP 5xx Error Rate"
#       condition_threshold = {
#         filter          = "metric.type=\"logging.googleapis.com/user/http_5xx_errors\" resource.type=\"http_load_balancer\""
#         duration        = "300s"
#         comparison      = "COMPARISON_GT"
#         threshold_value = 10
#         aggregations = {
#           alignment_period   = "60s"
#           per_series_aligner = "ALIGN_RATE"
#         }
#       }
#     }
#   ]
#   depends_on = [module.http_5xx_errors]
# }

module "database_connection_alert" {
  source                = "../../../modules/observability/alerts"
  display_name          = "Database Connection Alert"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.email_alerts.id]
  conditions = [
    {
      display_name = "Database Connection Errors"
      condition_threshold = {
        filter          = "metric.type=\"logging.googleapis.com/user/database_connection_errors\" resource.type=\"cloudsql_database\""
        duration        = "300s"
        comparison      = "COMPARISON_GT"
        threshold_value = 5
        aggregations = {
          alignment_period   = "60s"
          per_series_aligner = "ALIGN_RATE"
        }
      }
    }
  ]
  depends_on = [module.database_connection_errors]
}

# High Response Time Alert
# module "high_latency_alert" {
#   source       = "../../../modules/observability/alerts"
#   display_name = "High Response Time Alert"
#   combiner     = "OR"
#   notification_channels = [
#     google_monitoring_notification_channel.email_alerts.id
#   ]
#   conditions = [
#     {
#       display_name = "P95 Latency > 2s"
#       condition_threshold = {
#         filter          = "metric.type=\"logging.googleapis.com/user/http_response_time\" resource.type=\"http_load_balancer\""
#         duration        = "300s"
#         comparison      = "COMPARISON_GT"
#         threshold_value = 2000
#         aggregations = {
#           alignment_period     = "60s"
#           per_series_aligner   = "ALIGN_PERCENTILE_95"
#           cross_series_reducer = "REDUCE_MEAN"
#         }
#       }
#     }
#   ]
# }

# Critical - Service Unavailable
module "service_unavailable_alert" {
  source       = "../../../modules/observability/alerts"
  display_name = "CRITICAL: Service Unavailable"
  combiner     = "OR"
  notification_channels = [
    google_monitoring_notification_channel.email_alerts.id,
  ]
  conditions = [
    {
      display_name = "Service Down for 3 minutes"
      condition_threshold = {
        filter          = "metric.type=\"monitoring.googleapis.com/uptime_check/check_passed\" resource.type=\"uptime_url\""
        duration        = "180s"
        comparison      = "COMPARISON_LT"
        threshold_value = 1
      }
    }
  ]
}

# Database CPU Alert
module "database_cpu_alert" {
  source                = "../../../modules/observability/alerts"
  display_name          = "Database High CPU Usage"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.email_alerts.id]
  conditions = [
    {
      display_name = "CPU Usage > 80%"
      condition_threshold = {
        filter          = "metric.type=\"cloudsql.googleapis.com/database/cpu/utilization\" resource.type=\"cloudsql_database\""
        duration        = "300s"
        comparison      = "COMPARISON_GT"
        threshold_value = 0.80
        aggregations = {
          alignment_period   = "60s"
          per_series_aligner = "ALIGN_MEAN"
        }
      }
    }
  ]
}

# Database Memory Alert
module "database_memory_alert" {
  source                = "../../../modules/observability/alerts"
  display_name          = "Database High Memory Usage"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.email_alerts.id]
  conditions = [
    {
      display_name = "Memory Usage > 85%"
      condition_threshold = {
        filter          = "metric.type=\"cloudsql.googleapis.com/database/memory/utilization\" resource.type=\"cloudsql_database\""
        duration        = "300s"
        comparison      = "COMPARISON_GT"
        threshold_value = 0.85
        aggregations = {
          alignment_period   = "60s"
          per_series_aligner = "ALIGN_MEAN"
        }
      }
    }
  ]
}

# Cloud Function Failure Rate Alert
module "function_failure_alert" {
  source                = "../../../modules/observability/alerts"
  display_name          = "Cloud Function High Failure Rate"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.email_alerts.id]
  conditions = [
    {
      display_name = "Function Error Rate > 5%"
      condition_threshold = {
        filter          = "metric.type=\"cloudfunctions.googleapis.com/function/execution_count\" resource.type=\"cloud_function\" metric.label.status!=\"ok\""
        duration        = "300s"
        comparison      = "COMPARISON_GT"
        threshold_value = 5
        aggregations = {
          alignment_period     = "60s"
          per_series_aligner   = "ALIGN_RATE"
          cross_series_reducer = "REDUCE_SUM"
        }
      }
    }
  ]
}

# Disk Space Alert
# module "disk_space_alert" {
#   source                = "../../../modules/observability/alerts"
#   display_name          = "High Disk Usage Alert"
#   combiner              = "OR"
#   notification_channels = [google_monitoring_notification_channel.email_alerts.id]
#   conditions = [
#     {
#       display_name = "Disk Usage > 85%"
#       condition_threshold = {
#         filter          = "metric.type=\"compute.googleapis.com/instance/disk/utilization\" resource.type=\"gce_instance\""
#         duration        = "300s"
#         comparison      = "COMPARISON_GT"
#         threshold_value = 0.85
#       }
#     }
#   ]
# }

# Network Traffic Spike Alert
# module "traffic_spike_alert" {
#   source       = "../../../modules/observability/alerts"
#   display_name = "Unusual Traffic Spike Detected"
#   combiner     = "OR"
#   notification_channels = [
#     google_monitoring_notification_channel.email_alerts.id
#   ]
#   conditions = [
#     {
#       display_name = "Request Rate 200% Above Normal"
#       condition_threshold = {
#         filter          = "metric.type=\"logging.googleapis.com/user/http_request_rate\" resource.type=\"http_load_balancer\""
#         duration        = "120s"
#         comparison      = "COMPARISON_GT"
#         threshold_value = 1000
#         aggregations = {
#           alignment_period   = "60s"
#           per_series_aligner = "ALIGN_RATE"
#         }
#       }
#     }
#   ]
#   depends_on = [module.request_rate_metric]
# }

# SSL Certificate Expiry Alert
# module "ssl_cert_expiry_alert" {
#   source                = "../../../modules/observability/alerts"
#   display_name          = "SSL Certificate Expiring Soon"
#   combiner              = "OR"
#   notification_channels = [google_monitoring_notification_channel.email_alerts.id]
#   conditions = [
#     {
#       display_name = "Certificate Expires in 30 Days"
#       condition_threshold = {
#         filter          = "metric.type=\"loadbalancing.googleapis.com/https/certificate/expiration_time\" resource.type=\"ssl_certificate\""
#         duration        = "3600s"
#         comparison      = "COMPARISON_LT"
#         threshold_value = 2592000 # 30 days in seconds
#       }
#     }
#   ]
# }