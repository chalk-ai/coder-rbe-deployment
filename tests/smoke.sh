#!/bin/bash
# Run from a trusted Coder VM for a real regional check. Defaults to canary DNS.
set -euo pipefail
cache=${1:-grpc://bazel-rbe-vm.chalk.internal:50051}
executor=${2:-grpc://bazel-rbe-vm.chalk.internal:50052}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
touch MODULE.bazel
# A unique input forces execution while keeping the two builds' action keys equal.
basename "$tmp" > run-id
cat > BUILD.bazel <<'BAZEL'
genrule(
    name = "smoke",
    srcs = ["run-id"],
    outs = ["result"],
    cmd = "cat $(location run-id) > $@ && uname -s >> $@",
)
BAZEL

build() {
  local output_base=$1
  shift
  bazel --ignore_all_rc_files --output_base="$tmp/$output_base" --digest_function=blake3 --batch build \
    --remote_cache="$cache" --remote_executor="$executor" \
    --remote_default_exec_properties=OSFamily=linux \
    --remote_default_exec_properties=cpu_count=20 \
    --noremote_local_fallback --remote_download_outputs=all \
    --spawn_strategy=remote --color=no "$@" //:smoke
  [[ "$(tail -n 1 bazel-bin/result)" == "Linux" ]]
}

build first --noremote_accept_cached 2>&1 | tee first.log
grep -Eq '[[:digit:]]+ remote([,.]|$)' first.log
build second 2>&1 | tee second.log
grep -Eq '[[:digit:]]+ remote cache hit' second.log
