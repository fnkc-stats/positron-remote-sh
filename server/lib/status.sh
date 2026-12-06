# shellcheck shell=bash
# status.sh: what `admin status` and `admin projects <user>` show, and what `admin remove-user` lists after revoking
# (docs/spec.md «Admin commands»; ported from positron-remote src/admin-status.ts).
#
#   source "$FNKC_LIB/users.sh"; users_setup ...      first (the account, the settings)
#   source "$FNKC_LIB/status.sh"
#
#   status_read <dir> <sizes 0|1> [brief]   the status document (JSON, below) from Docker, authorized_keys and the
#                                         installed releases; <dir> is a private folder of the caller. brief: only
#                                         the projects (no host figures, memory use, images or releases)
#   status_release                        the installed releases under /opt/fnkc-ctl-sh (JSON "release" below)
#   status_text [user]                    the document on stdin as text for the terminal (projects of [user] only)
#
# The document: {host: {cpus, memory, reserved, reserveMemory, maxProjectsPerUser, maxMemoryPerUser, running},
# users: [...], projects: [{user, project, state, running, lastStart?, memory?, memoryLimit?, image?, positron?,
# volumes: [{name, size?}], stale?, removedUser}], release: {active?, previous?, pendingSwitch?, problems: [...]},
# restoreVolumes: [{name, source?, created?, size?}]}; sizes (bytes) only with <sizes> 1.
#
# Every user's projects are listed, also those of users removed since (removedUser: no key line any more): a project
# is a managed container named and labelled as one (isProjectContainer: not a recovery container), or a volume under
# one of its names. Restore staging volumes (named fnkcsh.restore.<name> or labelled fnkcsh.restore) are listed apart,
# never as a project's. Read-only and lock-free, as positron-remote. Docker failures die, except `docker stats`
# (memory use is a convenience: a warning). Docker's strings are shown with control characters as "?".

[[ -n "${FNKC_STATUS_LOADED:-}" ]] && return 0
FNKC_STATUS_LOADED=1

# shellcheck source=server/lib/docker.sh
source "${FNKC_LIB:?FNKC_LIB is not set}/docker.sh"

# Where server/install.sh installs (FNKC_INSTALL_TEST_ROOT: tests only, as in install.sh).
STATUS_PREFIX="${FNKC_INSTALL_TEST_ROOT:-}/opt/fnkc-ctl-sh"
# The image label with the Positron version (written by positron-remote's env/Dockerfile).
readonly STATUS_POSITRON_LABEL=positron.version

