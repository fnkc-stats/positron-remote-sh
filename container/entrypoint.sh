#!/usr/bin/env bash
# Entrypoint of a project container. R10 copies it into the environment image's container as
# /usr/local/bin/fnkc-entrypoint before the first start (the image itself is not changed), with idle-watch.sh as
# /usr/local/bin/fnkc-idle-watch, fnkc-projects.sh as /usr/local/bin/fnkc-projects and the R files under
# /usr/local/lib/fnkc/.
#   no arguments:   set up SSH, mark the container ready (/run/fnkc-ready) and wait for the stop; stop preserves
#                   dependencies. No sshd listens: connect runs `sshd -i` per connection through docker exec.
#   with arguments: run the command (e.g. quarto render), nothing is set up
#
# Environment set by fnkc-ctl at creation (validated here, since each value ends up in a file):
#   SSH_PUBLIC_KEY, FNKC_PROJECT, FNKC_IMAGE_DIGEST, FNKC_CRAN_MIRROR, FNKC_IDLE_MINUTES (read by the idle watch)
# Tests source this file: it then only defines the functions and the paths below, which they may change.
set -euo pipefail
shopt -s inherit_errexit

U=analyst
H="/home/$U"
FNKC_LIB_DIR=/usr/local/lib/fnkc
ETC_ENVIRONMENT=/etc/environment
SITE_LIBRARY=/usr/local/lib/R/site-library
RESTORED_FLAG=/tmp/.fnkc-renv-restored
RUN_DIR=/run
IDLE_WATCH=/usr/local/bin/fnkc-idle-watch

fail() {
  echo "fnkc-entrypoint: $1" >&2
  exit 1
}

