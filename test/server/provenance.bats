#!/usr/bin/env bats
# server/lib/provenance.sh with the fake gh: offline verification of the client's proof (bundle and manifest), the
# verifiedDir marks, refusals with and without the provenance-refused code, gh failures that must surface, hostile
# proof content; the images.sh hook; server/refresh-trust-root.sh.

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  load '../helpers/gateway'
  setup_gateway getent
  export FNKC_LOG=stderr
  VERIFIED="$BATS_TEST_TMPDIR/verified"
  set_config --arg v "$VERIFIED" --arg d "$BATS_TEST_TMPDIR/locks" '.verifiedDir = $v | .lockDir = $d
    | .requireProvenance = true'
  fake_reply -o "fnkcsh:x:$(id -u):$(id -g)::$BATS_TEST_TMPDIR/home:/usr/sbin/nologin" -- getent passwd -- fnkcsh
  printf '{"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]}' >"$BATS_TEST_TMPDIR/manifest"
  HEX="$(sha256sum <"$BATS_TEST_TMPDIR/manifest")"
  HEX="${HEX%% *}"
  IMAGE="ghcr.io/fnkc-stats/r-env@sha256:$HEX"
  SUBJECT="$(base64 <"$BATS_TEST_TMPDIR/manifest" | tr -d '\n')"
  BUNDLE='{"mediaType":"application/vnd.dev.sigstore.bundle.v0.3+json"}'
  POLICY='fnkc-stats/positron-remote|.github/workflows/positron.yml|refs/heads/main'
  REQ="$BATS_TEST_TMPDIR/request.json"
  request "$BUNDLE" "$SUBJECT"
  printf '{"mediaType":"application/vnd.dev.sigstore.trustedroot+json;version=0.1","tlogs":[{}]}\n' >"$GW_ROOT_FILE"
  # gh attestation verify: keeps its argv and the files it was given, then answers from $FAKE_DIR/gh-answer
  local d
  d="$(fake_dir gh attestation verify)"
  cat >"$d/run" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$FAKE_DIR/gh-args"
cp -- "$3" "$FAKE_DIR/gh-manifest"
for a in "$@"; do
  case "$a" in --bundle=*) cp -- "${a#--bundle=}" "$FAKE_DIR/gh-bundle" ;; esac
done
[[ ! -f "$FAKE_DIR/gh-stderr" ]] || cat -- "$FAKE_DIR/gh-stderr" >&2
exit "$(cat -- "$FAKE_DIR/gh-status" 2>/dev/null || echo 0)"
EOF
  chmod +x -- "$d/run"
}

set_config() {
  jq "$@" "$GW_CONFIG" >"$GW_CONFIG.new" && mv -- "$GW_CONFIG.new" "$GW_CONFIG"
}

# request <bundle> <subject>: the StartRequest file with that proof ("-" leaves the field out).
request() {
  jq -n --arg b "$1" --arg s "$2" '{project: "p"}
    + (if $b == "-" then {} else {provenanceBundle: $b} end)
    + (if $s == "-" then {} else {provenanceSubject: $s} end)' >"$REQ"
}

# verify [image]: provenance_verify in a fresh strict-mode bash; prints OK=, CODE= and ERROR= lines.
verify() {
  FNKC_REQ_DIR="$BATS_TEST_TMPDIR/req" bash -c 'mkdir -p -- "$FNKC_REQ_DIR"
    source "$FNKC_LIB/config.sh"; config_require "$GW_CONFIG"; source "$FNKC_LIB/provenance.sh"
    provenance_verify "$1" "$2"
    printf "OK=%s\nCODE=%s\nERROR=%s\n" "$PROVENANCE_OK" "$PROVENANCE_CODE" "$PROVENANCE_ERROR"' verify "${1:-$IMAGE}" "$REQ"
}

# hook <image>: images.sh images_provenance_verified, prints IMAGE_PROVENANCE_OK.
hook() {
  bash -c 'source "$FNKC_LIB/config.sh"; config_require "$GW_CONFIG"; source "$FNKC_LIB/images.sh"
    images_provenance_verified "$1"; printf "%s\n" "$IMAGE_PROVENANCE_OK"' hook "$1"
}

ok_lines() {
  [[ "${lines[0]}" == "OK=$1" && "${lines[1]}" == "CODE=$2" ]] || {
    printf 'expected OK=%s CODE=%s; output:\n%s\n' "$1" "$2" "$output" >&2
    return 1
  }
}

