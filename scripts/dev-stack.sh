#!/usr/bin/env bash
# Start the services used by Scout on loopback, preserving local database volumes.
set -euo pipefail
cd "$(dirname "$0")/.."
# Supabase uses service aliases such as "kong" inside the Docker network.
# Keep separate project IDs on distinct networks even when they share a checkout host.
project=$(python3 -c 'import tomllib; print(tomllib.load(open("supabase/config.toml", "rb"))["project_id"])')
network="${project}_development"
legacy_network=scout_development
legacy_containers=
if [[ "$network" != "$legacy_network" ]]; then
  legacy_containers=$(docker ps --all --quiet --filter "label=com.supabase.cli.project=$project" \
    --filter "network=$legacy_network")
fi
if [[ -z "$legacy_containers" ]]; then
  # A previously configured dedicated network can have an operator-chosen name.
  existing=$(docker inspect --format '{{.HostConfig.NetworkMode}}' "supabase_db_${project}" 2>/dev/null || true)
  network=${existing:-$network}
fi
if ! docker network inspect "$network" >/dev/null 2>&1; then
  docker network create --driver bridge \
    --opt com.docker.network.bridge.host_binding_ipv4=127.0.0.1 "$network" >/dev/null
fi
bind=$(docker network inspect --format '{{index .Options "com.docker.network.bridge.host_binding_ipv4"}}' "$network")
[[ "$bind" == 127.0.0.1 ]] || { echo "Expected a loopback Docker network named $network" >&2; exit 1; }
# During a rolling upgrade, the default project can still have another project's
# service aliases on its network. Leave that project's state under its own checkout.
foreign=$(docker ps --filter "network=$network" --filter label=com.supabase.cli.project \
  --format '{{.Label "com.supabase.cli.project"}}' | awk -v own="$project" 'NF && $0 != own' | sort -u)
if [[ -n "$foreign" ]]; then
  echo "Supabase projects share $network. Move these projects to dedicated networks before starting $project:" >&2
  echo "$foreign" >&2
  exit 1
fi
if [[ -n "$legacy_containers" ]]; then
  # Existing containers ignore a different --network-id on start. Supabase's
  # default stop preserves the project volumes for the subsequent start.
  echo "Moving $project from $legacy_network to $network, preserving its local data."
  supabase stop --project-id "$project"
fi
edge="supabase_edge_runtime_${project}"
was_running=$(docker inspect --format '{{.State.Running}}' "$edge" 2>/dev/null || true)
if [[ "$was_running" == true ]]; then
  # The CLI records routes and JWT settings when it creates the Edge container.
  # Restarting that same container only reloads its mounted source files.
  routes=$(docker exec "$edge" printenv SUPABASE_INTERNAL_FUNCTIONS_CONFIG)
  if ! python3 -c '
import json, pathlib, sys, tomllib
configured = tomllib.loads(pathlib.Path("supabase/config.toml").read_text()).get("functions", {})
expected = {p.parent.name: configured.get(p.parent.name, {}).get("verify_jwt", True)
            for p in pathlib.Path("supabase/functions").glob("*/index.ts")
            if not p.parent.name.startswith("_") and configured.get(p.parent.name, {}).get("enabled", True)}
registered = {name: route["verifyJWT"] for name, route in json.load(sys.stdin).items()}
sys.exit(expected != registered)
' <<< "$routes"; then
    echo "Refreshing the local Edge route registry for $project, preserving its data."
    supabase stop --project-id "$project"
    was_running=false
  fi
fi
supabase start --network-id "$network" -x studio,postgres-meta,storage-api,imgproxy,realtime,logflare,vector,inbucket
supabase migration up --local --include-all
if [[ "$was_running" == true ]]; then
  # Git checkouts replace individual schema files mounted by the Supabase CLI.
  # Rebind those paths and reload running Edge workers against the new contracts.
  docker restart "$edge" >/dev/null
fi
