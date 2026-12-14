# Coder NativeLink deployment

Terraform for private NativeLink remote execution and caching on Compute Engine. The `rbe` environment runs a scheduler and XFS-backed cache on one VM per configured region and scales a separate worker pool from three to ten VMs. The `canary-central` environment runs three workers on one VM.

## Review a deployment

From the repo root, initialize the environment's dedicated state and review its plan.

```sh
export TF_DATA_DIR="$PWD/.terraform-rbe"
terraform init -reconfigure -backend-config=environments/rbe.gcs.hcl
terraform plan -var-file=environments/rbe.tfvars
```

Use a different Terraform data directory and the corresponding backend and variable files for another environment.

## Test

```sh
terraform fmt -check -recursive
terraform init -backend=false
terraform validate
terraform test
```

From a Coder VM in the deployment's region, run the smoke test with that environment's cache and executor endpoints. The test verifies remote execution and then a remote cache hit.

```sh
tests/smoke.sh grpc://bazel-rbe-pool.chalk.internal:50051 grpc://bazel-rbe-pool.chalk.internal:50052
```
