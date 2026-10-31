#!/usr/bin/env bash
# Regenerate the batch-call executor from batchops.toml (batchcalls repo).
set -euo pipefail
cd "$(dirname "$0")/.."
cargo run -q --manifest-path ../utils/batchcalls/Cargo.toml -p batchcalls-codegen --bin batchcalls-gen -- \
  batchops.toml \
  --solidity src/generated/EventBatcherBatchExec.sol \
  --js site/src/generated-batch.mjs \
  "$@"