@test "verify: a valid proof is checked by gh offline with the policy and remembered" {
  run --separate-stderr verify
  assert_status 0
  ok_lines true ''
  mapfile -t args <"$FAKE_DIR/gh-args"
  [[ "${args[0]} ${args[1]}" == 'attestation verify' ]]
  [[ "${args[2]}" == "$BATS_TEST_TMPDIR/req/provenance."*/manifest.json ]]
  [[ "${args[3]}" == '--repo=fnkc-stats/positron-remote' ]]
  [[ "${args[4]}" == "--bundle=$BATS_TEST_TMPDIR/req/provenance."*/bundle.jsonl ]]
  [[ "${args[5]}" == "--custom-trusted-root=$GW_ROOT_FILE" ]]
  [[ "${args[6]}" == '--signer-workflow=fnkc-stats/positron-remote/.github/workflows/positron.yml' ]]
  [[ "${args[7]}" == '--source-ref=refs/heads/main' && "${#args[@]}" -eq 8 ]]
  cmp -- "$FAKE_DIR/gh-manifest" "$BATS_TEST_TMPDIR/manifest"
  [[ "$(cat -- "$FAKE_DIR/gh-bundle")" == "$BUNDLE" ]]
  [[ "$(cat -- "$VERIFIED/$HEX")" == "$POLICY" ]]
  [[ "$(stat -c %a -- "$VERIFIED/$HEX")" == 600 && "$(stat -c %a -- "$VERIFIED")" == 700 ]]
  # the temporary directory is gone, and no temp mark is left
  [[ -z "$(ls -A -- "$BATS_TEST_TMPDIR/req")" && "$(ls -A -- "$VERIFIED")" == "$HEX" ]]
  # a verified digest needs neither the proof nor gh again
  : >"$FAKE_DIR/calls.log"
  request - -
  run verify
  ok_lines true ''
  refute_called gh
  run hook "$IMAGE"
  [[ "$output" == true ]]
}

@test "verify: without requireProvenance nothing is checked" {
  set_config '.requireProvenance = false'
  request - -
  run verify
  ok_lines true ''
  refute_called gh
}

@test "verify: a missing or oversized proof is refused without a code and without gh" {
  request - "$SUBJECT"
  run verify
  ok_lines false ''
  [[ "${lines[2]}" == "ERROR=missing or oversized image provenance bundle for $IMAGE; refusing to start (update FNKC Projects on your computer)" ]]
  request '' "$SUBJECT"
  run verify
  ok_lines false ''
  head -c $((1024 * 1024 + 1)) /dev/zero | tr "\0" x |
    jq -Rs --arg s "$SUBJECT" "{provenanceBundle: ., provenanceSubject: \$s}" >"$REQ"
  run verify
  ok_lines false ''
  assert_output_contains 'missing or oversized image provenance bundle'
  request "$BUNDLE" -
  run verify
  ok_lines false ''
  [[ "${lines[2]}" == "ERROR=missing or oversized image manifest for $IMAGE; refusing to start (update FNKC Projects on your computer)" ]]
  printf '[1, {"provenanceBundle": 2}]' >"$REQ"
  run verify
  ok_lines false ''
  refute_called gh
  [[ ! -e "$VERIFIED" ]]
}

@test "verify: a manifest that is not the pinned digest is refused with provenance-refused before gh" {
  request "$BUNDLE" "$(printf '{"other":1}' | base64 | tr -d '\n')"
  run verify
  ok_lines false provenance-refused
  [[ "${lines[2]}" == "ERROR=the manifest sent for $IMAGE does not match its digest; refusing to start" ]]
  request "$BUNDLE" 'not base64 $(touch /tmp/pwned) ;'
  run verify
  ok_lines false provenance-refused
  assert_output_contains 'does not match its digest'
  refute_called gh
  [[ ! -e "$VERIFIED" ]]
}

@test "verify: a missing or empty trust root is refused before gh" {
  printf ' \n\n' >"$GW_ROOT_FILE"
  run verify
  ok_lines false provenance-refused
  [[ "${lines[2]}" == "ERROR=image provenance verification failed for $IMAGE: the configured GitHub attestation trust root is missing or empty" ]]
  rm -f -- "$GW_ROOT_FILE"
  run verify
  ok_lines false provenance-refused
  refute_called gh
}

@test "verify: a gh refusal surfaces as provenance-refused with its last line and the trust root's age" {
  printf '1\n' >"$FAKE_DIR/gh-status"
  printf 'Loaded 1 attestation\n\nError: verifying with issuer: \033[31msigner mismatch\033[0m\n\n' >"$FAKE_DIR/gh-stderr"
  touch -d '2026-11-20 12:00:00 UTC' -- "$GW_ROOT_FILE"
  run verify
  ok_lines false provenance-refused
  [[ "${#lines[@]}" -eq 3 ]]
  [[ "${lines[2]}" == "ERROR=image provenance verification failed for $IMAGE: Error: verifying with issuer: ?[31msigner mismatch?[0m (the server's trust root was last refreshed 2026-11-20; if that is long ago, the server admin can run sudo /opt/fnkc-ctl-sh/current/server/refresh-trust-root.sh)" ]]
  [[ ! -e "$VERIFIED/$HEX" && -z "$(ls -A -- "$BATS_TEST_TMPDIR/req")" ]]
  # no message: the policy's default reason
  rm -f -- "$FAKE_DIR/gh-stderr"
  run verify
  ok_lines false provenance-refused
  assert_output_contains ': signature, image digest, signer, or source branch did not match policy (the server'
}

