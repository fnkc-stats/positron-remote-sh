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
#   offboard_report <host>        stdin: a RemovalCheck; stdout: removalReport's Markdown (what deleting the project
#                                 would lose, file by file, and what gets deleted), as the client's Delete shows it
#   offboard_check <user> <dir> <project...>
#                                 inspect each project under its project lock (two at a time, as offboard.ts), print
#                                 "<project>: <lost>; <lost>" for each one with work not on Gitea or not checked, in
#                                 the order given; nothing when the key may go. <dir> holds the per-project files.
#
# All work must be on Gitea before the key goes: a revoked user can no longer push it, and nobody else can. Each
# inspection is removal_inspect (as remove-check and admin remove-project) in its own subshell: a refusal (running,
# recovery container, restored archive, a lock that stays busy, docker failing) ends only that subshell and becomes
# "not checked: <why>", and its exit handler (the temporary folder, on_exit) runs at that subshell's exit only.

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
        "$FNKC_PREFIX.stale.$user."*) p="${n#"$FNKC_PREFIX.stale.$user."}" ;;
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

# removalReport, nothingLost, tagNote, deletedObjects and size (src/client/remove.ts), wording unchanged. Changed:
# control characters (in file names, commit subjects, stash messages) are shown as "?", so a name cannot move the
# cursor or forge lines on root's terminal.
# shellcheck disable=SC2016 # a jq program, not shell
readonly OFFBOARD_REPORT_JQ='
  def lost: ['"$OFFBOARD_LOST_JQ"'];
  def size: if . >= 1048576 then ((. * 10 / 1048576 | round) as $t | "\($t / 10 | floor).\($t % 10) GB")
    elif . >= 1024 then "\(. / 1024 | round) MB" else "\(.) KB" end;
  def describe: . as $c
    | {M: "modified", A: "added", D: "deleted", R: "renamed", C: "copied", U: "conflict", T: "type changed"} as $w
    | if ($c | contains("U")) or $c == "AA" or $c == "DD" then "merge conflict"
      else [($c[0:1] | if . != " " and . != "" then "\($w[.] // .), staged" else empty end),
            ($c[1:2] | if . != " " and . != "" then $w[.] // . else empty end)] | join("; ") end;
  def list($title; $items; $more):
    if ($items | length) == 0 then empty
    else "## \($title)", "", ($items[] | "- `\(.)`"), (if $more > 0 then "- \u2026 and \($more) more" else empty end), ""
    end;
  def list($title; $items): list($title; $items; 0);
  (.git // null) as $g | ("~/" + .project) as $folder | lost as $lost
  | ("# Delete \(.project) on \($host)?", ""),
    (if ($lost | length) == 0 then
       "**No work that is not on Gitea was found.** "
       + (if $g != null then
            "The checkout in ~/\(.project)\(if ($g.branch // "") != "" then " (branch \($g.branch))" else "" end) has"
            + " nothing uncommitted, unpushed, stashed or ignored, compared with Gitea as of its last push or pull."
          else "\(.project) has no project folder on \u0027\($host)\u0027." end)
       + (if (.container // "") != "" then
            " Outside the project folder, the container\u2019s home holds only files that tools create by themselves"
            + " (caches, histories, Positron\u2019s server)."
          else "" end),
       ""
     else
       "**This work is not on Gitea and is lost when the project is deleted:**", "", ($lost[] | "- \(.)"), "",
       (if $g != null and (($g.error // "") != "" or $g.missing == true) then
          list("Everything in \($folder)"; [($g.topLevel // [])[] | "\($folder)/\(.)"])
        else empty end),
       (if $g != null then
          list("Commits not pushed to Gitea"; $g.unpushed // []; ($g.unpushedCount // 0) - ($g.unpushed // [] | length)),
          list("Stashes"; $g.stashes // []),
          list("Uncommitted changes"; [($g.changed // [])[] | "\($folder)/\(.path)  (\(.code | describe))"]),
          list("Untracked files and folders"; [($g.untracked // [])[] | "\($folder)/\(.)"]),
          list("Ignored by .gitignore (never pushed)"; [($g.ignored // [])[] | "\($folder)/\(.)"])
        else empty end),
       list("In the container\u2019s home, outside the project folder"; [(.outside // [])[] | "~/\(.)"]),
       "To keep it: open \(.project), commit and push (or copy the files elsewhere), stop it, then delete it again.",
       ""
     end),
    (($g.tags // []) as $t | if ($t | length) == 0 then empty else
       "Local tags are removed with the checkout: \($t[0:20] | join(", "))"
       + "\(if ($t | length) > 20 then " and \(($t | length) - 20) more" else "" end)."
       + " Their commits are on Gitea; a tag itself is there only if it was pushed.", "" end),
    "## Deleted in both cases", "",
    (if (.container // "") != "" then "- container \(.container)" else empty end),
    (.volumes[] | "- volume \(.name)\(if .kib != null then " (\(.kib | size))" else "" end): \(.holds)"),
    (if (.network // "") != "" then "- network \(.network)" else empty end),
    "",
    (($g.auxiliary // []) as $a | if ($a | length) == 0 then empty else
       "Editor and system files, not synced with Gitea and not counted as work: \([$a[] | "`\(.)`"] | join(", ")).",
       "" end),
    "The repository on Gitea is not touched: Open clones \(.project) again, as on a new computer."
  | gsub("[[:cntrl:]]"; "?")'

offboard_report() {
  jq -r --arg host "${1-}" "$OFFBOARD_REPORT_JQ"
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
