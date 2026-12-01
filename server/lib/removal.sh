# shellcheck shell=bash disable=SC2034 # REMOVAL_* are read by the callers
# removal.sh: what deleting a stopped project would lose, and its fingerprint (docs/spec.md «Removal»; ported from
# positron-remote src/removal-inspection.ts and src/agent.ts inspectRemoval, projectVolumes, refuseRestored,
# trustedEnvironmentImage).
#
#   source "$FNKC_LIB/config.sh"; config_require ...   first: images.sh reads allowedImages and the staging folder
#   source "$FNKC_LIB/removal.sh"                      sources images.sh (and through it docker.sh and lock.sh)
#
#   removal_inspect <user> <project> <sizes 0|1> [<dir>]
#       the caller holds the project lock. Its temporary files go to a new folder in <dir> (a private folder the
#       caller removes, for a caller with an EXIT trap of its own); without <dir>, to a temporary folder that an EXIT
#       trap removes. Sets REMOVAL_JSON (the RemovalCheck of src/protocol.ts, fingerprint
#       included; volume sizes only with <sizes> 1), REMOVAL_CONTAINER_ID and REMOVAL_NETWORK_ID (the inspected IDs
#       of the owned container and network, or empty). Returns 0; any refusal ends the process (see below).
#   removal_delete              the caller still holds the lock of the inspection: delete what REMOVAL_JSON lists,
#                               without force (container and network by their inspected IDs, volumes by name); sets
#                               REMOVAL_REMOVED. A docker failure logs what was deleted before it and refuses.
#   removal_trusted_image   print the newest environment image ID this host trusts (imageOnHost ready), or nothing
#   removal_parse           stdin: the helper's output; stdout: {sizes, git?, content?} (parseRemovalOutput)
#   removal_outside <project>   stdin: docker diff; stdout: outsideProject's sorted JSON array
#
# Refusals (a running project, a recovery container, a restored-archive volume, an object under one of the project's
# names that is not the user's, no project at all, volumes that cannot be read): through `fail` when the caller is
# a gateway request (request.sh), else die; either way the process ends.
#
# The fingerprint is the sha256 of one canonical document (jq -S -c): the RemovalCheck without sizes and holds (volume
# names only), plus the volumes' content hash from REMOVAL_SCRIPT, the hash of the container's writable layer and the
# container's image ID. remove recomputes it under the same lock and refuses on any difference, so nothing is deleted
# that the user did not see. To the client it is an opaque 64-hex string, as before.
#
# Volumes are found by name (`docker volume ls -q`, the names names.sh computes) and each must be the project's by
# labels too (is_owned): a volume under a project's name without them is refused, as R10's ensure_volumes does. A
# volume with the fnkcsh.restore label is refused before any helper mounts it.

[[ -n "${FNKC_REMOVAL_LOADED:-}" ]] && return 0
FNKC_REMOVAL_LOADED=1

# shellcheck source=server/lib/images.sh
source "$FNKC_LIB/images.sh"

# The project folder in the container (layout.ts CONTAINER_HOME).
readonly REMOVAL_HOME=/home/analyst
# The helper's read of all volumes (REMOVAL_READ_MS) and each leaf of the writable layer (writableContent).
readonly REMOVAL_READ_SECONDS=600
# READ_HELPER (agent.ts): the container's analyst, few processes.
readonly -a REMOVAL_READ_HELPER=(--user 1000:1000 --pids-limit 64)

REMOVAL_JSON='' REMOVAL_CONTAINER_ID='' REMOVAL_NETWORK_ID='' REMOVAL_DIR=''
REMOVAL_REMOVED=()

# REMOVAL_SCRIPT: positron-remote's script, unchanged (src/removal-inspection.ts @ 9ff6fca, the template literal with
# its escapes resolved). It reads the volumes mounted read-only (the project volume at /work, the others at
# /v/<name>); git runs without the user's configuration, hooks or fsmonitor and never writes. Markers start with
# @@fnkc: so that no file name can look like one.
IFS= read -r -d '' REMOVAL_SCRIPT <<'FNKC_REMOVAL_SCRIPT' || true

