#!/usr/bin/env bash
# list: the user's project containers (docs/spec.md «Requests»; src/agent.ts list, idleState). ContainerInfo[], one
# object per project container, optional fields left out:
#
#   {"memory": "1.4GiB / 8GiB", "project": "...", "repository": "...", "container": "fnkcsh-<user>-<project>",
#    "running": true, "state": "running", "image": "<pinned image>", "sshPort": 22,
#    "busy": false, "noWindowSince": "<ISO>", "stopsAt": "<ISO>", "notice": true, "metricsMissing": true}
#
# Only containers that pass the ownership check (find_owned: labels and name) and are named as a project container
# (isProjectContainer: not the recovery container) are listed, so other users' and spoofed containers never show.
#
# Metrics (memory and the idle fields) share one deadline, TELEMETRY_SECONDS after the inventory, so a slow daemon
# still gets its list well within the client's 30 s: what is not read by then is left out, and each running container
# whose metrics are missing for that reason (or because docker stats failed) gets "metricsMissing": true (a warning).
# memory: `docker stats` of the listed running containers, at most STATS_SECONDS of the budget; a failure only leaves
# the field out. image: the pin the container was created from (FNKC_IMAGE_DIGEST), else its Config.Image.
# sshPort: 22 for running containers, matching start and the sshd stream used by connect.
# Idle fields: only where the idle watch runs (idleMinutes > 0), from /run/fnkc-idle of each running container
# (container/idle-watch.sh), read in parallel with at most eight readers, each read at most IDLE_READ_SECONDS and never
# past the deadline. A read that fails otherwise (an old container without the file) leaves that container's idle
# fields out without the mark.
#
# The container is the user's own, so what it prints is untrusted: the idle file is read at most 4 KiB, only
# "<key>=<1 to 9 digits>" lines count, and jq writes every value. Read-only, no lock (as positron-remote).
source "$FNKC_LIB/request.sh"
source "$FNKC_LIB/docker.sh"

# Cap on what is read of /run/fnkc-idle (a few short lines when the idle watch writes it).
readonly IDLE_FILE_BYTES=4096 IDLE_READERS=8
# The shared metrics budget and the caps of its parts (seconds).
readonly TELEMETRY_SECONDS=15 STATS_SECONDS=10 IDLE_READ_SECONDS=10

# seconds_left <cap>: the seconds a metrics call may still take (at most <cap>, never past the deadline); 0 when spent.
seconds_left() {
  local now left
  now="$(date -u +%s)"
  is_uint "$now" || die "list: cannot read the clock"
  left=$((deadline - now))
  if ((left > $1)); then left="$1"; fi
  if ((left < 0)); then left=0; fi
  printf '%s\n' "$left"
}

owned="$(find_owned container "$FNKC_USER")"
projects="$(jq -c --arg prefix "$FNKC_PREFIX-$FNKC_USER-" --arg p "$LABEL_PROJECT" \
  'map(select((.Name | ltrimstr("/")) == $prefix + .Config.Labels[$p]))' <<<"$owned")"

# Names passed is_owned, so each is a valid container name. Idle files are read by the ID that was inspected and
# owner-checked, not by name, as busy.sh: a container that took the name in between is never the one exec'd (R157,
# R180). @tsv escapes tabs and line breaks, so a hostile ID stays on its line and fails the check.
rows="$(jq -r '.[] | select(.State.Running == true) | [(.Name | ltrimstr("/")), (.Id // "" | tostring)] | @tsv' \
  <<<"$projects")"
running=() running_ids=()
if [[ -n "$rows" ]]; then
  while IFS=$'\t' read -r name id; do
    is_match '[0-9a-f]{64}' "$id" 64 || die "cannot inspect containers: unexpected ID from docker"
    running+=("$name")
    running_ids+=("$id")
  done <<<"$rows"
fi

deadline="$(date -u +%s)"
is_uint "$deadline" || die "list: cannot read the clock"
deadline=$((deadline + TELEMETRY_SECONDS))

