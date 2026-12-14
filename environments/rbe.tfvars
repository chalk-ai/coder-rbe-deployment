deployment_name   = "nativelink-rbe"
canary_hostname   = "bazel-rbe-pool.chalk.internal"
autoscale_workers = true
regions = {
  us-central1 = { zone = "us-central1-a", subnet = "coder-us-central1" }
}
