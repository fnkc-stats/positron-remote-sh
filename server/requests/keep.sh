#!/usr/bin/env bash
# keep <project>: keep the user's running project for 3 more days without a window (docs/spec.md «Requests»;
# src/agent.ts keep). The container's idle watch reads /run/fnkc-keep. Result: {"until": "<ISO time>"}, now plus
# 3 days of idle checks (4320 × idleCheckSeconds, default 60 s). A project that does not run is an error.
# Capability long-running-v1 is declared by busy.sh.
source "$FNKC_LIB/request.sh"
source "$FNKC_LIB/config.sh"
config_file=''
[[ ! -e "$FNKC_AGENT_CONFIG" ]] || config_file="$FNKC_AGENT_CONFIG"
config_require "$config_file"
# agent.json lockDir; read by lock.sh when it is sourced below (until R45 sets it for every request).
# shellcheck disable=SC2034
FNKC_LOCK_DIR="$CFG_LOCK_DIR"
source "$FNKC_LIB/docker.sh"
source "$FNKC_LIB/lock.sh"

# A container that computes with no window stops 3 days after the last one (BUSY_STOP_MINUTES), counted in idle checks.
BUSY_STOP_MINUTES=$((3 * 24 * 60))

project="$1"
name="$(project_container "$FNKC_USER" "$project")"
lock_acquire "$(project_lock "$FNKC_USER" "$project")"

container="$(own_object container "$FNKC_USER" "$project" "$name")"
if [[ -z "$container" || "$(jq -r '.[0].State.Running == true' <<<"$container")" != true ]]; then
  fail "$project is not running"
fi

docker_ok -- exec -- "$name" touch /run/fnkc-keep >/dev/null

check="${CFG_IDLE_CHECK_SECONDS:-60}"
now_ms="$(date -u +%s%3N)"
is_uint "$now_ms" || die "keep: cannot read the clock"
until_ms=$((now_ms + BUSY_STOP_MINUTES * check * 1000))
printf -v frac '%03d' "$((until_ms % 1000))"
until_iso="$(date -u -d "@$((until_ms / 1000))" '+%Y-%m-%dT%H:%M:%S').${frac}Z"
jq -cn --arg until "$until_iso" '{until: $until}'
