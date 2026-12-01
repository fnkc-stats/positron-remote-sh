# shellcheck shell=bash
# offboard.sh: the check before `admin remove-user` revokes a user (docs/spec.md «Admin commands»; ported from
# positron-remote src/offboard.ts and lostWork in src/client/remove.ts).
#
#   source "$FNKC_LIB/users.sh"; users_setup ...   first: the settings, the lock directory and the journal
#   source "$FNKC_LIB/offboard.sh"                  sources removal.sh (and through it images.sh, docker.sh, lock.sh)
#
#   offboard_projects <user>      the user's projects on this host, one per line, sorted: every container and volume
#                                 under one of the user's project names, owned or not (an object that is not the
#                                 user's, or a restored archive, then fails that project's inspection: not checked)
#   offboard_lost                 stdin: a RemovalCheck; stdout: lostWork's short lines, nothing when all is on Gitea
#   offboard_check <user> <dir> <project...>
#                                 inspect each project under its project lock (two at a time, as offboard.ts), print
#                                 "<project>: <lost>; <lost>" for each one with work not on Gitea or not checked, in
#                                 the order given; nothing when the key may go. <dir> holds the per-project files.
#
# All work must be on Gitea before the key goes: a revoked user can no longer push it, and nobody else can. Each
# inspection is removal_inspect (as remove-check and admin remove-project) in its own subshell: a refusal (running,
# recovery container, restored archive, a lock that stays busy, docker failing) ends only that subshell and becomes
# "not checked: <why>", and its EXIT trap (the temporary folder) never replaces the caller's.

# shellcheck source=server/lib/removal.sh
source "$FNKC_LIB/removal.sh"

# Two inspections at a time: one large project does not stall the others; each may use a 512 MiB helper.
readonly OFFBOARD_READERS=2

offboard_projects() {
  local user="${1-}" n p
  local -a cnames=() vnames=()
  check_user "$user"
  # Names only, not labels: an object under the user's names without the labels must refuse, not go unseen.
  docker_ok -- ps -a --format '{{.Names}}' >/dev/null
  [[ -z "$DOCKER_OUT" ]] || mapfile -t cnames <<<"$DOCKER_OUT"
  docker_ok -- volume ls -q >/dev/null
  [[ -z "$DOCKER_OUT" ]] || mapfile -t vnames <<<"$DOCKER_OUT"
  {
    for n in "${cnames[@]}"; do
      n="${n//[[:space:]]/}"
      case "$n" in
        "$FNKC_PREFIX.recovery.$user."*) p="${n#"$FNKC_PREFIX.recovery.$user."}" ;;
        *) p="${n#"$FNKC_PREFIX-$user-"}" ;;
      esac
      if is_project "$p" && is_project_object_name container "$user" "$p" "$n"; then printf '%s\n' "$p"; fi
    done
    # Extensions volumes are left out: alone they hold nothing of the user's.
    for n in "${vnames[@]}"; do
      n="${n//[[:space:]]/}"
      p="${n#"$FNKC_PREFIX-$user-"}"
      p="${p%-*}"
      if is_project "$p" && is_project_object_name volume "$user" "$p" "$n"; then printf '%s\n' "$p"; fi
    done
  } | LC_ALL=C sort -u
}

# lostWork (src/client/remove.ts), wording unchanged.
# shellcheck disable=SC2016 # a jq program, not shell
readonly OFFBOARD_LOST_JQ='
  def n($k; $one; $many): "\($k) \(if $k == 1 then $one else $many end)";
  def n($k; $one): n($k; $one; $one + "s");
  .git as $g | (.outside // []) as $out
  | (if $g == null then empty
     elif ($g.error // "") != "" then "the checkout could not be read (\($g.error)): everything in the project folder"
     elif $g.missing == true then
       "the project folder is not a git checkout: \(n($g.topLevel // [] | length; "entry"; "entries")) in it"
     else empty end),
    (if ($g.unpushedCount // 0) != 0 then
       "\(n($g.unpushedCount; "commit")) not pushed to Gitea"
       + (if $g.noRemoteRefs == true then " (the checkout has never seen Gitea\u2019s branches)" else "" end)
     else empty end),
    (if ($g.stashes // [] | length) > 0 then n($g.stashes | length; "stash"; "stashes") else empty end),
    (if ($g.changed // [] | length) > 0 then "\(n($g.changed | length; "file")) with uncommitted changes" else empty end),
    (if ($g.untracked // [] | length) > 0 then
       n($g.untracked | length; "untracked file or folder"; "untracked files and folders")
     else empty end),
    (if ($g.ignored // [] | length) > 0 then
       "\(n($g.ignored | length; "file or folder"; "files and folders")) ignored by .gitignore (never pushed)"
     else empty end),
    (if ($out | length) > 0 then
       "\(n($out | length; "file or folder"; "files and folders")) in the container\u2019s home, outside the project folder"
     else empty end)'

offboard_lost() {
  jq -r "$OFFBOARD_LOST_JQ"
}

# _offboard_one <user> <project>: under the project lock (the caller's with_lock), the lost lines of one project.
_offboard_one() {
  removal_inspect "$1" "$2" 0
  offboard_lost <<<"$REMOVAL_JSON"
}

# _offboard_job <user> <project> <file prefix>: one inspection in a subshell; <prefix>.out, .err and .rc.
_offboard_job() {
  local rc=0
  # Started in the background and then waited for, never "( ... ) || rc=$?": errexit would be off in the whole
  # subshell, so a refusal inside one of removal.sh's "$(...)" would pass unnoticed and the project read as clean.
  (with_lock "$(project_lock "$1" "$2")" "$FNKC_LOCK_TIMEOUT" -- _offboard_one "$1" "$2") >"$3.out" 2>"$3.err" &
  wait "$!" || rc=$?
  printf '%s\n' "$rc" >"$3.rc"
}

offboard_check() {
  local user="${1-}" dir="${2-}" i=0 running=0 p rc why line
  local -a lost
  shift 2
  check_user "$user"
  [[ -d "$dir" ]] || die "offboard_check: no folder $dir"
  for p in "$@"; do check_project "$p"; done
  for p in "$@"; do
    if ((running >= OFFBOARD_READERS)); then
      wait -n || :
      running=$((running - 1))
    fi
    _offboard_job "$user" "$p" "$dir/offboard-$i" &
    running=$((running + 1))
    i=$((i + 1))
  done
  wait || :
  i=0
  for p in "$@"; do
    rc="$(cat -- "$dir/offboard-$i.rc" 2>/dev/null || :)"
    lost=()
    if [[ "$rc" == 0 ]]; then
      while IFS= read -r line; do [[ -z "$line" ]] || lost+=("$line"); done <"$dir/offboard-$i.out"
    else
      why="$(tail -n 1 -- "$dir/offboard-$i.err" 2>/dev/null || :)"
      why="${why#"$FNKC_LOG_TAG: "}"
      lost=("not checked: ${why:-exit status ${rc:-unknown}}")
    fi
    if ((${#lost[@]})); then
      line="$(printf '; %s' "${lost[@]}")"
      line="$p: ${line#; }"
      printf '%s\n' "${line//[[:cntrl:]]/?}"
    fi
    i=$((i + 1))
  done
}