@test "verify: a long gh message is cut; a timed-out gh is named" {
  printf '1\n' >"$FAKE_DIR/gh-status"
  head -c 5000 /dev/zero | tr '\0' y >"$FAKE_DIR/gh-stderr"
  run verify
  ok_lines false provenance-refused
  [[ "${lines[2]}" == *": $(head -c 500 /dev/zero | tr '\0' y) (the server's trust root"* ]]
  printf '124\n' >"$FAKE_DIR/gh-status"
  run verify
  assert_output_contains ': gh attestation verify did not finish within 60 s (the server'
}

@test "verify: a huge gh message is cut without a broken pipe in the output" {
  # R139: with SIGPIPE ignored (as on some CI runners) a pipe cut early made tail print
  # "write error: Broken pipe" into the reply. The last line is far larger than a pipe buffer.
  printf '1\n' >"$FAKE_DIR/gh-status"
  {
    printf 'first line\n'
    head -c 1000000 /dev/zero | tr '\0' z
    printf '\n\n'
  } >"$FAKE_DIR/gh-stderr"
  trap '' PIPE
  run verify
  trap - PIPE
  ok_lines false provenance-refused
  [[ "${#lines[@]}" -eq 3 ]]
  [[ "${lines[2]}" == *": $(head -c 500 /dev/zero | tr '\0' z) (the server's trust root"* ]]
  [[ "$output" != *[Bb]roken* ]]
}

@test "verify: marks under another policy, links and other content do not count" {
  mkdir -p -- "$VERIFIED"
  printf 'someone/else|.github/workflows/positron.yml|refs/heads/main' >"$VERIFIED/$HEX"
  run hook "$IMAGE"
  [[ "$output" == false ]]
  printf '%s' "$POLICY" >"$BATS_TEST_TMPDIR/elsewhere"
  rm -f -- "$VERIFIED/$HEX"
  ln -s -- "$BATS_TEST_TMPDIR/elsewhere" "$VERIFIED/$HEX"
  run hook "$IMAGE"
  [[ "$output" == false ]]
  printf '1\n' >"$FAKE_DIR/gh-status"
  run verify
  ok_lines false provenance-refused
  # the current policy, written by hand, counts
  rm -f -- "$VERIFIED/$HEX"
  printf '%s' "$POLICY" >"$VERIFIED/$HEX"
  run hook "$IMAGE"
  [[ "$output" == true ]]
  # the policy follows the settings
  set_config '.provenanceWorkflow = ".github/workflows/other.yml"'
  run hook "$IMAGE"
  [[ "$output" == false ]]
}

@test "verify: an unpinned image dies before any proof is read" {
  run verify 'ghcr.io/fnkc-stats/r-env:latest'
  assert_status 1
  assert_output_contains 'image must be pinned'
  run hook '-rf@sha256:0'
  assert_status 1
  refute_called gh
}

@test "resolve-image: an image verified on this host passes the provenance check" {
  mkdir -p -- "$VERIFIED"
  printf '%s' "$POLICY" >"$VERIFIED/$HEX"
  fake_reply -o '[]' -s 1 -e "Error: No such image: $IMAGE" -- docker image inspect
  run bash "$REPO_ROOT/server/admin/resolve-image.sh" --agent-config "$GW_CONFIG" "$IMAGE"
  assert_status 1
  assert_output_contains "image not on this host: $IMAGE"
}

# refresh-trust-root.sh
# roots: how many trusted-root* files are in the test directory (a left temporary file would be one more).
roots() {
  local f=("$BATS_TEST_TMPDIR"/trusted-root*)
  echo "${#f[@]}"
}

ROOT_LINE='{"mediaType":"application/vnd.dev.sigstore.trustedroot+json;version=0.1","certificateAuthorities":[{"uri":"x"}]}'

