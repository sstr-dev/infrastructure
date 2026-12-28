#!/usr/bin/env bash
# Switch the NetBird compose stacks off and on again without deleting anything.
#   netbird-stacks.sh status|off|on
# off: remembers the running containers and their restart policy, sets the policy to "no" (otherwise
#      "always" containers return after a reboot) and stops them. Containers, networks, volumes stay.
# on:  restores the policies and starts exactly the remembered containers.
# Do not use "docker compose down": it deletes the network, and the br-<id> name in nftables changes.
set -euo pipefail

read -ra PROJECTS <<<"${NETBIRD_PROJECTS:-docker-stacks netbird}"
STATE=${NETBIRD_STATE:-/var/lib/netbird-stacks/state}
WAIT=${NETBIRD_WAIT:-90} # seconds

die() { echo "ERROR: $*" >&2; exit 1; }

containers() { # [docker ps args]; names of all project containers
  local p
  for p in "${PROJECTS[@]}"; do
    docker ps "$@" --filter "label=com.docker.compose.project=$p" --format '{{.Names}}'
  done
}

policy() { # name -> no | always | unless-stopped | on-failure[:N]
  docker inspect -f '{{.HostConfig.RestartPolicy.Name}}{{if .HostConfig.RestartPolicy.MaximumRetryCount}}:{{.HostConfig.RestartPolicy.MaximumRetryCount}}{{end}}' "$1"
}

has_deps() { [[ -n $(docker inspect -f '{{with index .Config.Labels "com.docker.compose.depends_on"}}{{.}}{{end}}' "$1") ]]; }

health() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$1" 2>/dev/null || true; }

# Status, not .State.Running: that is also true while a container is in a restart loop.
running() { [[ $(docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null) == running ]]; }

status() {
  local p
  for p in "${PROJECTS[@]}"; do
    echo "== $p"
    docker ps -a --filter "label=com.docker.compose.project=$p" --format '{{.Names}}: {{.Status}}'
  done
  if [[ -s $STATE ]]; then
    echo "== switched off, \"on\" will start:"
    cut -f1 "$STATE"
  else
    echo "== not switched off by this script"
  fi
}

off() {
  local names name first=() last=()
  names=$(containers)
  [[ -n $names ]] || { echo "Nothing is running."; return; }

  # Containers with dependencies go last in the state file: started last, stopped first.
  for name in $names; do
    if has_deps "$name"; then last+=("$name"); else first+=("$name"); fi
  done

  # Write the state before changing anything. Existing entries win: after an aborted run the policy is already "no".
  mkdir -p "$(dirname "$STATE")"
  touch "$STATE"
  for name in "${first[@]}" "${last[@]}"; do
    cut -f1 "$STATE" | grep -Fxq -- "$name" || printf '%s\t%s\n' "$name" "$(policy "$name")" >>"$STATE"
  done

  for name in $names; do docker update --restart=no "$name" >/dev/null; done
  if ((${#last[@]})); then docker stop "${last[@]}"; fi
  if ((${#first[@]})); then docker stop "${first[@]}"; fi

  [[ -z $(containers) ]] || die "still running: $(containers | xargs)"
  echo "NetBird is off. Switch on again: $0 on"
}

on() {
  local name restart end bad
  [[ -s $STATE ]] || die "no saved state in $STATE (not switched off by this script)"
  while IFS=$'\t' read -r name restart; do
    docker inspect "$name" >/dev/null 2>&1 || die "container $name no longer exists, nothing started"
  done <"$STATE"

  while IFS=$'\t' read -r name restart <&3; do
    docker update --restart="$restart" "$name" >/dev/null
    docker start "$name"
    end=$((SECONDS + WAIT))
    while [[ $(health "$name") == starting ]] && ((SECONDS < end)); do sleep 1; done
    [[ $(health "$name") != unhealthy ]] || echo "WARNING: $name is unhealthy" >&2
  done 3<"$STATE"

  # NetBird management restarts itself until Zitadel answers: require 10 s in a row with everything running.
  end=$((SECONDS + WAIT))
  local ok=0
  while ((ok < 10)); do
    bad=""
    while IFS=$'\t' read -r name restart; do running "$name" || bad+=" $name"; done <"$STATE"
    if [[ -z $bad ]]; then ok=$((ok + 1)); else ok=0; fi
    ((SECONDS < end)) || die "not stable:${bad:- timeout}. State kept, check: docker logs <name>"
    sleep 1
  done
  rm -f "$STATE"
  echo "NetBird is on."
}

case ${1:-} in
  status | off | on) "$1" ;;
  *) echo "Usage: $0 status|off|on" >&2; exit 2 ;;
esac
