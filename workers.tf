resource "google_compute_firewall" "worker_api" {
  for_each = local.worker_pool_regions
  name     = "${local.server_names[each.key]}-workers"
  network  = data.google_compute_subnetwork.coder[each.key].network

  target_tags = [local.server_names[each.key]]
  source_tags = [local.worker_pool_names[each.key]]

  allow {
    protocol = "tcp"
    ports    = ["50051", "50061"]
  }
}

resource "google_compute_instance_template" "worker" {
  for_each     = local.worker_pool_regions
  name_prefix  = "${local.worker_pool_names[each.key]}-"
  machine_type = "n2-custom-24-40960"
  tags         = [local.worker_pool_names[each.key], "iap-ssh"]

  disk {
    source_image = local.image
    disk_size_gb = 50
    disk_type    = "pd-balanced"
    auto_delete  = true
    boot         = true
  }

  disk {
    device_name  = "worker-1"
    disk_size_gb = 500
    disk_type    = "pd-ssd"
    auto_delete  = true
    boot         = false
  }

  network_interface {
    subnetwork = data.google_compute_subnetwork.coder[each.key].id
  }

  service_account {
    email  = var.service_account_email
    scopes = ["https://www.googleapis.com/auth/devstorage.read_only"]
  }

  shielded_instance_config {
    enable_secure_boot = true
  }

  metadata = {
    enable-oslogin = "TRUE"
    startup-script = templatefile("${path.module}/startup.sh.tftpl", merge(local.startup_files, {
      run_control    = false
      worker_address = google_compute_address.nativelink[each.key].address
      worker_cpus    = { "1" = 20 }
      workers = {
        "1" = base64encode(templatefile("${path.module}/config/worker.json5.tftpl", {
          worker         = "1"
          cpus           = 20
          worker_address = google_compute_address.nativelink[each.key].address
        }))
      }
    }))
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "google_compute_instance_group_manager" "worker" {
  for_each           = local.worker_pool_regions
  name               = local.worker_pool_names[each.key]
  base_instance_name = local.worker_pool_names[each.key]
  zone               = each.value.zone
  target_size        = 3

  version {
    instance_template = google_compute_instance_template.worker[each.key].self_link_unique
  }

  update_policy {
    type                  = "PROACTIVE"
    minimal_action        = "REPLACE"
    replacement_method    = "SUBSTITUTE"
    max_surge_fixed       = 1
    max_unavailable_fixed = 0
  }

  lifecycle {
    # The autoscaler owns the running size once the group has been created.
    ignore_changes = [target_size]
  }

  depends_on = [google_compute_instance.nativelink, google_compute_firewall.worker_api]
}

resource "google_compute_autoscaler" "worker" {
  for_each = local.worker_pool_regions
  name     = local.worker_pool_names[each.key]
  zone     = each.value.zone
  target   = google_compute_instance_group_manager.worker[each.key].id

  autoscaling_policy {
    min_replicas         = 3
    max_replicas         = 10
    cooldown_period      = 120
    stabilization_period = 600

    cpu_utilization {
      # GKE targets 60% of a 16-vCPU request. 9.6 busy CPUs is 40% of 24 VM vCPUs.
      target = 0.4
    }
  }
}

output "worker_pools" {
  description = "Names of the autoscaled worker pools by region."
  value       = { for region, pool in google_compute_instance_group_manager.worker : region => pool.name }
}