@test "refresh-trust-root: --from installs a valid file in one step, mode 644" {
  local dest="$BATS_TEST_TMPDIR/etc/trusted-root.jsonl"
  mkdir -p -- "${dest%/*}"
  printf 'old\n' >"$dest"
  printf '%s\n\n{"tlogs":[{"baseUrl":"y"}]}\n' "$ROOT_LINE" >"$BATS_TEST_TMPDIR/new.jsonl"
  run "$REPO_ROOT/server/refresh-trust-root.sh" --from "$BATS_TEST_TMPDIR/new.jsonl" "$dest"
  assert_status 0
  assert_output_contains "refreshed $dest"
  cmp -- "$dest" "$BATS_TEST_TMPDIR/new.jsonl"
  [[ "$(stat -c %a -- "$dest")" == 644 && "$(ls -A -- "${dest%/*}")" == trusted-root.jsonl ]]
  refute_called gh
}

@test "refresh-trust-root: a file that is not a trust root keeps the current one" {
  local dest="$BATS_TEST_TMPDIR/trusted-root.jsonl" bad
  printf 'old\n' >"$dest"
  for bad in '' 'not json' '[]' '{"tlogs":[]}' '{"certificateAuthorities":"x"}' "$ROOT_LINE"$'\n''{"other":1}'; do
    printf '%s\n' "$bad" >"$BATS_TEST_TMPDIR/bad.jsonl"
    run "$REPO_ROOT/server/refresh-trust-root.sh" --from "$BATS_TEST_TMPDIR/bad.jsonl" "$dest"
    assert_status 1
    assert_output_contains 'does not look like a trust root; keeping the current file'
    [[ "$(cat -- "$dest")" == old && "$(roots)" -eq 1 ]]
  done
}

@test "refresh-trust-root: downloads with gh; a failed download keeps the current file" {
  local dest="$BATS_TEST_TMPDIR/trusted-root.jsonl"
  printf 'old\n' >"$dest"
  fake_reply -o "$ROOT_LINE" -- gh attestation trusted-root
  run "$REPO_ROOT/server/refresh-trust-root.sh" "$dest"
  assert_status 0
  [[ "$(cat -- "$dest")" == "$ROOT_LINE" ]]
  assert_called gh attestation trusted-root
  printf 'old\n' >"$dest"
  fake_reply -e 'HTTP 503' -s 1 -- gh attestation trusted-root
  rm -f -- "$(fake_dir gh attestation trusted-root)/stdout"
  run "$REPO_ROOT/server/refresh-trust-root.sh" "$dest"
  assert_status 1
  assert_output_contains 'gh attestation trusted-root failed; keeping the current file'
  [[ "$(cat -- "$dest")" == old && "$(roots)" -eq 1 ]]
}

@test "refresh-trust-root: a hung gh stopped by timeout leaves no temporary file and keeps the current one" {
  local dest="$BATS_TEST_TMPDIR/trusted-root.jsonl" d sig code
  printf 'old\n' >"$dest"
  d="$(fake_dir gh attestation trusted-root)"
  # as install.sh runs it (timeout -k 10 120): the signal goes to the script and to gh, which dies of it
  printf '#!/usr/bin/env bash\nprintf partial\nexec sleep 20\n' >"$d/run"
  chmod +x -- "$d/run"
  for sig in TERM:143 INT:130 HUP:129; do
    code="${sig#*:}" sig="${sig%:*}"
    run timeout -k 5 -s "$sig" --preserve-status 1 "$REPO_ROOT/server/refresh-trust-root.sh" "$dest"
    assert_status "$code"
    [[ "$(cat -- "$dest")" == old && "$(roots)" -eq 1 ]]
  done
  # a gh that ignores the signals: the script must not wait for it until timeout sends KILL, which no trap survives
  printf '#!/usr/bin/env bash\ntrap "" TERM INT HUP\nprintf %%s $$ >"$FAKE_DIR/gh.pid"\nprintf partial\nexec sleep 20 2>/dev/null\n' \
    >"$d/run"
  for sig in TERM:143 INT:130 HUP:129; do
    code="${sig#*:}" sig="${sig%:*}"
    SECONDS=0
    run timeout -k 5 -s "$sig" --preserve-status 1 "$REPO_ROOT/server/refresh-trust-root.sh" "$dest"
    assert_status "$code"
    ((SECONDS < 5))
    [[ "$(cat -- "$dest")" == old && "$(roots)" -eq 1 ]]
    # the script killed gh on its way out (gone, or a zombie not yet reaped)
    local pid
    pid="$(cat -- "$FAKE_DIR/gh.pid")"
    [[ ! -e "/proc/$pid" || "$(cut -d ' ' -f 3 -- "/proc/$pid/stat" 2>/dev/null)" =~ ^(Z|)$ ]]
  done
}

@test "refresh-trust-root: bad arguments are refused" {
  run "$REPO_ROOT/server/refresh-trust-root.sh" --from
  assert_status 2
  run "$REPO_ROOT/server/refresh-trust-root.sh" --from "$BATS_TEST_TMPDIR/none" "$BATS_TEST_TMPDIR/t"
  assert_status 1
  assert_output_contains 'no such file'
  run "$REPO_ROOT/server/refresh-trust-root.sh" relative/path
  assert_status 2
  run "$REPO_ROOT/server/refresh-trust-root.sh" /a /b
  assert_status 2
  refute_called gh
}
