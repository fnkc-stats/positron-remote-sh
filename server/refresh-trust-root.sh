#!/usr/bin/env bash
# Refreshes GitHub's Sigstore trust root used for offline image provenance checks (server/lib/provenance.sh; ported
# from positron-remote ctl/server/refresh-trust-root.sh). Run as root; install.sh runs it weekly from a systemd timer:
# Sigstore rotates its keys, and a stale root would refuse new attestations.
#   refresh-trust-root.sh [/etc/fnkc-ctl-sh/trusted-root.jsonl]
#   refresh-trust-root.sh --from <file> [/etc/fnkc-ctl-sh/trusted-root.jsonl]
# --from installs a file made elsewhere instead of downloading it: on a server without GitHub access, run
# `gh attestation trusted-root > trusted-root.jsonl` on a computer with gh, and copy the file over.
# The current file is kept if the download fails or the new file does not look like a trust root: one JSON object
# per line, at least one, each with a non-empty certificateAuthorities or tlogs array. The new file replaces the old
# one in one step (a temporary file next to it, mode 644, renamed over it). The temporary file is removed on any
# exit, also when TERM, INT or HUP stops the script (timeout(1) giving up on a hung gh, systemd stopping the unit);
# a gh still running then is killed.
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C

usage() {
  echo 'usage: refresh-trust-root.sh [--from <file>] [destination]' >&2
  exit 2
}

FROM=''
if [[ "${1-}" == --from ]]; then
  [[ -n "${2-}" ]] || usage
  FROM="$2"
  shift 2
  [[ -f "$FROM" ]] || {
    echo "no such file: $FROM" >&2
    exit 1
  }
fi
(($# <= 1)) || usage
ROOT="${1:-/etc/fnkc-ctl-sh/trusted-root.jsonl}"
[[ "$ROOT" == /* && "$ROOT" != */ ]] || {
  echo "the destination must be an absolute file path: $ROOT" >&2
  exit 2
}

tmp='' gh_pid=''
cleanup() {
  [[ -z "$gh_pid" ]] || kill -KILL -- "$gh_pid" 2>/dev/null || true
  [[ -z "$tmp" ]] || rm -f -- "$tmp"
}
trap cleanup EXIT
# A signal ends the script through exit, so cleanup runs. gh runs in the background and the script waits for it with
# the wait builtin, which a trapped signal interrupts at once: a gh run in the foreground would delay the trap until
# gh returns, and a hung gh that ignores the signal would hold it until timeout -k sends KILL, which no trap survives.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
tmp="$(mktemp -- "$ROOT.XXXXXX")"
if [[ -n "$FROM" ]]; then
  cat -- "$FROM" >"$tmp"
else
  GH_NO_UPDATE_NOTIFIER=1 GH_PROMPT_DISABLED=1 gh attestation trusted-root >"$tmp" &
  gh_pid=$!
  if ! wait "$gh_pid"; then
    gh_pid=''
    echo "gh attestation trusted-root failed; keeping the current file" >&2
    exit 1
  fi
  gh_pid=''
fi
# shellcheck disable=SC2016 # a jq program, not shell
if ! jq -e -s '
  def nonempty($k): (.[$k] | type) == "array" and (.[$k] | length) > 0;
  length > 0 and all(.[]; type == "object" and (nonempty("certificateAuthorities") or nonempty("tlogs")))
' <"$tmp" >/dev/null 2>&1; then
  echo 'this does not look like a trust root; keeping the current file' >&2
  exit 1
fi
chmod 0644 -- "$tmp"
mv -f -- "$tmp" "$ROOT"
trap - EXIT
echo "refreshed $ROOT"