stats='' stats_missing=false
if ((${#running[@]})); then
  # Memory figures are a convenience: a busy host whose stats are slow still gets its list.
  # The deadline was just set, so only a clock jump leaves less than a second.
  secs="$(seconds_left "$STATS_SECONDS")"
  if ((secs < 1)); then secs=1; fi
  docker_capture -t "$secs" -- stats --no-stream --format $'{{.Name}}\t{{.MemUsage}}' -- "${running[@]}"
  stats="$DOCKER_OUT"
  if ((DOCKER_STATUS != 0)); then
    warn "memory use not shown: $(_docker_why)"
    stats='' stats_missing=true
  fi
fi

# Each worker reads its share of the containers and writes one JSON record per read: {name: {text}} when it
# succeeded, {name: {missing: true}} when the deadline passed before or during it, nothing on another failure.
read_idle_files() {
  local worker="$1" workers="$2" i name secs
  for ((i = worker; i < ${#running[@]}; i += workers)); do
    name="${running[i]}"
    secs="$(seconds_left "$IDLE_READ_SECONDS")"
    if ((secs == 0)); then
      jq -cn --arg n "$name" '{($n): {missing: true}}'
      continue
    fi
    docker_capture -t "$secs" -- exec -- "${running_ids[i]}" head -c "$IDLE_FILE_BYTES" -- /run/fnkc-idle
    if ((DOCKER_STATUS == 0)); then
      jq -cn --arg n "$name" --arg t "$DOCKER_OUT" '{($n): {text: $t}}'
    elif ((DOCKER_STATUS == 124)); then
      jq -cn --arg n "$name" '{($n): {missing: true}}'
    fi
  done
}

# Write worker output separately so two reads cannot interleave their JSON.
idle_file=/dev/null
if ((CFG_IDLE_MINUTES > 0 && ${#running[@]} > 0)); then
  workers="${#running[@]}"
  if ((workers > IDLE_READERS)); then workers="$IDLE_READERS"; fi
  idle_partials=() idle_pids=()
  for ((worker = 0; worker < workers; worker++)); do
    partial="$FNKC_REQ_DIR/idle-$worker"
    read_idle_files "$worker" "$workers" >"$partial" &
    idle_partials+=("$partial")
    idle_pids+=("$!")
  done
  read_error=0
  for pid in "${idle_pids[@]}"; do wait "$pid" || read_error=1; done
  ((read_error == 0)) || die "list: could not collect idle files"
  idle_file="$FNKC_REQ_DIR/idle"
  cat -- "${idle_partials[@]}" >"$idle_file"
  if [[ "$(jq -s 'any(.[] | to_entries[]; .value.missing == true)' -- "$idle_file")" == true ]]; then
    warn "idle times not shown for every project: the host did not answer within $TELEMETRY_SECONDS s"
  fi
fi

now_ms="$(date -u +%s%3N)"
is_uint "$now_ms" || die "list: cannot read the clock"

jq -c --slurpfile idle "$idle_file" --arg stats "$stats" --argjson stats_missing "$stats_missing" \
  --argjson now "$now_ms" \
  --argjson interval "${CFG_IDLE_CHECK_SECONDS:-60}" --arg lp "$LABEL_PROJECT" --arg lr "$LABEL_REPOSITORY" '
  # Milliseconds since the epoch as Date.toISOString; null outside years 1970 to 9999 (the field is left out).
  def iso($ms):
    if $ms < 0 or $ms > 253402300799999 then null
    else ($ms / 1000 | floor) as $s
      | ($s | strftime("%Y-%m-%dT%H:%M:%S")) + "." + ($ms - $s * 1000 + 1000 | tostring | .[1:]) + "Z"
    end;
  # idleState: /run/fnkc-idle as ContainerInfo fields; one check is $interval seconds.
  def idle_state($text):
    ($text | split("\n") | map(split("=") | select(length == 2 and (.[1] | test("\\A[0-9]{1,9}\\z"))))
      | map({(.[0]): (.[1] | tonumber)}) | add // {}) as $v
    | if ($v | has("no_window")) | not then {}
      else {busy: ($v.busy == 1)}
        | if $v.no_window > 0 and ($v | has("stop_in")) then
            .noWindowSince = iso($now - $v.no_window * $interval * 1000)
            # Quiet: the idle rule comes first
            | (($v.idle_limit // 0) - ($v.idle // 0)) as $idle_left
            | .stopsAt = iso($now + ([0, (if .busy then $v.stop_in else ([$v.stop_in, $idle_left] | min) end)]
                | max) * $interval * 1000)
          else . end
        | if $v.notice == 1 then .notice = true else . end
      end;
  ($stats | split("\n") | map(split("\t") | select(length >= 2 and .[0] != "" and .[1] != ""
      and (.[1] | length <= 64 and (test("[[:cntrl:]]") | not))))
    | map({(.[0]): .[1]}) | add // {}) as $memory
  | ($idle | add // {}) as $idle_by_name
  | map((.Name | ltrimstr("/")) as $n
    | (.Config.Labels // {}) as $l
    | {memory: $memory[$n], project: ($l[$lp] // ""), repository: (($l[$lr] | strings) // null),
        container: $n, running: (.State.Running == true), state: ((.State.Status | strings) // ""),
        image: (((.Config.Env // []) | map(strings | select(startswith("FNKC_IMAGE_DIGEST="))) | first
            | ltrimstr("FNKC_IMAGE_DIGEST=")) // (.Config.Image | strings) // ""),
        sshPort: (if .State.Running == true then 22 else null end)}
      + (if ($idle_by_name[$n].text | type) == "string" then idle_state($idle_by_name[$n].text) else {} end)
      + (if .State.Running == true and ($stats_missing or $idle_by_name[$n].missing == true)
          then {metricsMissing: true} else {} end)
    | with_entries(select(.value != null)))' <<<"$projects"
