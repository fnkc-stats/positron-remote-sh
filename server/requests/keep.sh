#!/usr/bin/env bash
# keep <project>: keep the user's running project for 3 more days without a window (docs/spec.md «Requests»;
# src/agent.ts keep). The container's idle watch reads /run/fnkc-keep. Result: {"until": "<ISO time>"}, now plus
# 3 days of idle checks (4320 × idleCheckSeconds, default 60 s). A project that does not run is an error.
# Capability long-running-v1 is declared by busy.sh.
# shellcheck source=server/lib/request.sh
source "$FNKC_LIB/request.sh"
# shellcheck source=server/lib/docker.sh
source "$FNKC_LIB/docker.sh"
# shellcheck source=server/lib/lock.sh
source "$FNKC_LIB/lock.sh"

project="$1"
name="$(project_container "$FNKC_USER" "$project")"
lock_acquire "$(project_lock "$FNKC_USER" "$project")"

container="$(own_object container "$FNKC_USER" "$project" "$name")"
if [[ -z "$container" || "$(jq -r '.[0].State.Running == true' <<<"$container")" != true ]]; then
  fail "$project is not running"
fi

# Touch by the ID that was inspected and owner-checked, not by name, as busy.sh: a container that took the name in
# between is never the one exec'd (R157, R179).
id="$(jq -r '.[0].Id // "" | strings' <<<"$container")"
is_match '[0-9a-f]{64}' "$id" 64 || die "cannot inspect container: unexpected ID from docker"
docker_ok -- exec -- "$id" touch /run/fnkc-keep >/dev/null

check="${CFG_IDLE_CHECK_SECONDS:-60}"
now_ms="$(date -u +%s%3N)"
is_uint "$now_ms" || die "keep: cannot read the clock"
until_ms=$((now_ms + CONTAINER_BUSY_STOP_MINUTES * check * 1000))
printf -v frac '%03d' "$((until_ms % 1000))"
until_iso="$(date -u -d "@$((until_ms / 1000))" '+%Y-%m-%dT%H:%M:%S').${frac}Z"
jq -cn --arg until "$until_iso" '{until: $until}'
