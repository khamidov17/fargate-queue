#!/usr/bin/env bash
# Worker drain throughput vs worker count. Preloads JOBS pending rows directly in
# PostgreSQL, starts N worker containers, and times the drain. Each count is measured
# REPS times (default 3); the JSON keeps every sample and the median.
# Usage: load/worker-throughput.sh <output.json> [worker counts...]   (default 1 2 4)
set -euo pipefail
cd "$(dirname "$0")/.."
out=$1; shift
counts=("${@:-1 2 4}")
[[ ${#counts[@]} -eq 1 ]] && read -ra counts <<<"${counts[0]}"
jobs=${JOBS:-6000}
repeat=${TEXT_REPEAT:-40}
reps=${REPS:-3}
psql() { docker compose exec -T postgres psql -U queue -d queue -qAt "$@"; }
docker compose up -d --wait postgres redis api >/dev/null 2>&1
rows=()
for n in "${counts[@]}"; do
  samples=()
  for _ in $(seq "$reps"); do
    docker compose stop worker >/dev/null 2>&1 || true
    psql -c "TRUNCATE jobs" >/dev/null
    psql -c "INSERT INTO jobs(id,body) SELECT gen_random_uuid(), repeat('queue jobs analysis worker token'||g||' ', $repeat) FROM generate_series(1,$jobs) g" >/dev/null
    psql -c "ANALYZE jobs" >/dev/null  # fresh planner statistics, as autovacuum would provide
    docker compose up -d --scale worker="$n" --no-recreate worker >/dev/null 2>&1
    # Time from the first observed completion to the last, sampled every 100 ms.
    first=""; first_done=0
    while :; do
      done_count=$(psql -c "SELECT count(*) FROM jobs WHERE status='completed'")
      now=$(python3 -c 'import time;print(time.time())')
      if [[ -z "$first" && "$done_count" -gt 0 ]]; then first=$now; first_done=$done_count; fi
      [[ "$done_count" -ge "$jobs" ]] && break
      sleep 0.1
    done
    elapsed=$(python3 -c "print(round($now-$first,3))")
    rate=$(python3 -c "print(round(($jobs-$first_done)/$elapsed,1))")
    echo "workers=$n jobs=$jobs drain_s=$elapsed jobs_per_s=$rate" >&2
    samples+=("$rate")
  done
  median=$(python3 -c "import statistics,sys;print(statistics.median(map(float,sys.argv[1:])))" "${samples[@]}")
  rows+=("{\"workers\":$n,\"jobs\":$jobs,\"jobs_per_second_samples\":[$(IFS=,; echo "${samples[*]}")],\"jobs_per_second_median\":$median}")
done
printf '{"text_repeat":%s,"samples_per_count":%s,"results":[%s]}\n' "$repeat" "$reps" "$(IFS=,; echo "${rows[*]}")" > "$out"
docker compose up -d --scale worker=1 --no-recreate worker >/dev/null 2>&1
