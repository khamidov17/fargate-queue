#!/usr/bin/env bash
# Run a k6 script inside the compose network using the pinned grafana/k6 image.
# Usage: load/run-k6.sh <script.js> <summary-output.json> [k6 args]   (env passes through RATE, DURATION, ...)
set -euo pipefail
cd "$(dirname "$0")/.."
script=$1 out=$2; shift 2
mkdir -p "$(dirname "$out")"
network="$(docker compose ps -q api | head -1 | xargs docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}')"
envs=()
for name in RATE DURATION TEXT_REPEAT POLL_MS JOB_TIMEOUT_MS PREALLOC MAX_VUS VUS JOBS; do
  [[ -n "${!name:-}" ]] && envs+=(-e "$name=${!name}")
done
docker run --rm --network "$network" -e BASE_URL=http://api:8080 ${envs[@]+"${envs[@]}"} \
  -v "$PWD/load:/load:ro" -v "$PWD/$(dirname "$out"):/out" grafana/k6:1.2.3 \
  run --quiet --summary-export "/out/$(basename "$out")" "/load/${script#load/}" "$@"
