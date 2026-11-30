#!/usr/bin/env bash
# fnkc-projects: workspace commands inside a project container, run as the user analyst (R10 copies it into the
# container as /usr/local/bin/fnkc-projects). fnkc-ctl runs init, data and busy through docker exec; the user runs
# the others in Positron's terminal. Initialization never updates an existing checkout.
set -euo pipefail
shopt -s inherit_errexit

usage() {
  echo "usage: fnkc-projects $1" >&2
  exit 2
}

# valid_project <name>: a project name as the gateway accepts it (ASCII only)
valid_project() {
  local LC_ALL=C
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]]
}

# keys_unlocked: this checkout has git-crypt keys, so it is decrypted
keys_unlocked() {
  local keys
  keys="$(git rev-parse --git-path git-crypt/keys)"
  [[ -d "$keys" && -n "$(find "$keys" -type f -print -quit)" ]]
}

# uses_git_crypt: some tracked file has the git-crypt filter
uses_git_crypt() {
  local files
  files="$(git ls-files -- ':(attr:filter=git-crypt)')"
  [[ -n "$files" ]]
}

# fnkc-projects init <id> <commit> <repository>: clone into ~/<id> (the empty project volume), at <commit>.
cmd_init() {
  (($# == 3)) || usage 'init <id> <commit> <repository>'
  local dir="$1" revision="$2" url="$3"
  valid_project "$dir" || exit 2
  (
    LC_ALL=C
    [[ "$revision" =~ ^[0-9a-f]{40}$ ]] || exit 2
    # fnkc-ctl validated the repository; here only what could change how git reads it
    [[ ${#url} -le 1024 && "$url" =~ ^[^-[:cntrl:]][^[:cntrl:]]*$ ]] || exit 2
  )
  local d="$HOME/$dir"
  # The lock lives on persistent storage and the kernel releases it after a killed clone.
  # Keep initialization state until every top-level entry has been promoted atomically.
  if [[ "${FNKC_INIT_LOCKED:-}" != 1 ]]; then
    exec flock -w 120 "$HOME/.fnkc-init-$dir.lock" env FNKC_INIT_LOCKED=1 "${BASH_SOURCE[0]}" init "$dir" "$revision" "$url"
  fi
  local stage="$d/.fnkc-init"
  if [[ -d "$d/.git" && ! -d "$stage" ]]; then
    [[ "$(git -C "$d" remote get-url origin)" == "$url" ]] || {
      echo 'repository mismatch' >&2
      exit 1
    }
    [[ "$(git -C "$d" rev-parse HEAD)" == "$revision" ]] || {
      echo 'checkout changed during Open; retry' >&2
      exit 1
    }
    [[ ! -e "$d/.fnkc-initializing" ]] || {
      echo 'legacy incomplete clone: preserve files and ask administrator to recover' >&2
      exit 1
    }
    rm -rf -- "$d/.fnkc-init-done"
    exit 0
  fi
  if [[ ! -d "$stage" ]]; then
    [[ -z "$(find "$d" -mindepth 1 -maxdepth 1 -print -quit)" ]] || {
      echo 'project directory is not empty' >&2
      exit 1
    }
    mkdir -- "$stage"
  fi
  export GIT_TERMINAL_PROMPT=0
  export GIT_SSH_COMMAND='ssh -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=10'
  if [[ ! -f "$stage/ready" ]]; then
    # Only unexposed staging data is discarded on retry; user files are never overwritten.
    [[ -z "$(find "$d" -mindepth 1 -maxdepth 1 ! -name .fnkc-init -print -quit)" ]] || {
      echo 'unexpected files alongside incomplete initialization; preserve and inspect them' >&2
      exit 1
    }
    rm -rf -- "$stage/repo"
    git clone --no-checkout -- "$url" "$stage/repo"
    git -C "$stage/repo" fetch origin "$revision"
    local branch
    branch="$(git -C "$stage/repo" symbolic-ref --short refs/remotes/origin/HEAD)"
    branch="${branch#origin/}"
    git -C "$stage/repo" checkout -B "$branch" "$revision" --
    [[ ! -e "$stage/repo/.fnkc-init" && ! -e "$stage/repo/.fnkc-init-done" ]] || {
      echo 'repository uses reserved .fnkc-init path' >&2
      exit 1
    }
    printf '%s\n%s\n' "$url" "$revision" >"$stage/request"
    : >"$stage/ready"
  fi
  local request=()
  mapfile -t request <"$stage/request"
  [[ "${request[0]:-}" == "$url" && "${request[1]:-}" == "$revision" ]] || {
    echo 'initialization belongs to another repository or revision; retry its original revision' >&2
    exit 1
  }
  # Rename within the volume: no second copy and each entry is either staged or promoted after a crash.
  local entry target
  shopt -s dotglob nullglob
  for entry in "$stage/repo"/*; do
    target="$d/${entry##*/}"
    [[ ! -e "$target" && ! -L "$target" ]] || {
      echo "refusing to overwrite $target" >&2
      exit 1
    }
    mv -- "$entry" "$target"
  done
  shopt -u dotglob nullglob
  mv -- "$stage" "$d/.fnkc-init-done"
  rm -rf -- "$d/.fnkc-init-done"
}

# fnkc-projects busy: what is still computing (Stop asks before it ends them): the user's processes that used CPU
# in the last two seconds, without sshd and Positron's own server (its node processes). R and Python consoles
# count. One line each: <pid> <percent of a core> <what>
cmd_busy() {
  local tick me pid t t0 used comm args what
  tick="$(getconf CLK_TCK 2>/dev/null)" || tick=100
  [[ "$tick" =~ ^[1-9][0-9]{0,5}$ ]] || tick=100
  me="$(id -u)"
  local -A before=()
  while read -r pid t; do before[$pid]="$t"; done < <(cpu_times "$me")
  sleep 2
  while read -r pid t; do
    t0="${before[$pid]:-$t}"
    used=$((t - t0))
    ((used > 0)) || continue
    comm="$(cat -- "/proc/$pid/comm" 2>/dev/null)" || continue
    args="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | cut -c1-120)" || continue
    case "$comm" in sshd | sshd-session) continue ;; esac
    case "$comm:$args" in node:*.positron-server/*) continue ;; esac
    case "$comm" in ark) what='R console' ;; *) what="${args:-$comm}" ;; esac
    case "$comm:$args" in python*:*positron*) what='Python console' ;; esac
    printf '%s %s %s\n' "$pid" "$((used * 100 / (2 * tick)))" "${what//[[:cntrl:]]/?}"
  done < <(cpu_times "$me")
}

# cpu_times <uid>: "<pid> <user+system clock ticks>" for that user's processes, except this script and its children
cpu_times() {
  local d pid stat f
  for d in /proc/[0-9]*; do
    [[ "$(stat -c %u -- "$d" 2>/dev/null)" == "$1" ]] || continue
    stat="$(cat -- "$d/stat" 2>/dev/null)" || continue
    pid="${d#/proc/}"
    # Fields after the command name, which is in parentheses and may contain spaces: 4 is ppid, 14-15 CPU time
    read -ra f <<<"${stat##*) }"
    [[ "$pid" != "$$" && "${f[1]:-}" != "$$" && "$pid" != "$BASHPID" && "${f[1]:-}" != "$BASHPID" ]] || continue
    [[ "${f[11]:-}" =~ ^[0-9]+$ && "${f[12]:-}" =~ ^[0-9]+$ ]] || continue
    printf '%s %s\n' "$pid" "$((f[11] + f[12]))"
  done
}

# fnkc-projects unlock <key file>: decrypt the checkout with git-crypt. A GPG key (for repositories with git-crypt
# add-gpg-user) is imported into this container's keyring first; a git-crypt key file is used as it is. Drag the file
# into the project folder in Positron, run this, and the file is removed from the folder afterwards.
cmd_unlock() {
  [[ $# -eq 1 && -f "$1" ]] || usage 'unlock <key file>'
  local key top
  key="$(realpath -- "$1")"
  top="$(git rev-parse --show-toplevel)"
  # A key file in the project folder is removed afterwards, also when unlocking fails: never leave it to be committed
  if [[ "$key" == "$top"/* ]]; then
    UNLOCK_KEY="$key" UNLOCK_TOP="$top"
    trap 'rm -f -- "$UNLOCK_KEY"; echo "Removed ${UNLOCK_KEY#"$UNLOCK_TOP"/} from the project folder (keep your own copy)."' EXIT
  fi
  if [[ "$(head -c 12 -- "$key" | tr -d '\000')" == GITCRYPTKEY ]]; then
    git-crypt unlock "$key"
  else
    gpg --batch --import -- "$key"
    # The gpg-agent the import started cannot use the imported key ("Bad secret key", GnuPG 2.4); a new one can
    gpgconf --kill gpg-agent
    git-crypt unlock
  fi
  echo 'Decrypted. The checkout stays decrypted until: fnkc-projects lock'
}

# fnkc-projects run <command> [args...]: a PID lease in /tmp/fnkc-jobs keeps the idle watch from stopping the
# container while an I/O-bound job runs. The wrapper stays alive until the command exits.
cmd_run() {
  (($# > 0)) || usage 'run <command> [args...]'
  mkdir -p -- /tmp/fnkc-jobs
  RUN_LEASE="/tmp/fnkc-jobs/$$"
  : >"$RUN_LEASE"
  trap 'rm -f -- "$RUN_LEASE"' EXIT
  "$@"
}

CMD="${1:-status}"
(($# == 0)) || shift
case "$CMD" in
  init) cmd_init "$@" ;;
  status)
    git status --short --branch
    if keys_unlocked; then echo 'Data: unlocked (persists until explicitly locked)'; else echo 'Data: locked or unencrypted'; fi
    ;;
  data)
    # none, locked or unlocked: whether tracked files use git-crypt, and whether this checkout is decrypted (Open asks)
    if keys_unlocked; then
      echo unlocked
    elif uses_git_crypt; then
      echo locked
    else
      echo none
    fi
    ;;
  sync)
    git fetch --prune origin
    echo 'Fetched only. Choose a branch/revision explicitly; reopen if container.json changes.'
    ;;
  snapshot)
    # Serialize against startup restoration; keep installed changes visible to the snapshot process.
    valid_project "${FNKC_PROJECT:-}" || {
      echo 'fnkc-projects: not in a managed project' >&2
      exit 1
    }
    flock -w 120 "$HOME/$FNKC_PROJECT/renv/.fnkc-environment.lock" \
      env FNKC_RENV_ACTION=snapshot Rscript /usr/local/lib/fnkc/snapshot.R
    ;;
  unlock) cmd_unlock "$@" ;;
  lock)
    git-crypt lock
    echo 'Tracked encrypted files locked. Review/remove plaintext reports and temporary outputs separately.'
    ;;
  run) cmd_run "$@" ;;
  busy) cmd_busy ;;
  *)
    echo 'commands: init, status, data, sync (fetch only), snapshot, unlock <key file>, lock, run, busy' >&2
    exit 2
    ;;
esac
