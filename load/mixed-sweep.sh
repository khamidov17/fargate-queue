#!/usr/bin/env bash
# Run load/mixed.js at several arrival rates against a clean queue.
# Usage: load/mixed-sweep.sh <output-prefix> <rate...>     e.g. load/mixed-sweep.sh load/results/mixed/before 100 200 300
set -euo pipefail
cd "$(dirname "$0")/.."
prefix=$1; shift
for rate in "$@"; do
  docker compose exec -T postgres psql -U queue -d queue -qAt -c "TRUNCATE jobs" >/dev/null
  docker compose exec -T postgres psql -U queue -d queue -qAt -c "ANALYZE jobs" >/dev/null
  sleep 3
  RATE=$rate DURATION="${DURATION:-30s}" load/run-k6.sh load/mixed.js "$prefix-${rate}rps.json" > "$prefix-${rate}rps.txt" 2>&1 || true
  echo "rate=$rate: $(grep -E 'completed_jobs|job_failures\.' "$prefix-${rate}rps.txt" | tr -s ' ' | tr '\n' ' ')" >&2
done
