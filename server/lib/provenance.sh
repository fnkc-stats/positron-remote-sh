# shellcheck shell=bash disable=SC2034 # PROVENANCE_* are read by the callers
# provenance.sh: the host's check that a runnable image was built by the team's workflow, offline (docs/plan.md
# decision 2, docs/spec.md «Images»; ported from positron-remote src/provenance.ts). The client sends the image's
# attestation bundle and its top manifest in the StartRequest (provenanceBundle, provenanceSubject: the manifest in
# base64); the manifest's sha256 must be the pinned digest, and `gh attestation verify` checks the bundle against
# that file with the installed Sigstore trust root (trustedRootFile), with no network. A digest that passed is
# remembered in verifiedDir, so later starts of it need neither the proof nor gh.
#
#   source "$FNKC_LIB/config.sh"; config_require ...   first: the CFG_* settings are read from there
#   source "$FNKC_LIB/provenance.sh"
#
#   provenance_policy                    what must have signed an image here: <repository>|<workflow>|refs/heads/main
#   provenance_verified <image>          sets PROVENANCE_OK=true when <image>'s digest passed verification on this
#                                        host under the current policy (its verifiedDir file holds the policy)
#   provenance_verify <image> <request>  verifyImageProvenance: <request> is a file with the StartRequest object;
#                                        sets PROVENANCE_OK, PROVENANCE_CODE and PROVENANCE_ERROR, see below
#   provenance_root_refreshed            the trust root's mtime, ISO (UTC), or nothing when there is none
#   provenance_accepted <image>          sets PROVENANCE_OK=true when requireProvenance is off, else as
#                                        provenance_verified: <image> may run here under the active policy
#   provenance_container_mark <image>    write <image>|<repository>|<workflow>; empty image yields the policy suffix
#   provenance_container_marked <json>   sets PROVENANCE_OK=true when requireProvenance is off, or when the container
#                                        (a `docker inspect` array) carries the current verified-image mark: its
#                                        fnkcsh.provenance label is "<FNKC_IMAGE_DIGEST>|<repository>|<workflow>"
#                                        (container.sh create_args sets both; connect.sh checks the same)
#
# A helper that mounts a user's volumes (checkout.sh, removal.sh) runs only an image accepted under the active policy:
# provenance_accepted for a pin, provenance_container_marked for a container's own image ID.
#
# provenance_verify sets PROVENANCE_OK=true when requireProvenance is off, the digest was verified before, or the
# proof verifies now (then the digest is remembered; a failure to remember only means the next start verifies
# again). Otherwise PROVENANCE_OK=false and PROVENANCE_ERROR says why; PROVENANCE_CODE is provenance-refused, or empty
# for a missing or oversized proof (an old client: no code, as in positron-remote). Like images.sh, these functions
# report through variables and return 0: call them as plain commands, never in "$(...)" or as a condition. They die
# only on an image argument that is not pinned (the caller has checked it) or when no private temporary directory can
# be made.
#
# The proof is untrusted: the bundle and the manifest are written to files in a private temporary directory and only
# passed to gh as file names; the base64 text is decoded by base64 -d, and gh's message is reduced to its last line,
# without control characters, at most PROVENANCE_MAX_WHY bytes.

[[ -n "${FNKC_PROVENANCE_LOADED:-}" ]] && return 0
FNKC_PROVENANCE_LOADED=1

[[ -n "${CFG_JSON:-}" ]] || {
  printf 'provenance.sh: load the settings first (config_require)\n' >&2
  exit 1
}

readonly PROVENANCE_MAX_BUNDLE=$((1024 * 1024))
readonly PROVENANCE_MAX_SUBJECT=$((4 * 1024 * 1024))
# base64 of PROVENANCE_MAX_SUBJECT bytes, as provenance.ts allows
readonly PROVENANCE_MAX_SUBJECT_B64=$((PROVENANCE_MAX_SUBJECT * 4 / 3 + 4))
readonly PROVENANCE_SOURCE_REF=refs/heads/main
readonly PROVENANCE_TIMEOUT=60
readonly PROVENANCE_MAX_WHY=500
# What the admin runs to refresh the trust root (server/refresh-trust-root.sh in the active release).
readonly PROVENANCE_REFRESH_COMMAND='sudo /opt/fnkc-ctl-sh/current/server/refresh-trust-root.sh'
# A verifiedDir file is the policy text; anything longer is not a mark.
readonly PROVENANCE_MAX_MARK=4096

