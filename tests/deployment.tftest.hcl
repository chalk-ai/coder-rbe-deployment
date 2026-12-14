mock_provider "google" {
  mock_data "google_compute_subnetwork" {
    defaults = {
      network       = "projects/chalk-workstations/global/networks/coder-vpc"
      ip_cidr_range = "10.60.0.0/20"
    }
  }
}

run "regional_fleet" {
  command = plan

  assert {
    condition     = toset(keys(google_compute_instance.nativelink)) == toset(["us-central1", "us-east1", "us-west1"])
    error_message = "The deployment must cover all three current Coder template regions."
  }

  assert {
    condition = alltrue([
      for region, vm in google_compute_instance.nativelink :
      startswith(vm.zone, "${region}-") &&
      vm.machine_type == "n2d-custom-64-131072" &&
      length(vm.network_interface[0].access_config) == 0 &&
      toset([for disk in vm.attached_disk : disk.device_name]) == toset(["cache", "worker-1", "worker-2", "worker-3"])
    ])
    error_message = "Each region must have a private, correctly sized VM with four data disks."
  }

  assert {
    condition = length(google_compute_disk.worker) == 9 && alltrue([
      for disk in google_compute_disk.worker : disk.type == "pd-ssd" && disk.size == 500
      ]) && length(google_compute_disk.cache) == 3 && alltrue([
      for disk in google_compute_disk.cache : disk.type == "pd-ssd" && disk.size == 1024
    ])
    error_message = "Worker scratch and cache disks must preserve the inspected size and SSD class."
  }

  assert {
    condition = alltrue([
      for region, firewall in google_compute_firewall.client :
      firewall.target_tags == toset(["nativelink-${region}"]) &&
      firewall.source_ranges == toset([data.google_compute_subnetwork.coder[region].ip_cidr_range]) &&
      one(firewall.allow).ports == tolist(["50051", "50052"])
    ])
    error_message = "Client ingress should scope the two REAPI ports to the matching Coder subnet."
  }

  assert {
    condition = toset([
      for rule in one(google_dns_record_set.canary.routing_policy).geo : rule.location
      ]) == toset(keys(var.regions)) && one(google_dns_record_set.canary.routing_policy).enable_geo_fencing && (
      google_dns_record_set.canary.name == "bazel-rbe-vm.chalk.internal."
    )
    error_message = "The canary DNS policy must include every deployed region and use a separate DNS name."
  }

  assert {
    condition = alltrue([
      for vm in values(google_compute_instance.nativelink) :
      strcontains(vm.metadata["startup-script"], "nativelink-worker@3.service") &&
      strcontains(vm.metadata["startup-script"], "CPUQuota=2000%") &&
      strcontains(vm.metadata["startup-script"], "IPAddressDeny=any") &&
      strcontains(vm.metadata["startup-script"], "ReadWritePaths=/srv/nativelink/worker-%i\n") &&
      !strcontains(vm.metadata["startup-script"], "svc.cluster.local")
    ])
    error_message = "Startup must run all workers, reserve CPU capacity, and restrict their outbound networking."
  }
}

run "single_region_canary" {
  command = plan

  variables {
    regions = {
      us-east1 = { zone = "us-east1-b", subnet = "coder-us-east1" }
    }
  }

  assert {
    condition = length(google_compute_instance.nativelink) == 1 && (
      one(one(google_dns_record_set.canary.routing_policy).geo).location == "us-east1"
    )
    error_message = "A one-region canary must create one VM and publish one regional target."
  }
}

run "reject_mismatched_zone" {
  command = plan

  variables {
    regions = {
      us-east1 = { zone = "us-central1-a", subnet = "coder-us-east1" }
    }
  }

  expect_failures = [var.regions]
}

run "autoscaled_worker_pool" {
  command = apply

  variables {
    deployment_name   = "nativelink-rbe"
    canary_hostname   = "bazel-rbe-pool.chalk.internal"
    autoscale_workers = true
    regions = {
      us-central1 = { zone = "us-central1-a", subnet = "coder-us-central1" }
    }
  }

  override_resource {
    target = google_compute_address.nativelink["us-central1"]
    values = { address = "10.60.0.27" }
  }

  assert {
    condition = (
      google_compute_instance.nativelink["us-central1"].name == "nativelink-rbe-scheduler-us-central1" &&
      google_compute_instance.nativelink["us-central1"].machine_type == "n2-custom-8-24576" &&
      length(google_compute_instance.nativelink["us-central1"].attached_disk) == 1 &&
      length(google_compute_disk.worker) == 0 &&
      strcontains(local.server_startup, "mount_disk cache /srv/nativelink/cache xfs") &&
      !strcontains(local.server_startup, "nativelink-worker@")
    )
    error_message = "The regional scheduler VM must run the cache with XFS and no local workers."
  }

  assert {
    condition = (
      google_compute_instance_group_manager.worker["us-central1"].name == "nativelink-rbe-worker-us-central1" &&
      google_compute_instance_group_manager.worker["us-central1"].zone == "us-central1-a" &&
      one(google_compute_instance_group_manager.worker["us-central1"].update_policy).max_unavailable_fixed == 0 &&
      length(google_compute_instance_template.worker["us-central1"].network_interface[0].access_config) == 0 &&
      strcontains(google_compute_instance_template.worker["us-central1"].metadata["startup-script"], "IPAddressAllow=localhost 10.60.0.27/32") &&
      !strcontains(google_compute_instance_template.worker["us-central1"].metadata["startup-script"], "nativelink-scheduler.service")
    )
    error_message = "Worker VMs must be private, colocated with the scheduler, and restricted to the scheduler address."
  }

  assert {
    condition = (
      one(google_compute_autoscaler.worker["us-central1"].autoscaling_policy).min_replicas == 3 &&
      one(google_compute_autoscaler.worker["us-central1"].autoscaling_policy).max_replicas == 10 &&
      one(google_compute_autoscaler.worker["us-central1"].autoscaling_policy).stabilization_period == 600 &&
      one(one(google_compute_autoscaler.worker["us-central1"].autoscaling_policy).cpu_utilization).target == 0.4
    )
    error_message = "The worker group must preserve the existing replica range and CPU scaling threshold."
  }

  assert {
    condition = (
      google_compute_firewall.worker_api["us-central1"].source_tags == toset(["nativelink-rbe-worker-us-central1"]) &&
      one(google_compute_firewall.worker_api["us-central1"].allow).ports == tolist(["50051", "50061"]) &&
      one(google_compute_firewall.client["us-central1"].allow).ports == tolist(["50051", "50052"]) &&
      google_dns_record_set.canary.name == "bazel-rbe-pool.chalk.internal."
    )
    error_message = "Only tagged workers should get the worker API rule, and the test environment needs its own DNS record."
  }
}