# _status_inspect <container|volume> <ids...>: inspect array of the objects, those gone since the listing skipped.
_status_inspect() {
  local kind="$1" i
  shift
  for i in "$@"; do
    is_match '[A-Za-z0-9][A-Za-z0-9_.-]*' "$i" 255 || die "docker: unexpected $kind id in listing"
  done
  if (($# == 0)); then
    printf '[]\n'
    return 0
  fi
  docker_capture -- "$kind" inspect -- "$@"
  if ((DOCKER_STATUS != 0)) && ! _docker_only_missing; then die "cannot inspect ${kind}s: $(_docker_why)"; fi
  jq -ce 'if type == "array" then . else error("not an array") end' <<<"${DOCKER_OUT:-[]}" 2>/dev/null ||
    die "cannot inspect ${kind}s: unexpected output from docker"
}

status_read() {
  local dir="${1-}" sizes="${2-0}" brief="${3-}" out info users
  local -a ids=() running=() images=()
  [[ -d "$dir" ]] || die "status_read: no folder $dir"
  # Every container: the reserved memory counts all running ones, as admission does (capacity.sh).
  out="$(docker_ok -- ps -aq --no-trunc)"
  [[ -z "$out" ]] || mapfile -t ids <<<"$out"
  _status_inspect container "${ids[@]}" >"$dir/containers.json"
  ids=()
  out="$(docker_ok -- volume ls -q)"
  [[ -z "$out" ]] || mapfile -t ids <<<"$out"
  _status_inspect volume "${ids[@]}" >"$dir/volumes.json"
  users="$(users_list)"
  printf '[]\n' >"$dir/images.json"
  printf 'null\n' >"$dir/df.json"
  printf '{}\n' >"$dir/release.json"
  : >"$dir/stats.txt"
  info='0 0'
  if [[ -z "$brief" ]]; then
    info="$(docker_ok -- info --format '{{.NCPU}} {{.MemTotal}}')"
    is_match '[0-9]{1,6} [0-9]{1,20}' "$info" 32 || die "docker info: unexpected output"
    out="$(jq -r --arg m "$LABEL_MANAGED" '.[] | select((.Config.Labels // {})[$m] == "1")
      | .Image | strings | select(test("\\Asha256:[0-9a-f]{64}\\z"))' "$dir/containers.json" | LC_ALL=C sort -u)"
    [[ -z "$out" ]] || mapfile -t images <<<"$out"
    if ((${#images[@]})); then
      docker_capture -- image inspect -- "${images[@]}"
      if ((DOCKER_STATUS != 0)) && ! _docker_only_missing; then die "cannot inspect images: $(_docker_why)"; fi
      jq -ce 'if type == "array" then . else error("not an array") end' <<<"${DOCKER_OUT:-[]}" >"$dir/images.json" \
        2>/dev/null || die "cannot inspect images: unexpected output from docker"
    fi
    out="$(jq -r --arg m "$LABEL_MANAGED" '.[] | select(.State.Running == true and (.Config.Labels // {})[$m] == "1")
      | .Name | strings | ltrimstr("/") | select(test("\\A[A-Za-z0-9][A-Za-z0-9_.-]{0,254}\\z"))' "$dir/containers.json")"
    [[ -z "$out" ]] || mapfile -t running <<<"$out"
    if ((${#running[@]})); then
      docker_capture -t 30 -- stats --no-stream --format $'{{.Name}}\t{{.MemUsage}}' -- "${running[@]}"
      if ((DOCKER_STATUS == 0)); then printf '%s\n' "$DOCKER_OUT" >"$dir/stats.txt"; else
        printf '%s: warning: memory use not shown: %s\n' "$FNKC_LOG_TAG" "$(_docker_why)" >&2
      fi
    fi
    if [[ "$sizes" == 1 ]]; then
      # Slow on a full disk (positron-remote: 10 minutes).
      out="$(docker_ok -t 600 -- system df -v --format '{{json .Volumes}}')"
      jq -ce 'if type == "array" or . == null then . else error("not an array") end' <<<"${out:-null}" \
        >"$dir/df.json" 2>/dev/null || die "docker system df: unexpected output"
    fi
    status_release >"$dir/release.json"
  fi
  jq -n --slurpfile c "$dir/containers.json" --slurpfile v "$dir/volumes.json" --slurpfile i "$dir/images.json" \
    --slurpfile df "$dir/df.json" --slurpfile rel "$dir/release.json" --rawfile stats "$dir/stats.txt" \
    --arg users "$users" --arg info "$info" --arg brief "$brief" --arg m "$LABEL_MANAGED" --arg u "$LABEL_USER" \
    --arg p "$LABEL_PROJECT" --arg r "$LABEL_RESTORE" --arg pos "$STATUS_POSITRON_LABEL" --arg ure "$FNKC_USER_RE" \
    --arg pre "$FNKC_PROJECT_RE" --arg reserve "${CFG_RESERVE_MEMORY-}" --arg maxmem "${CFG_MAX_MEMORY_PER_USER-}" \
    --arg maxp "${CFG_MAX_PROJECTS_PER_USER:-0}" "$_STATUS_JQ"
}

# shellcheck disable=SC2016 # a jq program, not shell
readonly _STATUS_JQ='
  def clean: if type == "string" then gsub("[[:cntrl:]]"; "?") else . end;
  def is($re): type == "string" and test("\\A(" + $re + ")\\z");
  # Docker prints sizes as 1.2GB, 120kB, 0B or N/A (binary units, as positron-remote reads them)
  def bytes: [capture("\\A(?<n>[0-9]{1,15}(\\.[0-9]{1,6})?)(?<u>[kKmMgGtT]?)B\\z")
    | (.n | tonumber) * {"": 1, k: 1024, m: 1048576, g: 1073741824, t: 1099511627776}[.u | ascii_downcase]
    | floor] | first;
  ($users | split("\n") | map(select(is($ure)))) as $known
  | ($info | split(" ") | map(tonumber)) as [$cpus, $hostmem]
  | ($c[0] | map(objects)) as $all
  | ($all | map(select(.State.Running == true))) as $running
  | ($i[0] | map({key: (.Id | strings), value: ((.Config.Labels // {})[$pos] | strings | clean)}) | from_entries)
    as $positron
  | ($stats | split("\n") | map(split("\t") | select(length >= 2 and .[0] != "" and (.[1] | length <= 64)))
    | map({key: .[0], value: (.[1] | clean)}) | from_entries) as $memory
  | ($df[0] // [] | map(objects | {key: (.Name | strings), value: (.Size | strings | bytes)}) | from_entries) as $size
  | def sized: if $size[.name] != null then .size = $size[.name] else . end;
  # Project containers: managed, user and project labels valid, named fnkcsh-<user>-<project>, not restored
  [$all[] | (.Config.Labels // {}) as $l
    | select($l[$m] == "1" and ($l[$u] | is($ure)) and ($l[$p] | is($pre)) and ($l | has($r) | not)
      and (.Name | strings | ltrimstr("/")) == "fnkcsh-\($l[$u])-\($l[$p])")
    | ((.State.StartedAt | strings | select(startswith("0001-") | not)) // null) as $start
    | {user: $l[$u], project: $l[$p], state: ((.State.Status | strings | clean) // "unknown"),
       running: (.State.Running == true), lastStart: ($start | clean),
       memory: $memory[.Name | ltrimstr("/")],
       memoryLimit: ((.HostConfig.Memory | numbers | select(. > 0)) // null),
       image: ((((.Config.Env // []) | map(strings | select(startswith("FNKC_IMAGE_DIGEST="))) | first
         | ltrimstr("FNKC_IMAGE_DIGEST=")) // (.Config.Image | strings) // null) | clean),
       positron: ($positron[.Image | strings] // null)}] as $containers
  # Stale predecessors (renamed by a replacement that could not remove them): fnkcsh.stale.<user>.<project>
  | [$all[] | (.Config.Labels // {}) as $l
    | select($l[$m] == "1" and ($l[$u] | is($ure)) and ($l[$p] | is($pre)) and ($l | has($r) | not)
      and (.Name | strings | ltrimstr("/")) == "fnkcsh.stale.\($l[$u]).\($l[$p])")
    | {user: $l[$u], project: $l[$p], stale: (.Name | ltrimstr("/"))}] as $stales
  | ($v[0] | map(objects | select(.Name | is("[A-Za-z0-9][A-Za-z0-9_.-]{0,254}")))) as $vols
  | ($vols | map(select(((.Labels // {}) | has($r)) or (.Name | startswith("fnkcsh.restore."))))) as $restore
  # The owner of a volume by its name: the user is the part up to the first "-" (no "-" in user names)
  | [$vols[] | select(((.Labels // {}) | has($r) | not) and (.Name | startswith("fnkcsh.restore.") | not))
    | .Name as $n
    | ([$n | capture("\\Afnkcsh-ext-(?<user>" + $ure + ")-(?<project>.+)-(x64|arm64)-[0-9a-f]{12}\\z")]
       + [$n | capture("\\Afnkcsh-(?<user>" + $ure + ")-(?<project>.+)-(project|data|library)\\z")]
      | map(select(.project | is($pre))) | first) as $o
    | select($o != null) | {user: $o.user, project: $o.project, name: $n}] as $owned
  | ([$containers[] | {user, project}] + [$owned[] | {user, project}]
      + [$stales[] | {user, project}] | unique_by([.user, .project])) as $keys
  | {host: {cpus: $cpus, memory: $hostmem,
      reserved: ($running | map((.HostConfig.Memory | numbers | select(. > 0)) // $hostmem) | add // 0),
      reserveMemory: $reserve, maxProjectsPerUser: ($maxp | tonumber), maxMemoryPerUser: $maxmem,
      running: ($containers | map(select(.running)) | length)},
    users: ($known | unique),
    projects: [$keys[] | . as $k
      | (($containers | map(select(.user == $k.user and .project == $k.project)) | first)
          // {user: $k.user, project: $k.project, state: "no container", running: false})
      + {stale: ($stales | map(select(.user == $k.user and .project == $k.project) | .stale) | first),
         volumes: ($owned | map(select(.user == $k.user and .project == $k.project) | {name} | sized)
          | sort_by(.name)),
         removedUser: (($known | index($k.user)) == null)}
      | with_entries(select(.value != null))],
    restoreVolumes: ($restore | map({name: .Name, source: (((.Labels // {})[$r] | strings | clean) // null),
        created: ((.CreatedAt | strings | clean) // null)} | sized | with_entries(select(.value != null))) | sort_by(.name))}
  | if $brief == "" then .release = $rel[0] else del(.host) end'

# _status_release_at <link>: the release <link> points to, with checksums and modes checked:
# {id, files, problems}; a JSON string when the link is not to a release; nothing when there is no link.
_status_release_at() {
  local link="$1" target dir line sum f i bad_modes
  local re='^([0-9a-f]{64}) [ *]((server|container)/[A-Za-z0-9_][A-Za-z0-9._/-]{0,254})$'
  local -a problems=() files=() sums=() present=()
  local -A actual=() listed=()
  target="$(readlink -- "$STATUS_PREFIX/$link" 2>/dev/null)" || return 0
  if ! [[ "$target" =~ ^releases/[A-Za-z0-9][A-Za-z0-9.+-]{0,127}$ ]]; then
    jq -n --arg t "${target//[^[:print:]]/?}" --arg l "$link" '"\($l) points to \($t), not to a release"'
    return 0
  fi
  dir="$STATUS_PREFIX/$target"
  if ! [[ -d "$dir" && ! -L "$dir" && -f "$dir/MANIFEST" && ! -L "$dir/MANIFEST" ]]; then
    jq -n --arg id "${target#releases/}" --arg l "$link" '"\($l): release \($id) has no MANIFEST"'
    return 0
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" ]] || continue
    if [[ "$line" =~ $re && "${BASH_REMATCH[2]}" != *..* ]]; then
      files+=("${BASH_REMATCH[2]}")
      sums+=("${BASH_REMATCH[1]}")
      listed["${BASH_REMATCH[2]}"]=1
    else
      line="${line:0:80}"
      problems+=("MANIFEST: unreadable line '${line//[^[:print:]]/?}'")
    fi
  done <"$dir/MANIFEST"
  for f in "${files[@]}"; do
    if [[ -f "$dir/$f" && ! -L "$dir/$f" ]]; then present+=("$f"); fi
  done
  if ((${#present[@]})); then
    # Names are checked above: one "<sum>  <name>" line each.
    sum="$(cd -- "$dir" && sha256sum -- "${present[@]}")" || die "cannot read release ${target#releases/}"
    while read -r line f; do actual["$f"]="$line"; done <<<"$sum"
  fi
  for ((i = 0; i < ${#files[@]}; i++)); do
    f="${files[i]}"
    if [[ -z "${actual[$f]-}" ]]; then
      problems+=("$f: missing")
    elif [[ "${actual[$f]}" != "${sums[i]}" ]]; then
      problems+=("$f: changed")
    fi
  done
  # install.sh: a release holds nothing its MANIFEST does not list.
  sum="$(cd -- "$dir" && find . -mindepth 1 ! -type d ! -path ./MANIFEST -printf '%P\n' | LC_ALL=C sort)" ||
    die "cannot read release ${target#releases/}"
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    # Only a name of the MANIFEST's form is looked up (no "@" or "*" as an array subscript).
    if ! [[ "$f" =~ ^(server|container)/[A-Za-z0-9_][A-Za-z0-9._/-]{0,254}$ && -n "${listed[$f]-}" ]]; then
      problems+=("${f//[^[:print:]]/?}: not in its MANIFEST")
    fi
  done <<<"$sum"
  # Match install.sh complete(), including EXECUTABLES. Separate paths with NUL until newlines are sanitized.
  bad_modes="$(cd -- "$dir" && find . \( -type d -perm /0022 -o -type f \( ! -perm 0644 ! -perm 0755 -o \
    \( -path ./server/fnkc-ctl -o -path ./server/install.sh -o -path ./server/refresh-trust-root.sh \) ! -perm 0755 \) \) \
    -printf '%04m %p\0' | LC_ALL=C sort -z | tr '\n' '?' | tr '\0' '\n')" ||
    die "cannot read release ${target#releases/}"
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    f="${line#* }"
    f="${f#./}"
    problems+=("${f//[^[:print:]]/?}: unexpected mode ${line%% *}")
  done <<<"$bad_modes"
  # One line per problem (control characters replaced above); none: no input at all.
  if ((${#problems[@]})); then printf '%s\n' "${problems[@]}"; fi |
    jq -Rn --arg id "${target#releases/}" --argjson n "${#files[@]}" '{id: $id, files: $n, problems: [inputs]}'
}

status_release() {
  local key r rec doc='{"problems": []}'
  for key in active:current previous:previous-release; do
    r="$(_status_release_at "${key#*:}")"
    [[ -n "$r" ]] || continue
    doc="$(jq -c --arg k "${key%%:*}" --argjson r "$r" \
      'if ($r | type) == "string" then .problems += [$r] else .[$k] = $r end' <<<"$doc")"
  done
  # install.sh switch_to: the intended current and previous-release, then the links before (releases/<id>).
  if [[ -e "$STATUS_PREFIX/.release-switch" ]]; then
    rec="$(head -c 4096 -- "$STATUS_PREFIX/.release-switch")" || die "cannot read $STATUS_PREFIX/.release-switch"
    doc="$(jq -Rn --argjson doc "$doc" '[inputs][0:4] | map(ltrimstr("releases/") | gsub("[[:cntrl:]]"; "?"))
      | $doc + {pendingSwitch: {current: (.[0] // ""), previous: (.[1] // ""), fromCurrent: (.[2] // ""),
        fromPrevious: (.[3] // "")}}' <<<"$rec")"
  fi
  if [[ ! -L "$STATUS_PREFIX/current" ]]; then
    doc="$(jq -c --arg p "$STATUS_PREFIX" \
      '.problems += ["no release installed in \($p): run server/install.sh from the server bundle"]' <<<"$doc")"
  fi
  printf '%s\n' "$doc"
}

_STATUS_TMP=''
_status_cleanup() {
  [[ -z "$_STATUS_TMP" ]] || rm -rf -- "$_STATUS_TMP"
}

# status_show [user]: admin status (every user) or admin projects <user>; USERS_FLAGS has sizes and json.
status_show() {
  local who="${1-}" sizes=0 doc
  [[ -z "$who" ]] || check_user "$who"
  [[ "$USERS_FLAGS" != *" sizes "* ]] || sizes=1
  _STATUS_TMP="$(mktemp -d)" || die "cannot create a temporary directory"
  on_exit _status_cleanup
  doc="$(status_read "$_STATUS_TMP" "$sizes")"
  doc="$(jq -c --arg who "$who" 'if $who == "" then . else .projects |= map(select(.user == $who)) end' <<<"$doc")"
  if [[ "$USERS_FLAGS" == *" json "* ]]; then
    jq . <<<"$doc"
  else
    status_text "$who" <<<"$doc"
  fi
}

status_text() {
  local now
  now="$(date -u +%s)"
  jq -r --arg who "${1-}" --argjson now "$now" "$_STATUS_TEXT_JQ"
}

# formatAdminStatus and formatRelease of admin-status.ts; the install.sh path and names are this repo's.
# shellcheck disable=SC2016 # a jq program, not shell
readonly _STATUS_TEXT_JQ='
  def f1: (. * 10 | round) as $t | "\($t / 10 | floor).\($t % 10)";
  def gib: "\(. / 1073741824 | f1) GiB";
  def size: if . >= 1073741824 then gib elif . >= 1048576 then "\(. / 1048576 | round) MiB"
    else "\(. / 1024 | round) KiB" end;
  def epoch: sub("\\.[0-9]+"; "") | try fromdateiso8601 catch null;
  def ago: epoch as $s | if $s == null then "?" else ([0, ($now - $s) / 60] | max | round) as $m
    | if $m < 120 then "\($m) min ago" else ($m / 60 | round) as $h
      | if $h < 48 then "\($h) h ago" else "\($h / 24 | round) days ago" end end end;
  def one: if . == null then "none" else "\(.id) (\(.files) files, "
    + (if (.problems | length) > 0 then "\(.problems | length) problems"
       else "all match its manifest" end) + ")" end;
  def pair($c; $p): "\(if $c == "" then "none" else $c end)\(if $p != "" then " (previous \($p))" else "" end)";
  .host as $h
  | "Host: \($h.cpus) CPUs, \($h.memory | gib); running projects: \($h.running); memory limits of running containers \($h.reserved | gib) (reserved for the system: \($h.reserveMemory)); per user: \($h.maxProjectsPerUser) projects, \($h.maxMemoryPerUser)",
    "Users with a key: \(if (.users | length) > 0 then .users | join(", ") else "none" end)",
    (.release // empty | . as $r
      | "Installed release: \($r.active | one); previous: \($r.previous | one)",
        ($r.active.problems // [] | .[] | "  ! active release: \(.)"),
        ($r.previous.problems // [] | .[] | "  ! previous release: \(.) (install.sh --rollback refuses it)"),
        ($r.pendingSwitch // empty | "  ! unfinished release switch (.release-switch): to \(pair(.current; .previous)), from \(pair(.fromCurrent; .fromPrevious)); an install.sh is running, or one was interrupted: the next sudo /opt/fnkc-ctl-sh/install.sh completes or undoes it"),
        ($r.problems[] | "  ! \(.)")),
    (.projects | map(select($who == "" or .user == $who)) as $ps
      | ($ps | group_by(.user)[] | ("",
          "\(.[0].user)\(if .[0].removedUser then " (removed: no key; their projects stay until you delete them: sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project)" else "" end)"),
        (.[] | "  \(.project): \(.state)"
          + (if .lastStart then ", last start \(.lastStart[0:16] | sub("T"; " ")) (\(.lastStart | ago))" else "" end)
          + (if .memory then ", memory \(.memory)" elif .memoryLimit then ", limit \(.memoryLimit | gib)" else "" end)
          + (if .positron then ", Positron \(.positron)" else "" end),
          (.image // empty | "    image \(.)"),
          (.stale // empty | "    stale container: \(.) (a leftover predecessor; remove-project, recover or the next start removes it)"),
          "    volumes: \(if (.volumes | length) > 0 then .volumes | map(.name + (if .size then " (\(.size | size))" else "" end)) | join(", ") else "none" end)"
          + (if (.volumes | length) > 0 and all(.volumes[]; .size != null) then "; \(.volumes | map(.size) | add | size) in all" else "" end))),
      (if ($ps | length) == 0 then "", (if $who == "" then "No projects on this host." else "No projects of \($who) on this host." end) else empty end)),
    (if (.restoreVolumes | length) > 0 then "",
      "Restore staging volumes (never connected to a project; inspect read-only, then sudo docker volume rm <name>):",
      (.restoreVolumes[] | "  \(.name): "
        + (if .created and (.created | epoch) != null then "created \(.created | epoch | todate | .[0:16] | sub("T"; " ")) UTC (\(.created | ago))" elif .created then "created \(.created)" else "created: unknown" end)
        + (if .source then ", from \(.source)" else "" end) + (if .size then ", \(.size | size)" else "" end))
     else empty end)'
