#!/usr/bin/env bash
# Run from any directory. Writes separate exports for each local trial.
set -euo pipefail
cd "$(dirname "$0")/.."
output=${1:-$(mktemp -d)}
mkdir -p "$output"
printf 'Writing k6 summaries to %s\n' "$output"
docker compose up -d --build --wait
for mode in baseline optimized; do
  cache=true
  if [[ "$mode" == baseline ]]; then cache=false; fi
  RESULT_CACHE_ENABLED="$cache" docker compose up -d --force-recreate --no-deps --wait api
  # Preserve the baseline summary if it misses a latency target; still run the optimized trial.
  status=0
  BASE_URL=http://127.0.0.1:8080 k6 run --summary-export "$output/$mode.json" load/poll-results.js || status=$?
  if [[ "$status" == 99 && "$mode" == baseline ]]; then
    echo 'The baseline missed a threshold; continuing with the optimized trial.'
  elif [[ "$status" != 0 ]]; then
    exit "$status"
  fi
done
