variable "project" {
  type    = string
  default = "chalk-workstations"
}

variable "deployment_name" {
  description = "Prefix for VM, disk, address and firewall names. Use a unique prefix for temporary deployments."
  type        = string
  default     = "nativelink"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,30}[a-z0-9]$", var.deployment_name))
    error_message = "Use a GCE-compatible prefix of 2 to 32 characters."
  }
}

variable "autoscale_workers" {
  description = "Run a dedicated scheduler/cache VM and an autoscaled worker VM group in each region."
  type        = bool
  default     = false
}

variable "canary_hostname" {
  description = "Private DNS name for this deployment's regional canary policy."
  type        = string
  default     = "bazel-rbe-vm.chalk.internal"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*[a-z0-9]\\.chalk\\.internal$", var.canary_hostname))
    error_message = "Use a hostname in chalk.internal, without the trailing dot."
  }
}

variable "service_account_email" {
  description = "Existing GCE service account with read access to the Nix cache."
  type        = string
  default     = "coder-sandbox-nix@chalk-workstations.iam.gserviceaccount.com"
}

variable "regions" {
  description = "GCE location for each Coder template region. Use a subset for a canary."
  type = map(object({
    zone   = string
    subnet = string
  }))
  default = {
    us-central1 = { zone = "us-central1-a", subnet = "coder-us-central1" }
    us-east1    = { zone = "us-east1-b", subnet = "coder-us-east1" }
    us-west1    = { zone = "us-west1-a", subnet = "coder-us-west1" }
  }

  validation {
    condition = length(var.regions) > 0 && alltrue([
      for region, site in var.regions : can(regex("^${region}-[a-z]$", site.zone))
    ])
    error_message = "Each zone must be in the region that keys its entry."
  }
}

variable "nix_cache_bucket" {
  type    = string
  default = "chalk-ci-binary-cache"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9._-]+[a-z0-9]$", var.nix_cache_bucket))
    error_message = "Provide a Google Cloud Storage bucket name."
  }
}

locals {
  standalone_worker_cpus = { "1" = 18, "2" = 20, "3" = 18 }
  worker_ids             = var.autoscale_workers ? toset([]) : toset(keys(local.standalone_worker_cpus))
  worker_disks = merge([
    for region in keys(var.regions) : {
      for worker in local.worker_ids : "${region}-worker-${worker}" => {
        region = region
        worker = worker
      }
    }
  ]...)
  image = "ubuntu-os-cloud/ubuntu-2404-noble-amd64-v20261210"
  server_names = {
    for region in keys(var.regions) :
    region => var.autoscale_workers ? "${var.deployment_name}-scheduler-${region}" : "${var.deployment_name}-${region}"
  }
  worker_pool_regions = var.autoscale_workers ? var.regions : {}
  worker_pool_names   = { for region in keys(local.worker_pool_regions) : region => "${var.deployment_name}-worker-${region}" }
  startup_files = {
    cache_config     = filebase64("${path.module}/config/cache.json5")
    scheduler_config = filebase64("${path.module}/config/scheduler.json5")
    nix_paths        = filebase64("${path.module}/config/nix-paths.txt")
    gcs_proxy        = filebase64("${path.module}/config/gcs-proxy.py")
    nix_cache_bucket = var.nix_cache_bucket
  }
  server_startup = templatefile("${path.module}/startup.sh.tftpl", merge(local.startup_files, {
    run_control    = true
    worker_address = "127.0.0.1"
    scheduler_config = var.autoscale_workers ? base64encode(replace(
      file("${path.module}/config/scheduler.json5"), "127.0.0.1:50061", "0.0.0.0:50061"
    )) : local.startup_files.scheduler_config
    worker_cpus = var.autoscale_workers ? {} : local.standalone_worker_cpus
    workers = {
      for worker in local.worker_ids : worker => base64encode(templatefile("${path.module}/config/worker.json5.tftpl", {
        worker         = worker
        cpus           = local.standalone_worker_cpus[worker]
        worker_address = "127.0.0.1"
      }))
    }
  }))

}

data "google_compute_subnetwork" "coder" {
  for_each = var.regions
  name     = each.value.subnet
  region   = each.key
}

resource "google_compute_address" "nativelink" {
  for_each     = var.regions
  name         = local.server_names[each.key]
  region       = each.key
  address_type = "INTERNAL"
  subnetwork   = data.google_compute_subnetwork.coder[each.key].id
}

resource "google_compute_firewall" "client" {
  for_each = var.regions
  name     = "${local.server_names[each.key]}-clients"
  network  = data.google_compute_subnetwork.coder[each.key].network

  target_tags   = [local.server_names[each.key]]
  source_ranges = [data.google_compute_subnetwork.coder[each.key].ip_cidr_range]

  allow {
    protocol = "tcp"
    ports    = ["50051", "50052"]
  }
}

resource "google_compute_disk" "cache" {
  for_each = var.regions
  name     = "${local.server_names[each.key]}-cache"
  type     = "pd-ssd"
  size     = 1024
  zone     = each.value.zone

  lifecycle {
    prevent_destroy = true
  }
}

resource "google_compute_disk" "worker" {
  for_each = local.worker_disks
  name     = "${var.deployment_name}-${each.key}"
  type     = "pd-ssd"
  size     = 500
  zone     = var.regions[each.value.region].zone
}

resource "google_compute_instance" "nativelink" {
  for_each     = var.regions
  name         = local.server_names[each.key]
  zone         = each.value.zone
  machine_type = var.autoscale_workers ? "n2-custom-8-24576" : "n2d-custom-64-131072"
  tags         = [local.server_names[each.key], "iap-ssh"]

  boot_disk {
    initialize_params {
      image = local.image
      size  = 50
      type  = "pd-balanced"
    }
  }

  attached_disk {
    source      = google_compute_disk.cache[each.key].id
    device_name = "cache"
  }

  dynamic "attached_disk" {
    for_each = local.worker_ids
    content {
      source      = google_compute_disk.worker["${each.key}-worker-${attached_disk.value}"].id
      device_name = "worker-${attached_disk.value}"
    }
  }

  network_interface {
    subnetwork = data.google_compute_subnetwork.coder[each.key].id
    network_ip = google_compute_address.nativelink[each.key].address
  }

  dynamic "service_account" {
    for_each = var.autoscale_workers ? [] : [var.service_account_email]
    content {
      email  = service_account.value
      scopes = ["https://www.googleapis.com/auth/devstorage.read_only"]
    }
  }

  shielded_instance_config {
    enable_secure_boot = true
  }

  metadata = {
    enable-oslogin = "TRUE"
    startup-script = local.server_startup
  }

}

resource "google_dns_record_set" "canary" {
  name         = "${var.canary_hostname}."
  managed_zone = "coder-private"
  ttl          = 60
  type         = "A"

  routing_policy {
    enable_geo_fencing = true

    dynamic "geo" {
      for_each = google_compute_address.nativelink
      content {
        location = geo.key
        rrdatas  = [geo.value.address]
      }
    }
  }
}

output "regional_addresses" {
  description = "Private client IPs by Coder region."
  value       = { for region, address in google_compute_address.nativelink : region => address.address }
}

output "canary_endpoints" {
  value = {
    cache    = "grpc://${var.canary_hostname}:50051"
    executor = "grpc://${var.canary_hostname}:50052"
  }
}