set -euo pipefail
# Include every byte and metadata of all durable volumes, including Git refs, ignored files and symlinks.
# Fixed tar timestamps avoid changes caused only by reading; ownership/mode/path/content remain significant.
paths=()
[ ! -d /work ] || paths+=(/work)
[ ! -d /v ] || paths+=(/v)
echo @@fnkc:content
if [ "${#paths[@]}" -gt 0 ]; then
  tar --sort=name --mtime=@0 --format=gnu -cf - "${paths[@]}" | sha256sum
else printf '' | sha256sum; fi
if [ "$SIZES" = 1 ]; then echo @@fnkc:sizes; du -sk /work /v/* 2>/dev/null || true; fi
cd /work 2>/dev/null || exit 0
if [ ! -d .git ]; then echo @@fnkc:nogit; ls -Ap; exit 0; fi
# Not `if ( ... )`: bash ignores set -e inside a tested subshell, so a failed rev-list would pass unnoticed.
set +e
( set -e
  export GIT_OPTIONAL_LOCKS=0 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 HOME=/tmp
  g() { git -c core.fsmonitor=false -c core.untrackedCache=false -c core.hooksPath=/dev/null -c safe.directory='*' "$@"; }
  echo @@fnkc:branch; g symbolic-ref -q --short HEAD || true
  # Gitea is origin (the clone in fnkc-projects.sh): a commit on another remote is not on Gitea. Local tags count as
  # local work: a commit reachable only from a tag is lost with the volume.
  echo @@fnkc:remotes; g for-each-ref --count=1 --format=x refs/remotes/origin
  echo @@fnkc:unpushed; g rev-list --count HEAD --branches --tags --not --remotes=origin
  g log --format='%h %s' --max-count=50 HEAD --branches --tags --not --remotes=origin
  # Tags whose commit is on Gitea: Delete removes them too, but they are only named (a tag that was never pushed
  # cannot be told apart offline). A tag on an unpushed commit is in the list above.
  g rev-list HEAD --branches --tags --not --remotes=origin > /tmp/git.unpushed
  echo @@fnkc:tags
  g for-each-ref --format='%(if)%(*objectname)%(then)%(*objectname)%(else)%(objectname)%(end) %(refname:strip=2)' refs/tags |
    awk 'FILENAME != "-" { u[$1]; next } !($1 in u) { print $2 }' /tmp/git.unpushed -
  echo @@fnkc:stash; g stash list --format='%gd: %s'
  echo @@fnkc:status; g status --porcelain=v1 --ignored=matching --untracked-files=normal
) > /tmp/git.out 2> /tmp/git.err
rc=$?; set -e
if [ "$rc" = 0 ]; then cat /tmp/git.out; else echo @@fnkc:error; tail -n 3 /tmp/git.err; echo @@fnkc:top; ls -Ap; fi
FNKC_REMOVAL_SCRIPT
readonly REMOVAL_SCRIPT

# parseRemovalOutput (removal-inspection.ts) on the raw helper output. Sections start at a line "@@fnkc:<word>" (a
# repeated marker starts its section again); empty lines are dropped. content: the 64 hex digits on the line after the
# first "@@fnkc:content" (the source's multiline regex). REGENERABLE and AUXILIARY are the source's patterns.
# shellcheck disable=SC2016 # a jq program, not shell
readonly REMOVAL_PARSE_JQ='
  def regenerable: test("\\A(renv/(library|staging|sandbox|python)/|renv/\\.fnkc-(restored|environment\\.lock)|\\.Rproj\\.user/|\\.quarto/)\\z");
  def auxiliary: test("(\\A|/)((\\.vscode|\\.positron|\\.idea|\\.ipynb_checkpoints|__pycache__)(/|\\z)|(\\.DS_Store|\\._[^/]*|Thumbs\\.db|desktop\\.ini|\\.Rhistory|\\.Rapp\\.history|[^/]*\\.code-workspace)/?\\z)");
  def trimmed: sub("\\A\\s+"; "") | sub("\\s+\\z"; "");
  split("\n") as $lines
  | (reduce $lines[] as $l ({cur: null, s: {}};
      if ($l | test("\\A@@fnkc:[A-Za-z0-9_]+\\z")) then ($l | ltrimstr("@@fnkc:")) as $k | .cur = $k | .s[$k] = []
      elif $l != "" and .cur != null then .s[.cur] += [$l]
      else . end) | .s) as $s
  | (reduce ($s.sizes // [])[] as $l ({};
      ($l | capture("\\A(?<n>[0-9]+)\\s+(?<p>.+)\\z")) as $m | if $m then .[$m.p] = ($m.n | tonumber) else . end)) as $sizes
  | (first(range(0; ($lines | length) - 1) as $i
      | select($lines[$i] == "@@fnkc:content")
      | $lines[$i + 1] | select(test("\\A[0-9a-f]{64}(\\s|\\z)")) | .[0:64]) // null) as $content
  | {unpushedCount: 0, unpushed: [], stashes: [], changed: [], untracked: [], ignored: [], regenerable: [],
     auxiliary: []} as $empty
  | (if $s | has("nogit") then $empty + {missing: true, topLevel: $s.nogit}
     elif $s | has("error") then
       $empty + {error: (($s.error | join(" ") | trimmed) | if . == "" then "git failed" else . end),
         topLevel: ($s.top // [])}
     elif ($s | has("status") | not) then null
     elif (($s.unpushed // [])[0] // "" | test("\\A[0-9]+\\z") | not) then
       $empty + {error: "could not verify that Gitea has all local commits", topLevel: []}
     else
       reduce $s.status[] as $l ($empty
         + (if ($s.branch // [])[0] then {branch: $s.branch[0]} else {} end)
         + {noRemoteRefs: (($s.remotes // []) | length == 0), unpushedCount: ($s.unpushed[0] | tonumber),
            unpushed: $s.unpushed[1:], stashes: ($s.stash // []), tags: ($s.tags // [])};
         ($l[0:2]) as $code | ($l[3:]) as $path
         | if ($code == "??" or $code == "!!") and ($path | auxiliary) then .auxiliary += [$path]
           elif $code == "??" then .untracked += [$path]
           elif $code == "!!" then (if $path | regenerable then .regenerable += [$path] else .ignored += [$path] end)
           else .changed += [{code: $code, path: $path}] end)
     end) as $git
  | {sizes: $sizes} + (if $git then {git: $git} else {} end) + (if $content then {content: $content} else {} end)'

# outsideProject (removal-inspection.ts): GENERATED_HOME_ENTRIES and INIT_LOCK are the source's.
# shellcheck disable=SC2016 # a jq program, not shell
readonly REMOVAL_OUTSIDE_JQ='
  [".positron-server/", ".fnkc-library/", ".ssh/authorized_keys", ".cache/", ".local/share/jupyter/runtime/",
   ".ipython/profile_default/", ".bash_history", ".python_history", ".Rhistory", ".lesshst", ".wget-hsts",
   ".viminfo", ".sudo_as_admin_successful", "snowflake.log"] as $gen
  | def generated: . as $p | test("\\A\\.fnkc-init-[A-Za-z0-9_.-]+\\.lock\\z")
      or any($gen[]; . as $g | if endswith("/") then $p == .[:-1] or ($p | startswith($g)) else $p == . end);
    def holds_generated: . as $p | any($gen[]; startswith($p + "/"));
  ($home + "/") as $h
  | reduce (split("\n")[] | sub("\\A\\s+"; "") | sub("\\s+\\z"; "")
      | capture("\\A(?<k>[AC]) (?<p>.+)\\z") // empty | select(.p | startswith($h))) as $m ({};
      ($m.p | ltrimstr($h) | sub("/+\\z"; "")) as $path
      | ($path | split("/")) as $parts
      | if $parts[0] == "" or $parts[0] == $project or ($path | generated) or ($path | holds_generated) then .
        elif ($parts | length) > 1 then .[$parts[0]] = true
        elif $m.k == "A" and (has($parts[0]) | not) then .[$parts[0]] = false
        else . end)
  | to_entries | map(if .value then .key + "/" else .key end) | sort'

# _removal_refuse <message>: the request's error reply, or die outside a request.
_removal_refuse() {
  if declare -F fail >/dev/null; then fail "$1"; fi
  die "$1"
}

# _removal_docker <what> -- <args...>: docker_capture, refusing with "<what>: <docker's error>" on a failure.
_removal_docker() {
  local what="$1" why
  shift
  docker_capture "$@"
  ((DOCKER_STATUS != 0)) || return 0
  why="$DOCKER_ERR"
  why="${why#"${why%%[![:space:]]*}"}"
  why="${why%"${why##*[![:space:]]}"}"
  ((DOCKER_STATUS != 124)) || why='operation timed out'
  _removal_refuse "$what: ${why:-exit code $DOCKER_STATUS}"
}

# _removal_object <kind> <user> <project> <name>: print the inspect array of the user's project object, nothing if
# there is none; refuse a restored archive and anything else under the name.
_removal_object() {
  local kind="$1" user="$2" project="$3" name="$4" json
  json="$(docker_inspect "$kind" "$name")"
  [[ -n "$json" ]] || return 0
  if [[ "$kind" == volume ]] && jq -e --arg r "$LABEL_RESTORE" '.[0].Labels // {} | has($r)' <<<"$json" >/dev/null; then
    _removal_refuse "refusing volume $name: it holds a restored archive (label $LABEL_RESTORE), not the project's own data; ask an administrator to inspect and remove it (docs/operations.md, restore)"
  fi
  is_owned "$kind" "$user" "$project" "$json" || _removal_refuse "refusing $kind not owned by this user/project: $name"
  printf '%s\n' "$json"
}

# _removal_volumes <user> <project>: [{name, holds}] of the project's volumes, sorted by name (projectVolumes).
_removal_volumes() {
  local user="$1" project="$2" base v holds found='[]'
  local -a all=()
  base="$(project_container "$user" "$project")"
  _removal_docker 'cannot list volumes' -- volume ls -q
  [[ -z "$DOCKER_OUT" ]] || mapfile -t all <<<"$DOCKER_OUT"
  for v in "${all[@]}"; do
    is_project_object_name volume "$user" "$project" "$v" || continue
    _removal_object volume "$user" "$project" "$v" >/dev/null
    case "$v" in
      "$base-project") holds="the project folder ~/$project: the git checkout, data and results" ;;
      "$base-data") holds="Positron's settings, state and history for this project" ;;
      "$base-library") holds="the project's R packages (renv cache)" ;;
      *) holds='Positron extensions in the container' ;;
    esac
    found="$(jq -c --arg n "$v" --arg h "$holds" '. + [{name: $n, holds: $h}]' <<<"$found")"
  done
  # A volume that vanished between the listing and the inspect is simply not there: docker_inspect printed nothing.
  jq -c 'unique_by(.name)' <<<"$found"
}

removal_trusted_image() {
  local imgs allowed pins pin out rc
  local -a list=()
  imgs="$(_images_all)"
  allowed="$(_images_allowed_json)"
  # Newest first; equal times keep Docker's order (the source's stable sort).
  pins="$(jq -r --argjson allowed "$allowed" "$IMAGES_PINS_JQ"'
    [.[] | objects | {c: (.Created // "" | strings), p: pins($allowed)} | select(.p | length > 0)]
    | reverse | sort_by(.c) | reverse | .[].p[]' <<<"$imgs")"
  [[ -z "$pins" ]] || mapfile -t list <<<"$pins"
  for pin in "${list[@]}"; do
    # imageOnHost(...).catch(() => undefined): a pin that cannot be checked is skipped. In a plain subshell with
    # errexit on inside: as an `||` or `if` condition, errexit would be off in there.
    set +e
    out="$(
      set -e
      image_on_host "$pin" >/dev/null
      printf '%s %s' "$IMAGE_STATE" "$IMAGE_ID"
    )"
    rc=$?
    set -e
    if ((rc == 0)) && [[ "$out" =~ ^ready\ (sha256:[0-9a-f]{64})$ ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
      return 0
    fi
  done
}

removal_parse() {
  jq -Rsc "$REMOVAL_PARSE_JQ"
}

removal_outside() {
  jq -Rsc --arg home "$REMOVAL_HOME" --arg project "${1-}" "$REMOVAL_OUTSIDE_JQ"
}

# _removal_writable <container id> <dir>: writableContent. Prints the root hash; leaves docker diff in <dir>/diff.
# The leaves are the changed paths with no changed path below them (docker diff lists changed ancestors too), so a
# changed /usr does not copy every installed R package; each is copied out as a tar stream and hashed.
_removal_writable() {
  local id="$1" dir="$2" path digest rc sum
  local -a leaves=()
  _removal_docker "cannot read the container's changes" -- diff -- "$id"
  printf '%s\n' "$DOCKER_OUT" >"$dir/diff"
  # Sorted by path components, a path's descendants follow it directly ("a", "a/b", "a-c"), so a leaf is a path the
  # next one does not continue.
  jq -Rsr 'split("\n") | map(select(test("\\A[AC] /")) | .[2:])
    | map({p: ., k: split("/")}) | sort_by(.k) | . as $a
    | range(0; length) as $i | select($i + 1 == ($a | length) or ($a[$i + 1].p | startswith($a[$i].p + "/") | not))
    | $a[$i].p' <"$dir/diff" >"$dir/leaf-paths"
  mapfile -t leaves <"$dir/leaf-paths"
  : >"$dir/leaves"
  for path in "${leaves[@]}"; do
    [[ "$path" == /* ]] && ((${#path} <= 4096)) || _removal_refuse "unexpected path in docker diff"
    printf '0' >"$dir/cp.status"
    # The tar stream goes straight into sha256sum (binary, possibly large); docker's status is kept in a file.
    digest="$({ timeout -k 5 -- "$REMOVAL_READ_SECONDS" docker cp -- "$id:$path" - 2>"$dir/cp.err" ||
      printf '%s' "$?" >"$dir/cp.status"; } | sha256sum)"
    rc="$(<"$dir/cp.status")"
    if [[ "$rc" != 0 ]]; then
      [[ "$rc" != 124 && "$rc" != 137 ]] || _removal_refuse "cannot read the container's changes: operation timed out"
      _removal_refuse "cannot read the container's changes: $(tail -n 1 -- "$dir/cp.err")"
    fi
    digest="${digest%% *}"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || die "cannot hash the container's changes"
    jq -cn --arg p "$path" --arg d "$digest" '[$p, $d]' >>"$dir/leaves"
  done
  sum="$(jq -Rn --slurpfile leaves "$dir/leaves" \
    '{entries: ([inputs] | map(select(. != "")) | sort), leaves: $leaves}' <"$dir/diff" | jq -cS . | sha256sum)"
  printf '%s\n' "${sum%% *}"
}

# _removal_cleanup: the EXIT trap of a process that ran removal_inspect (a refusal ends it early).
_removal_cleanup() {
  [[ -z "$REMOVAL_DIR" ]] || rm -rf -- "$REMOVAL_DIR"
}

removal_inspect() {
  local user="${1-}" project="${2-}" sizes="${3-}" parent="${4-}" name net container='' volumes image='' dir
  local content root='' network='' fingerprint v pvol recovery
  local -a mounts=()
  check_user "$user"
  check_project "$project"
  [[ "$sizes" == 0 || "$sizes" == 1 ]] || die "removal_inspect: sizes must be 0 or 1"
  REMOVAL_JSON='' REMOVAL_CONTAINER_ID='' REMOVAL_NETWORK_ID=''
  name="$(project_container "$user" "$project")"
  net="$(project_network "$user" "$project")"
  pvol="$(project_volume "$user" "$project" project)"

  container="$(_removal_object container "$user" "$project" "$name")"
  if [[ -n "$container" ]]; then
    [[ "$(jq -r '.[0].State.Running == true' <<<"$container")" != true ]] ||
      _removal_refuse "$project is running: stop it first"
    REMOVAL_CONTAINER_ID="$(jq -r '.[0].Id // "" | strings' <<<"$container")"
    image="$(jq -r '.[0].Image // "" | strings' <<<"$container")"
    [[ "$REMOVAL_CONTAINER_ID" =~ ^[0-9a-f]{64}$ && "$image" =~ ^sha256:[0-9a-f]{64}$ ]] ||
      die "cannot inspect container: unexpected output from docker"
  fi
  # The legacy "<container>-previous" is not looked for: clean start (docs/spec.md «Lifecycle», R12).
  # Assigned first: a refusal inside "$(...)" in a [[ ]] test would not stop this process.
  v="$(recovery_container "$user" "$project")"
  recovery="$(_removal_object container "$user" "$project" "$v")"
  [[ -z "$recovery" ]] ||
    _removal_refuse "a recovery container $v exists; reopen the project to recover it before removal"

  volumes="$(_removal_volumes "$user" "$project")"
  network="$(_removal_object network "$user" "$project" "$net")"
  if [[ -n "$network" ]]; then
    REMOVAL_NETWORK_ID="$(jq -r '.[0].Id // "" | strings' <<<"$network")"
    [[ "$REMOVAL_NETWORK_ID" =~ ^[0-9a-f]{64}$ ]] || die "cannot inspect network: unexpected output from docker"
    network="$net"
  fi
  [[ -n "$container" || "$volumes" != '[]' ]] || _removal_refuse "there is no project $project on this host"

  [[ -n "$image" ]] || image="$(removal_trusted_image)"
  if [[ -n "$parent" ]]; then
    [[ -d "$parent" ]] || die "removal_inspect: no folder $parent"
    dir="$(mktemp -d -- "$parent/removal.XXXXXX")"
  else
    REMOVAL_DIR="$(mktemp -d)"
    dir="$REMOVAL_DIR"
    trap _removal_cleanup EXIT
  fi
  if [[ -n "$image" ]]; then
    while IFS= read -r v; do
      if [[ "$v" == "$pvol" ]]; then mounts+=(-v "$v:/work:ro"); else mounts+=(-v "$v:/v/$v:ro"); fi
    done < <(jq -r '.[].name' <<<"$volumes")
    # git's output stays in /tmp: a small tmpfs, counted in the helper's memory limit.
    run_helper -o "$dir/out" -e "$dir/err" read "$user" "$project" "$REMOVAL_READ_SECONDS" 0 -- \
      "${REMOVAL_READ_HELPER[@]}" --memory 512m --tmpfs /tmp:rw,nosuid,nodev,size=64m,mode=1777 \
      -e "SIZES=$sizes" "${mounts[@]}" --entrypoint bash -- "$image" -c "$REMOVAL_SCRIPT"
    if ((HELPER_STATUS == 124)); then
      _removal_refuse "could not read the project's volumes: operation timed out"
    elif ((HELPER_STATUS != 0)); then
      _removal_refuse "could not read the project's volumes: $(tail -n 1 -- "$dir/err")"
    fi
  else
    : >"$dir/out"
  fi
  removal_parse <"$dir/out" >"$dir/parsed"
  content="$(jq -r '.content // ""' <"$dir/parsed")"
  [[ "$volumes" == '[]' || -n "$content" ]] ||
    _removal_refuse 'cannot fingerprint all project volumes; deletion is unavailable'
  if [[ -n "$container" ]]; then
    root="$(_removal_writable "$REMOVAL_CONTAINER_ID" "$dir")"
    removal_outside "$project" <"$dir/diff" >"$dir/outside"
  else
    printf '[]\n' >"$dir/outside"
  fi
  printf '%s\n' "$volumes" >"$dir/volumes"
  # Large values (the git lists) come from files, never from the command line.
  jq -c --arg project "$project" --arg container "${container:+$name}" --arg network "$network" --arg pvol "$pvol" \
    --argjson sizes "$sizes" --arg content "$content" --arg root "$root" --arg id "$image" \
    --slurpfile volumes "$dir/volumes" --slurpfile outside "$dir/outside" '
    .sizes as $z | $volumes[0] as $volumes
    | (if .git == null and any($volumes[]; .name == $pvol) then
        {error: "there is no environment image on this host to read the checkout with", unpushedCount: 0,
         unpushed: [], stashes: [], changed: [], untracked: [], ignored: [], regenerable: [], auxiliary: [],
         topLevel: []}
       else .git end) as $git
    | {project: $project}
      + (if $container != "" then {container: $container} else {} end)
      + {volumes: [$volumes[] | (if .name == $pvol then "/work" else "/v/" + .name end) as $k
          | {name, holds} + (if $sizes == 1 and ($z[$k] | type) == "number" then {kib: $z[$k]} else {} end)]}
      + (if $network != "" then {network: $network} else {} end)
      + (if $git != null then {git: $git} else {} end)
      + {outside: $outside[0]}
    | {check: ., doc: (. + {volumes: [.volumes[].name]}
        + (if $content != "" then {content: $content} else {} end)
        + (if $root != "" then {root: $root} else {} end)
        + (if $container != "" then {id: $id} else {} end))}' <"$dir/parsed" >"$dir/check"
  fingerprint="$(jq -cS '.doc' <"$dir/check" | sha256sum)"
  fingerprint="${fingerprint%% *}"
  [[ "$fingerprint" =~ ^[0-9a-f]{64}$ ]] || die "cannot compute the fingerprint"
  REMOVAL_JSON="$(jq -c --arg f "$fingerprint" '.check + {fingerprint: $f}' <"$dir/check")"
}

# _removal_delete_one <name in the result> -- <docker args...>: one deletion.
_removal_delete_one() {
  local shown="$1" why project
  shift 2
  docker_capture -- "$@"
  if ((DOCKER_STATUS == 0)); then
    REMOVAL_REMOVED+=("$shown")
    return 0
  fi
  why="${DOCKER_ERR%"${DOCKER_ERR##*[![:space:]]}"}"
  ((DOCKER_STATUS != 124)) || why='operation timed out'
  project="$(jq -r '.project' <<<"$REMOVAL_JSON")"
  log warning "Deleting $project stopped at $shown; deleted before: ${REMOVAL_REMOVED[*]:-nothing}"
  _removal_refuse "cannot delete $shown: ${why:-exit code $DOCKER_STATUS}"
}

removal_delete() {
  local container network names v
  local -a volumes=()
  [[ -n "$REMOVAL_JSON" ]] || die "removal_delete: nothing inspected"
  REMOVAL_REMOVED=()
  container="$(jq -r '.container // ""' <<<"$REMOVAL_JSON")"
  [[ -z "$container" ]] || _removal_delete_one "$container" -- rm -- "$REMOVAL_CONTAINER_ID"
  names="$(jq -r '.volumes[].name' <<<"$REMOVAL_JSON")"
  [[ -z "$names" ]] || mapfile -t volumes <<<"$names"
  for v in "${volumes[@]}"; do
    _removal_delete_one "$v" -- volume rm -- "$v"
  done
  network="$(jq -r '.network // ""' <<<"$REMOVAL_JSON")"
  [[ -z "$network" ]] || _removal_delete_one "$network" -- network rm -- "$REMOVAL_NETWORK_ID"
}