PROVENANCE_OK=false PROVENANCE_CODE='' PROVENANCE_ERROR='' _PROVENANCE_IMAGE=''

provenance_policy() {
  printf '%s|%s|%s' "$CFG_PROVENANCE_REPOSITORY" "$CFG_PROVENANCE_WORKFLOW" "$PROVENANCE_SOURCE_REF"
}

# _provenance_hex <image>: the digest's hex of a pinned image, or die.
_provenance_hex() {
  is_match '[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}' "${1-}" 1024 ||
    die "provenance: image must be pinned as repository@sha256:<64 lowercase hex digits>"
  printf '%s' "${1##*@sha256:}"
}

provenance_verified() {
  local hex file mark
  PROVENANCE_OK=false
  hex="$(_provenance_hex "${1-}")"
  file="$CFG_VERIFIED_DIR/$hex"
  # A link is never a mark (admin resolve-image reads this as root).
  [[ -f "$file" && ! -L "$file" ]] || return 0
  mark="$(head -c "$PROVENANCE_MAX_MARK" -- "$file" 2>/dev/null)" || return 0
  [[ "$mark" != "$(provenance_policy)" ]] || PROVENANCE_OK=true
}

provenance_accepted() {
  if [[ "$CFG_REQUIRE_PROVENANCE" != true ]]; then
    _provenance_hex "${1-}" >/dev/null
    PROVENANCE_OK=true
    return 0
  fi
  provenance_verified "${1-}"
}

provenance_container_mark() {
  printf '%s|%s|%s' "$1" "$CFG_PROVENANCE_REPOSITORY" "$CFG_PROVENANCE_WORKFLOW"
}