# check_env: refuse values that could add lines to the files they are written to
check_env() {
  local LC_ALL=C # ASCII ranges only
  # The same patterns and length caps as the gateway's (server/lib/grammar.sh sshkey and image, server/lib/config.sh
  # cranMirror). FNKC_IMAGE_DIGEST is the pin fnkc-ctl runs, repository@sha256:<hex>, not the bare digest.
  local key='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+={0,3}( [^[:cntrl:]]*)?$'
  local image='^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$'
  local mirror='^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~-]+)*/$'
  [[ -z "${SSH_PUBLIC_KEY:-}" || (${#SSH_PUBLIC_KEY} -le 16384 && "$SSH_PUBLIC_KEY" =~ $key) ]] ||
    fail 'invalid SSH_PUBLIC_KEY'
  [[ -z "${FNKC_PROJECT:-}" || "$FNKC_PROJECT" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] || fail 'invalid FNKC_PROJECT'
  [[ -z "${FNKC_IMAGE_DIGEST:-}" || (${#FNKC_IMAGE_DIGEST} -le 1024 && "$FNKC_IMAGE_DIGEST" =~ $image) ]] ||
    fail 'invalid FNKC_IMAGE_DIGEST'
  [[ -z "${FNKC_CRAN_MIRROR:-}" || (${#FNKC_CRAN_MIRROR} -le 2048 && "$FNKC_CRAN_MIRROR" =~ $mirror) ]] ||
    fail 'invalid FNKC_CRAN_MIRROR'
}

# root_owned <path>: Docker created this mount point (owned by root)
root_owned() { [[ -d "$1" && "$(stat -c %u -- "$1")" == 0 ]]; }

# The login key is passed at creation: docker create -e SSH_PUBLIC_KEY="ssh-ed25519 ..."
setup_key() {
  if [[ -n "${SSH_PUBLIC_KEY:-}" ]]; then
    install -d -m 700 -o "$U" -g "$U" -- "$H/.ssh"
    printf '%s\n' "$SSH_PUBLIC_KEY" >"$H/.ssh/authorized_keys"
    chown -- "$U:$U" "$H/.ssh/authorized_keys"
    chmod 600 -- "$H/.ssh/authorized_keys"
  fi
  [[ -s "$H/.ssh/authorized_keys" ]] || echo "fnkc-entrypoint: no authorized_keys (set SSH_PUBLIC_KEY)" >&2
}

# Docker creates missing mount points owned by root. Positron writes its logs to ~/.positron-server and its state to
# data/ and extensions/; the project volume is ~/<project>. bin/ is the host's shared read-only volume with Positron
# servers and stays as it is.
fix_mounts() {
  local d dirs=("$H/.positron-server" "$H/.positron-server/data" "$H/.positron-server/extensions")
  [[ -z "${FNKC_PROJECT:-}" ]] || dirs+=("$H/$FNKC_PROJECT")
  for d in "${dirs[@]}"; do
    if root_owned "$d"; then chown -- "$U:$U" "$d"; fi
  done
}

# R sessions load the additions in Rprofile.R (memory limit handling, renv restore) after the image's own
# Rprofile.site. The project's library volume (~/.fnkc-library) holds renv's cache: projects keep their packages in
# <project>/renv/library (project volume), as links into that cache, and the default cache (~/.cache) would be lost
# when the container is recreated, breaking every link. The image's site-library stays visible to renv, so a restore
# installs only packages the image lacks or has in another version.
setup_r() {
  command -v R >/dev/null 2>&1 || return 0
  local rhome
  rhome="$(R RHOME)"
  if [[ -f "$FNKC_LIB_DIR/Rprofile.R" ]]; then
    local site="$rhome/etc/Rprofile.site"
    local line="if (file.exists(\"$FNKC_LIB_DIR/Rprofile.R\")) source(\"$FNKC_LIB_DIR/Rprofile.R\")"
    grep -qxF -- "$line" "$site" 2>/dev/null || printf '%s\n' "$line" >>"$site"
  fi
  if [[ -d "$H/.fnkc-library" ]]; then
    if root_owned "$H/.fnkc-library"; then chown -- "$U:$U" "$H/.fnkc-library"; fi
    local renv_site="$rhome/etc/Renviron.site"
    # Only the lines written here (each start rewrites them); the image's own R_LIBS default stays
    if [[ -f "$renv_site" ]]; then
      sed -i -e '\#^[A-Z_]*=.*/\.fnkc-library/#d' -e '/^RENV_CONFIG_EXTERNAL_LIBRARIES=/d' \
        -e '/^RENV_CONFIG_REPOS_OVERRIDE=/d' -- "$renv_site"
    fi
    printf 'RENV_PATHS_CACHE=%s\nRENV_CONFIG_EXTERNAL_LIBRARIES=%s\n' "$H/.fnkc-library/renv-cache" "$SITE_LIBRARY" \
      >>"$renv_site"
    # Packages the image lacks come from the host's CRAN mirror (agent config cranMirror), for renv::install() as
    # well as for restores of renv.lock, whatever repository a lockfile names: the image's own repository (a PPM
    # snapshot, used to build it) is not reachable from every host. Rprofile.R sets options(repos) to the same mirror.
    if [[ -n "${FNKC_CRAN_MIRROR:-}" ]]; then
      printf 'RENV_CONFIG_REPOS_OVERRIDE=%s\n' "$FNKC_CRAN_MIRROR" >>"$renv_site"
    fi
  fi
}

# Explicit analysis environment identity (sshd does not inherit Docker ENV)
write_identity() {
  if [[ -f "$ETC_ENVIRONMENT" ]]; then sed -i -e '/^FNKC_IMAGE_DIGEST=/d' -e '/^FNKC_PROJECT=/d' -- "$ETC_ENVIRONMENT"; fi
  printf 'FNKC_IMAGE_DIGEST=%s\n' "${FNKC_IMAGE_DIGEST:-unknown}" >>"$ETC_ENVIRONMENT"
  [[ -z "${FNKC_PROJECT:-}" ]] || printf 'FNKC_PROJECT=%s\n' "$FNKC_PROJECT" >>"$ETC_ENVIRONMENT"
}

# Positron saves edited files by itself (5 s after the last change), so a stop for idleness or a long absence loses
# no edits: in the remote's Machine settings, only where the user has not set them. Settings that are not plain JSON
# (comments) are left as they are. The image has no jq: this runs in the node of the Positron server (the host's
# read-only volume), as the user, with the file name as its only argument.
AUTOSAVE_JS='
const fs = require("fs"); const f = process.argv[1];
let s = {}; try { s = JSON.parse(fs.readFileSync(f, "utf8")); } catch (e) { if (e.code !== "ENOENT") process.exit(0); }
if (s === null || typeof s !== "object" || Array.isArray(s)) process.exit(0);
const want = { "files.autoSave": "afterDelay", "files.autoSaveDelay": 5000 };
let changed = false;
for (const [k, v] of Object.entries(want)) if (!(k in s)) { s[k] = v; changed = true; }
if (changed) fs.writeFileSync(f, JSON.stringify(s, null, 2) + "\n");
'
set_autosave() {
  local node="" n data="$H/.positron-server/data"
  for n in "$H"/.positron-server/bin/*/node; do
    if [[ -x "$n" ]]; then
      node="$n"
      break
    fi
  done
  [[ -n "$node" && -d "$data" ]] || return 0
  runuser -u "$U" -- mkdir -p -- "$data/Machine" &&
    runuser -u "$U" -- "$node" -e "$AUTOSAVE_JS" "$data/Machine/settings.json" ||
    echo "fnkc-entrypoint: could not set autosave in $data/Machine/settings.json" >&2
}

# Files in the container's writable layer survive stop/start, but what they describe does not: the ready marker, the
# sshd pid an older entrypoint wrote (start's readiness still accepts it for containers that run one), a keep
# request, job leases (pids of the previous run) and the OOM marker (the cgroup's counter restarts at 0).
clear_run_state() {
  rm -rf -- "$RUN_DIR/fnkc-ready" "$RUN_DIR/fnkc-sshd.pid" "$RUN_DIR/fnkc-keep" "${TMP_DIR:-/tmp}/fnkc-jobs" \
    "${TMP_DIR:-/tmp}/.fnkc-oom-seen"
}

stopping() {
  trap '' TERM INT
  kill -TERM -- "$WAITER" 2>/dev/null || true
  wait "$WAITER" || true
  exit 0
}

main() {
  if (($# > 0)); then exec "$@"; fi
  check_env
  clear_run_state
  setup_key
  fix_mounts
  setup_r
  # The first R console after each start restores the project's renv.lock (see Rprofile.R)
  rm -f -- "$RESTORED_FLAG"
  write_identity
  # Every container gets its own host keys (the image has none)
  ssh-keygen -A >/dev/null
  # sshd's privilege separation directory, for the `sshd -i` of each connection
  mkdir -p -- "$RUN_DIR/sshd"
  set_autosave
  # Stops the container after FNKC_IDLE_MINUTES without connections and CPU use, or 3 days after the last window
  # closed while it computes (0: never)
  "$IDLE_WATCH" &
  # Stopping never rewrites dependencies. Use fnkc-projects snapshot for intentional changes.
  # No listening sshd (port 22 is reachable from the host and the project's network, past the gateway's checks):
  # connect starts `sshd -i` through docker exec. The container lives as long as this process.
  sleep infinity &
  WAITER=$!
  trap stopping TERM INT
  # Readiness (start.sh READY_HEALTH): set up, host keys made; sshd -t is checked there
  echo "$$" >"$RUN_DIR/fnkc-ready"
  # Returns only if the waiter dies, or early for a trapped signal (stopping then exits)
  wait "$WAITER"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
