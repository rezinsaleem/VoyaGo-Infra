#!/usr/bin/env bash
# Each service owns its .proto; the gateway keeps a copy of every one.
# This fails if any copy has drifted from the owning service's version.
# Whitespace-only differences are ignored.
#
# Usage: scripts/check-protos.sh   (run from anywhere; repos must be siblings)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GATEWAY="$ROOT/VoyaGo-ApiGateway/proto"

declare -a PAIRS=(
  "user:VoyaGo-User-Service"
  "auth:VoyaGo-Auth-Service"
  "ride:VoyaGo-Ride-Service"
  "chat:VoyaGo-Chat-Service"
)

status=0
for pair in "${PAIRS[@]}"; do
  name="${pair%%:*}"
  repo="${pair#*:}"
  owner="$ROOT/$repo/proto/$name.proto"
  copy="$GATEWAY/$name.proto"

  if [[ ! -f "$owner" || ! -f "$copy" ]]; then
    echo "MISSING  $name.proto (looked in $repo/proto and VoyaGo-ApiGateway/proto)"
    status=1
    continue
  fi

  if diff -q -w -B "$owner" "$copy" >/dev/null; then
    echo "OK       $name.proto"
  else
    echo "DRIFT    $name.proto differs between $repo and VoyaGo-ApiGateway:"
    diff -u -w -B "$owner" "$copy" | sed 's/^/         /' || true
    status=1
  fi
done

exit $status