provenance_container_marked() {
  PROVENANCE_OK=false
  if [[ "$CFG_REQUIRE_PROVENANCE" != true ]]; then
    PROVENANCE_OK=true
    return 0
  fi
  if jq -e --arg label "$LABEL_PROVENANCE" --arg suffix "$(provenance_container_mark '')" '
      .[0] as $c
      | ([($c.Config.Env // [])[] | strings | select(startswith("FNKC_IMAGE_DIGEST="))
          | ltrimstr("FNKC_IMAGE_DIGEST=")][0] // "") as $image
      | $image != "" and (($c.Config.Labels // {})[$label] == ($image + $suffix))' \
    <<<"${1-}" >/dev/null 2>&1; then
    PROVENANCE_OK=true
  fi
}

provenance_root_refreshed() {
  [[ -f "$CFG_TRUSTED_ROOT_FILE" ]] || return 0
  date -u -r "$CFG_TRUSTED_ROOT_FILE" '+%Y-%m-%dT%H:%M:%S.%3NZ'
}

# _provenance_refuse <message>: PROVENANCE_CODE=provenance-refused, with provenance.ts's prefix.
_provenance_refuse() {
  PROVENANCE_CODE=provenance-refused
  PROVENANCE_ERROR="image provenance verification failed for $_PROVENANCE_IMAGE: $1"
}

# _provenance_remember <hex>: write the policy to verifiedDir/<hex> in one step (temp file, rename).
_provenance_remember() {
  local file="$CFG_VERIFIED_DIR/$1"
  { [[ -d "$CFG_VERIFIED_DIR" ]] || (umask 077 && mkdir -p -- "$CFG_VERIFIED_DIR"); } &&
    (umask 077 && provenance_policy >"$file.tmp.$$") &&
    mv -f -- "$file.tmp.$$" "$file"
}

provenance_verify() {
  local image="${1-}" request="${2-}" hex dir
  PROVENANCE_OK=false PROVENANCE_CODE='' PROVENANCE_ERROR=''
  _PROVENANCE_IMAGE="$image"
  hex="$(_provenance_hex "$image")"
  if [[ "$CFG_REQUIRE_PROVENANCE" != true ]]; then
    PROVENANCE_OK=true
    return 0
  fi
  provenance_verified "$image"
  [[ "$PROVENANCE_OK" != true ]] || return 0

  dir="$(umask 077 && mktemp -d "${FNKC_REQ_DIR:-${TMPDIR:-/tmp}}/provenance.XXXXXX")" ||
    die "provenance: cannot make a temporary directory"
  _provenance_check "$image" "$request" "$hex" "$dir"
  rm -rf -- "$dir"
}

# _provenance_check <image> <request> <hex> <dir>: provenance_verify's work in its temporary directory.
_provenance_check() {
  local image="$1" request="$2" hex="$3" dir="$4" size sum rc=0 why refreshed
  # The proof, as files; a missing or non-string field is an empty file.
  if ! jq -j 'if type == "object" then .provenanceBundle | strings else empty end' <"$request" >"$dir/bundle.jsonl" ||
    ! jq -j 'if type == "object" then .provenanceSubject | strings else empty end' <"$request" >"$dir/subject.b64"; then
    PROVENANCE_ERROR="cannot read the image provenance proof for $image; refusing to start"
    return 0
  fi
  size="$(wc -c <"$dir/bundle.jsonl")"
  if ((size == 0 || size > PROVENANCE_MAX_BUNDLE)); then
    PROVENANCE_ERROR="missing or oversized image provenance bundle for $image; refusing to start (update FNKC Projects on your computer)"
    return 0
  fi
  size="$(wc -c <"$dir/subject.b64")"
  if ((size == 0 || size > PROVENANCE_MAX_SUBJECT_B64)); then
    PROVENANCE_ERROR="missing or oversized image manifest for $image; refusing to start (update FNKC Projects on your computer)"
    return 0
  fi
  # Text that is not base64 decodes to nothing that matches.
  sum=''
  if base64 -d <"$dir/subject.b64" >"$dir/manifest.json" 2>/dev/null; then
    sum="$(sha256sum <"$dir/manifest.json")"
    sum="${sum%% *}"
  fi
  if [[ "$sum" != "$hex" ]]; then
    PROVENANCE_CODE=provenance-refused
    PROVENANCE_ERROR="the manifest sent for $image does not match its digest; refusing to start"
    return 0
  fi
  if [[ ! -f "$CFG_TRUSTED_ROOT_FILE" ]] || ! grep -q '[^[:space:]]' -- "$CFG_TRUSTED_ROOT_FILE" 2>/dev/null; then
    _provenance_refuse 'the configured GitHub attestation trust root is missing or empty'
    return 0
  fi
  GH_NO_UPDATE_NOTIFIER=1 GH_PROMPT_DISABLED=1 timeout "$PROVENANCE_TIMEOUT" \
    gh attestation verify "$dir/manifest.json" --repo="$CFG_PROVENANCE_REPOSITORY" --bundle="$dir/bundle.jsonl" \
    --custom-trusted-root="$CFG_TRUSTED_ROOT_FILE" \
    --signer-workflow="$CFG_PROVENANCE_REPOSITORY/$CFG_PROVENANCE_WORKFLOW" \
    --source-ref="$PROVENANCE_SOURCE_REF" >/dev/null 2>"$dir/gh.err" || rc=$?
  if ((rc != 0)); then
    if ((rc == 124)); then
      why="gh attestation verify did not finish within $PROVENANCE_TIMEOUT s"
    else
      # Cut with a substring, not `| head -c`: head closing the pipe early made tail print
      # "write error: Broken pipe" into the reply where SIGPIPE is ignored (R139).
      why="$(grep -v '^[[:space:]]*$' -- "$dir/gh.err" | tail -n 1 || true)"
      why="$(LC_ALL=C && why="${why:0:PROVENANCE_MAX_WHY}" && printf "%s" "${why//[[:cntrl:]]/?}")"
      [[ -n "$why" ]] || why='signature, image digest, signer, or source branch did not match policy'
    fi
    refreshed="$(provenance_root_refreshed || true)"
    refreshed="${refreshed:0:10}"
    _provenance_refuse "$why (the server's trust root was last refreshed ${refreshed:-never}; if that is long ago, the server admin can run $PROVENANCE_REFRESH_COMMAND)"
    return 0
  fi
  PROVENANCE_OK=true
  _provenance_remember "$hex" 2>/dev/null || log warning "provenance: could not remember the verified digest of $image"
}
