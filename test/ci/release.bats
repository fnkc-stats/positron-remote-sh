#!/usr/bin/env bats
# shellcheck disable=SC2154 # stderr is set by bats' run --separate-stderr
# .github/scripts/release-version.sh, build-release.sh, verify-release.sh and publish-release.sh (release.yml,
# checks.yml).
#
# Each test builds from its own git repository: the scripts and this repository's server/, container/ and
# client/fnkc, committed. The extension and its compatibility file are stand-ins. gh is the fake (test/helpers).

bats_require_minimum_version 1.5.0

setup() {
  load '../helpers/common'
  setup_fakes
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
  W="$BATS_TEST_TMPDIR/repo"
  mkdir -p -- "$W/.github/scripts" "$W/client"
  cp -- "$REPO_ROOT"/.github/scripts/*.sh "$W/.github/scripts/"
  cp -R -- "$REPO_ROOT/server" "$REPO_ROOT/container" "$W/"
  cp -p -- "$REPO_ROOT/client/fnkc" "$W/client/fnkc"
  git -C "$W" init -q -b main
  git -C "$W" add -A
  git -C "$W" commit -qm one
  IN="$BATS_TEST_TMPDIR/in"
  OUT="$BATS_TEST_TMPDIR/out"
  mkdir -p -- "$IN"
  printf '{"protocol":1,"capabilities":["long-running-v1","content-removal-v1"]}\n' >"$IN/compat.json"
  printf 'PK\003\004 a stand-in vsix\n' >"$IN/x.vsix"
  export W IN OUT
}

build() { bash "$W/.github/scripts/build-release.sh" "${1-0.4.7}" "$IN/compat.json" "$IN/x.vsix" "${2-$OUT}"; }
verify() { bash "$W/.github/scripts/verify-release.sh" "$@"; }
# version_of <package version, as JSON>: release-version.sh in $W on a package.json with that version
version_of() {
  printf '{"name":"x","version":%s}\n' "$1" >"$IN/package.json"
  (cd -- "$W" && bash "$W/.github/scripts/release-version.sh" "$IN/package.json")
}
# tag <name>...: lightweight release tags in $W
tag() {
  local t
  for t in "$@"; do git -C "$W" tag -- "$t"; done
}
publish() { bash "$W/.github/scripts/publish-release.sh" "$@"; }
# reanswer <fake_reply args> -- <name> [word...]: replace a scenario's whole answer (fake_reply keeps files it is
# not given, such as an earlier status)
reanswer() {
  local -a opts=()
  while [[ "$1" != -- ]]; do
    opts+=("$1")
    shift
  done
  shift
  rm -rf -- "$(fake_dir "$@")"
  fake_reply "${opts[@]}" -- "$@"
}
commit_all() { git -C "$W" add -A && git -C "$W" commit -qm "$1"; }
# resum <dir>: rewrite the checksums after a test changed an asset on purpose
resum() {
  (
    cd -- "$1" || exit 1
    for a in fnkc-ctl-sh-server.tar.gz fnkc fnkcsh-projects.vsix fnkcsh-projects-compat.json; do sha256sum -- "$a" >"$a.sha256"; done
    sha256sum -- fnkc-ctl-sh-server.tar.gz fnkc fnkcsh-projects.vsix fnkcsh-projects-compat.json >SHA256SUMS
  )
}

@test "version: no release tag yet starts the patch at 0" {
  run --separate-stderr version_of '"0.4.7"'
  assert_status 0
  [ "$output" = 0.4.0 ]
  run --separate-stderr version_of '"1.12.0"'
  assert_status 0
  [ "$output" = 1.12.0 ]
}

@test "version: 1 + the highest published patch of the major.minor, compared as numbers, without gaps" {
  tag fnkcsh-projects-v0.4.0 fnkcsh-projects-v0.4.2 fnkcsh-projects-v0.4.10 fnkcsh-projects-v0.4.9
  git -C "$W" tag -a -m annotated -- fnkcsh-projects-v0.4.11
  run --separate-stderr version_of '"0.4.0"'
  assert_status 0
  [ "$output" = 0.4.12 ]
  # a tag on a commit that is not in HEAD still holds its number
  git -C "$W" checkout -q -b side
  git -C "$W" commit -q --allow-empty -m side
  tag fnkcsh-projects-v0.4.20
  git -C "$W" checkout -q main
  run --separate-stderr version_of '"0.4.3"'
  assert_status 0
  [ "$output" = 0.4.21 ]
}

@test "version: tags of another major.minor do not count" {
  tag fnkcsh-projects-v0.5.7 fnkcsh-projects-v1.4.9 fnkcsh-projects-v0.40.3 fnkcsh-projects-v10.4.8 fnkcsh-projects-v0.3.99
  run --separate-stderr version_of '"0.4.0"'
  assert_status 0
  [ "$output" = 0.4.0 ]
  run --separate-stderr version_of '"0.5.0"'
  assert_status 0
  [ "$output" = 0.5.8 ]
}

@test "version: pre-release, malformed and foreign tags do not count; a draft has no tag and keeps its number" {
  tag fnkcsh-projects-v0.4.1
  tag fnkcsh-projects-v0.4.9-rc.1 fnkcsh-projects-v0.4.8-draft fnkcsh-projects-v0.4.07 fnkcsh-projects-v0.4.5x \
    'fnkcsh-projects-v0.4.6.1' v0.4.50 other-v0.4.60 fnkcsh-projects-v0.4.x fnkcsh-projects-v0.4.1234567890
  run --separate-stderr version_of '"0.4.0"'
  assert_status 0
  [ "$output" = 0.4.2 ]
  # a draft release of 0.4.2 left by a failed run has no git tag: the next run builds 0.4.2 again and completes it
  run --separate-stderr version_of '"0.4.0"'
  [ "$output" = 0.4.2 ]
}

@test "version: the extension's own package.json makes a release version" {
  run --separate-stderr bash -c 'cd -- "$1" && bash .github/scripts/release-version.sh "$2"' _ "$W" "$REPO_ROOT/extension/package.json"
  assert_status 0
  [[ "$output" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.0$ ]]
}

@test "version: a bad package version fails" {
  local v
  for v in '"0.4"' '"0.4.0-rc.1"' '"v0.4.0"' '"01.4.0"' '" 0.4.0"' '"0.4.0\n1.2.3"' '""' 'null' '4' '["0.4.0"]'; do
    run --separate-stderr version_of "$v"
    assert_status 1
    [ -z "$output" ]
    [[ "$stderr" == *"bad version"* ]]
  done
  run --separate-stderr bash "$W/.github/scripts/release-version.sh" "$IN/missing.json"
  assert_status 1
  [ -z "$output" ]
}

@test "version: a patch past the release version format, a missing repository or extra arguments fail" {
  tag fnkcsh-projects-v0.4.999999999
  run --separate-stderr version_of '"0.4.0"'
  assert_status 1
  [ -z "$output" ]
  [[ "$stderr" == *"bad release version"* ]]
  printf '{"version":"0.4.0"}\n' >"$IN/package.json"
  run --separate-stderr bash -c 'cd -- "$1" && GIT_CEILING_DIRECTORIES="$1" bash "$2" "$3"' _ "$IN" "$W/.github/scripts/release-version.sh" "$IN/package.json"
  assert_status 1
  [ -z "$output" ]
  [[ "$stderr" == *"cannot list the release tags"* ]]
  run --separate-stderr bash "$W/.github/scripts/release-version.sh" "$IN/package.json" 123
  assert_status 1
  [[ "$stderr" == *usage* ]]
}

@test "version: release.yml computes the version with release-version.sh before building, after a checkout with tags" {
  local wf="$REPO_ROOT/.github/workflows/release.yml"
  grep -q -- 'version="$(.github/scripts/release-version.sh extension/package.json)"' "$wf"
  run grep -q -- 'run_number' "$wf"
  assert_status 1
  # the version step comes before the extension is built, in the job that builds, whose checkout fetches all tags
  local v b c
  v="$(grep -n -- 'release-version\.sh' "$wf" | cut -d: -f1)"
  b="$(grep -n -- 'name: Build the extension' "$wf" | cut -d: -f1)"
  c="$(grep -n -- '^  release:' "$wf" | cut -d: -f1)"
  [ "$v" -lt "$b" ] && [ "$c" -lt "$v" ]
  sed -n "${c},${v}p" -- "$wf" | grep -q -- 'fetch-depth: 0'
}

@test "build: the assets, checksums and a bundle with server/ and container/ at the top level" {
  run --separate-stderr build
  assert_status 0
  cd -- "$OUT"
  sha256sum -c --strict --quiet SHA256SUMS
  for a in fnkc-ctl-sh-server.tar.gz fnkc fnkcsh-projects.vsix fnkcsh-projects-compat.json; do
    sha256sum -c --strict --quiet -- "$a.sha256"
  done
  [[ "$(tar -tzf fnkc-ctl-sh-server.tar.gz | cut -d/ -f1 | sort -u | tr '\n' ' ')" == "container server " ]]
  [[ "$(tar -xOzf fnkc-ctl-sh-server.tar.gz server/VERSION)" == 0.4.7 ]]
  [[ "$(jq -c . fnkcsh-projects-compat.json)" == '{"capabilities":["long-running-v1","content-removal-v1"],"protocol":1}' ]]
  [[ -x fnkc ]]
  [[ "$(./fnkc --version)" == "fnkc 0.4.7" ]]
  git -C "$W" show HEAD:client/fnkc >"$BATS_TEST_TMPDIR/client-original"
  sed 's/^FNKC_VERSION="0\.4\.7"/FNKC_VERSION="dev"/' fnkc >"$BATS_TEST_TMPDIR/client-unstamped"
  cmp -- "$BATS_TEST_TMPDIR/client-original" "$BATS_TEST_TMPDIR/client-unstamped"
  verify 0.4.7 "$OUT"
}

@test "build: the bundle is the committed tree, exec bits kept, only VERSION stamped" {
  build
  mkdir -- "$BATS_TEST_TMPDIR/x" "$BATS_TEST_TMPDIR/head"
  tar -xzf "$OUT/fnkc-ctl-sh-server.tar.gz" -C "$BATS_TEST_TMPDIR/x"
  git -C "$W" archive HEAD -- server container | tar -x -C "$BATS_TEST_TMPDIR/head"
  run diff -r "$BATS_TEST_TMPDIR/head" "$BATS_TEST_TMPDIR/x"
  assert_status 1
  [[ "$output" == *"server/VERSION"* && "$(grep -c '^diff\|^Only' <<<"$output")" -eq 1 ]]
  local mode path
  while IFS= read -r -d '' rec; do
    mode="${rec%% *}" path="${rec#*$'\t'}"
    if [[ "$mode" == 100755 ]]; then [[ -x "$BATS_TEST_TMPDIR/x/$path" ]]; else [[ ! -x "$BATS_TEST_TMPDIR/x/$path" ]]; fi
  done < <(git -C "$W" ls-tree -r -z HEAD -- server container)
  [[ -z "$(tar -tvzf "$OUT/fnkc-ctl-sh-server.tar.gz" | awk '$2 != "0/0"')" ]]
}

@test "build: uncommitted changes are not shipped" {
  echo '# local edit' >>"$W/server/fnkc-ctl"
  echo 'stray' >"$W/server/stray.sh"
  build
  [[ "$(tar -xOzf "$OUT/fnkc-ctl-sh-server.tar.gz" server/fnkc-ctl)" == "$(git -C "$W" show HEAD:server/fnkc-ctl)" ]]
  refute tar -tzf "$OUT/fnkc-ctl-sh-server.tar.gz" server/stray.sh
}

@test "build: reproducible from the same commit" {
  build 0.4.7 "$OUT"
  sleep 1
  build 0.4.7 "$BATS_TEST_TMPDIR/out2"
  cmp -- "$OUT/fnkc-ctl-sh-server.tar.gz" "$BATS_TEST_TMPDIR/out2/fnkc-ctl-sh-server.tar.gz"
  cmp -- "$OUT/SHA256SUMS" "$BATS_TEST_TMPDIR/out2/SHA256SUMS"
}

@test "build: refuses links and names install.sh refuses in server/ or container/" {
  ln -s ../fnkc-ctl "$W/server/lib/link.sh"
  commit_all link
  run --separate-stderr build
  assert_status 1
  [[ "$stderr" == *"not a regular file in the bundle (mode 120000): server/lib/link.sh"* ]]

  git -C "$W" rm -q server/lib/link.sh
  printf 'x\n' >"$W/container/bad name.sh"
  commit_all space
  run --separate-stderr build "0.4.7" "$BATS_TEST_TMPDIR/o2"
  assert_status 1
  [[ "$stderr" == *"a file name server/install.sh refuses: container/bad\\ name.sh"* ]]

  git -C "$W" rm -q 'container/bad name.sh'
  printf 'x\n' >"$W/server/.hidden"
  commit_all hidden
  run --separate-stderr build "0.4.7" "$BATS_TEST_TMPDIR/o3"
  assert_status 1
  [[ "$stderr" == *"refuses: server/.hidden"* ]]
}

@test "build: refuses a bundle without a file install.sh needs" {
  git -C "$W" rm -q server/agent.example.json
  commit_all gone
  run --separate-stderr build
  assert_status 1
  [[ "$stderr" == *"the bundle lacks server/agent.example.json"* ]]
}

@test "build: refuses bad versions" {
  local v
  for v in 1.2 01.2.3 1.2.3-rc1 -1.2.3 '1.2.3 ' 1.2.3/x ''; do
    run --separate-stderr build "$v" "$BATS_TEST_TMPDIR/o-$RANDOM"
    assert_status 1
    [[ "$stderr" == *"version must be"* ]]
  done
}

@test "build: refuses a compatibility file of another shape" {
  local c
  for c in '{"protocol":1,"capabilities":["long-running-v1"],"x":1}' '{"protocol":1.5,"capabilities":["long-running-v1"]}' \
    '{"protocol":"1","capabilities":["long-running-v1"]}' '{"protocol":1,"capabilities":[]}' \
    '{"protocol":1,"capabilities":["a-v1","a-v1"]}' '{"protocol":1,"capabilities":["Bad-v1"]}' \
    '{"protocol":1,"capabilities":["x; rm -rf /"]}' '{"protocol":0,"capabilities":["a-v1"]}' '[1]' 'not json'; do
    printf '%s\n' "$c" >"$IN/compat.json"
    run --separate-stderr build 0.4.7 "$BATS_TEST_TMPDIR/o-$RANDOM"
    assert_status 1
    [[ "$stderr" == *"the compatibility file must be"* ]]
  done
}

@test "build: refuses an extension package that is not a zip, and a non-empty output directory" {
  printf 'not a zip\n' >"$IN/x.vsix"
  run --separate-stderr build
  assert_status 1
  [[ "$stderr" == *"not a zip file"* ]]
  printf 'PK\003\004\n' >"$IN/x.vsix"
  mkdir -p -- "$OUT"
  : >"$OUT/old"
  run --separate-stderr build
  assert_status 1
  [[ "$stderr" == *"the output directory is not empty"* ]]
}

@test "build notes: whether the server bundle changed since the previous release" {
  build 0.4.7 "$BATS_TEST_TMPDIR/a"
  grep -qF 'changed: yes (first release)' "$BATS_TEST_TMPDIR/a/notes.md"

  git -C "$W" tag fnkcsh-projects-v0.4.7
  git -C "$W" tag not-a-release-tag
  echo '# client only' >>"$W/client/fnkc"
  commit_all client
  build 0.4.8 "$BATS_TEST_TMPDIR/b"
  grep -qF 'changed: no (same as fnkcsh-projects-v0.4.7)' "$BATS_TEST_TMPDIR/b/notes.md"

  git -C "$W" tag fnkcsh-projects-v0.4.8
  echo '# server' >>"$W/container/entrypoint.sh"
  commit_all server
  build 0.4.10 "$BATS_TEST_TMPDIR/c"
  grep -qF 'changed: yes (since fnkcsh-projects-v0.4.8)' "$BATS_TEST_TMPDIR/c/notes.md"
}

@test "build notes: the staged server serves both clients" {
  build 0.4.7 "$BATS_TEST_TMPDIR/a"
  grep -qF 'serves this extension and fnkc: yes' "$BATS_TEST_TMPDIR/a/notes.md"
}

@test "build: refuses a ping response missing the extension's required capabilities or protocol" {
  printf '{"protocol":1,"capabilities":["long-running-v1","aa-v1","zz-v2"]}\n' >"$IN/compat.json"
  run --separate-stderr build
  assert_status 1
  [[ "$stderr" == *'the extension requires missing capabilities: aa-v1, zz-v2'* ]]
  [ ! -e "$OUT/SHA256SUMS" ]

  printf '{"protocol":2,"capabilities":["long-running-v1"]}\n' >"$IN/compat.json"
  run --separate-stderr build 0.4.7 "$BATS_TEST_TMPDIR/b"
  assert_status 1
  [[ "$stderr" == *'the extension speaks protocol 2, the server 1 to 1'* ]]
  [ ! -e "$BATS_TEST_TMPDIR/b/SHA256SUMS" ]
}

@test "build: the shipped fnkc refuses a protocol the extension fixture accepts" {
  # The staged server and the extension fixture speak only protocol 2. The shipped CLI still speaks 1.
  sed -i -e 's/^FNKC_PROTOCOL=1$/FNKC_PROTOCOL=2/' -e 's/^FNKC_MIN_PROTOCOL=1$/FNKC_MIN_PROTOCOL=2/' \
    "$W/server/requests/ping.sh"
  commit_all 'stage a server that speaks protocol 2 only'
  printf '{"protocol":2,"capabilities":["long-running-v1"]}\n' >"$IN/compat.json"
  run --separate-stderr build
  assert_status 1
  [[ "$stderr" == *'with incompatible protocol'* ]]
  [[ "$stderr" == *'the shipped fnkc cannot use the staged server'* ]]
  [ ! -e "$OUT/SHA256SUMS" ]
}

@test "verify: tampered, missing and extra files" {
  build
  cp -R -- "$OUT" "$BATS_TEST_TMPDIR/t1"
  printf 'x' >>"$BATS_TEST_TMPDIR/t1/fnkc"
  run --separate-stderr verify 0.4.7 "$BATS_TEST_TMPDIR/t1"
  assert_status 1
  [[ "$stderr" == *"SHA256SUMS does not match the assets"* ]]

  cp -R -- "$OUT" "$BATS_TEST_TMPDIR/t2"
  echo "0000  fnkc" >"$BATS_TEST_TMPDIR/t2/fnkc.sha256"
  run --separate-stderr verify 0.4.7 "$BATS_TEST_TMPDIR/t2"
  assert_status 1
  [[ "$stderr" == *"fnkc.sha256 does not match fnkc"* ]]

  cp -R -- "$OUT" "$BATS_TEST_TMPDIR/t3"
  rm -- "$BATS_TEST_TMPDIR/t3/fnkcsh-projects-compat.json.sha256"
  run --separate-stderr verify 0.4.7 "$BATS_TEST_TMPDIR/t3"
  assert_status 1
  [[ "$stderr" == *"missing from the release: fnkcsh-projects-compat.json.sha256"* ]]

  cp -R -- "$OUT" "$BATS_TEST_TMPDIR/t4"
  : >"$BATS_TEST_TMPDIR/t4/.extra"
  run --separate-stderr verify 0.4.7 "$BATS_TEST_TMPDIR/t4"
  assert_status 1
  [[ "$stderr" == *"unexpected file in the release: .extra"* ]]

  run --separate-stderr verify 0.4.8 "$OUT"
  assert_status 1
  [[ "$stderr" == *"server/VERSION is 0.4.7, not 0.4.8"* ]]
}

@test "verify: fnkc must report the release version, including after download without an exec bit" {
  build
  chmod 0644 -- "$OUT/fnkc"
  verify 0.4.7 "$OUT"

  git -C "$W" show HEAD:client/fnkc >"$OUT/fnkc"
  resum "$OUT"
  run --separate-stderr verify 0.4.7 "$OUT"
  assert_status 1
  [[ "$stderr" == *'fnkc --version did not report fnkc 0.4.7'* ]]
}

@test "verify: a bundle with a link or a stray top-level directory is refused" {
  build
  local s="$BATS_TEST_TMPDIR/s"
  mkdir -p -- "$s"
  tar -xzf "$OUT/fnkc-ctl-sh-server.tar.gz" -C "$s"
  ln -s /etc/passwd "$s/server/lib/pw"
  tar -czf "$OUT/fnkc-ctl-sh-server.tar.gz" -C "$s" server container
  resum "$OUT"
  run --separate-stderr verify 0.4.7 "$OUT"
  assert_status 1
  [[ "$stderr" == *"holds something other than files and directories"* ]]

  rm -- "$s/server/lib/pw"
  mkdir -- "$s/etc"
  : >"$s/etc/x"
  tar -czf "$OUT/fnkc-ctl-sh-server.tar.gz" -C "$s" server container etc
  resum "$OUT"
  run --separate-stderr verify 0.4.7 "$OUT"
  assert_status 1
  [[ "$stderr" == *"holds a name install.sh refuses: etc"* ]]
}

@test "verify --attest: every asset against release.yml on main; a failed verification surfaces" {
  build
  fake_reply -- gh attestation verify
  verify 0.4.7 "$OUT" --attest fnkc-stats/positron-remote-sh
  local a
  for a in fnkc-ctl-sh-server.tar.gz fnkc fnkcsh-projects.vsix fnkcsh-projects-compat.json; do
    assert_called gh attestation verify "$a" --repo fnkc-stats/positron-remote-sh \
      --signer-workflow fnkc-stats/positron-remote-sh/.github/workflows/release.yml --source-ref refs/heads/main
  done
  fake_reply -s 1 -e 'no matching attestation' -- gh attestation verify fnkc
  git -C "$W" show HEAD:client/fnkc >"$OUT/fnkc"
  resum "$OUT"
  run --separate-stderr verify 0.4.7 "$OUT" --attest fnkc-stats/positron-remote-sh
  assert_status 1
  [[ "$stderr" == *"fnkc: no valid attestation"* ]]
  run --separate-stderr verify 0.4.7 "$OUT" --attest 'a/b;c'
  assert_status 1
}

# Publishing, with gh faked: main at $C, no release of this version yet, the latest release 0.4.5; the fake
# `gh release download` copies the files from $SERVED (by default, the build).
publish_setup() {
  build
  C="$(git -C "$W" rev-parse HEAD)"
  SERVED="$OUT"
  export C SERVED GH_REPO=fnkc-stats/positron-remote-sh RELEASE_RETRY_DELAY=0
  fake_reply -o "$C" -- gh api
  fake_reply -s 1 -e 'release not found' -- gh release view fnkcsh-projects-v0.4.7
  fake_reply -o fnkcsh-projects-v0.4.5 -- gh release view --json
  fake_reply -- gh release create
  fake_reply -- gh release upload
  fake_reply -- gh release edit
  local d
  d="$(fake_dir gh release download)"
  cat >"$d/run" <<'EOF'
#!/usr/bin/env bash
while (($#)) && [[ "$1" != --dir ]]; do shift; done
cp -- "$SERVED"/* "$2/"
rm -f -- "$2/notes.md"
EOF
  chmod +x -- "$d/run"
}

@test "publish: a draft first, checked after download, then published as the latest release" {
  publish_setup
  run --separate-stderr publish 0.4.7 "$OUT" "$C"
  assert_status 0
  local files=() a
  for a in fnkc-ctl-sh-server.tar.gz fnkc fnkcsh-projects.vsix fnkcsh-projects-compat.json; do files+=("$OUT/$a" "$OUT/$a.sha256"); done
  assert_called gh release create fnkcsh-projects-v0.4.7 --draft --target "$C" --title "FNKC Projects SH 0.4.7" \
    --notes-file "$OUT/notes.md" -- "${files[@]}" "$OUT/SHA256SUMS"
  assert_called gh release edit fnkcsh-projects-v0.4.7 --draft=false --latest=true
  # published only after the download was checked
  [[ "$(fake_calls gh | grep -n 'release download' | cut -d: -f1)" -lt "$(fake_calls gh | grep -n -- '--draft=false' | cut -d: -f1)" ]]
}

@test "publish: never when main has moved on, or the version is already published" {
  publish_setup
  fake_reply -o 0123456789012345678901234567890123456789 -- gh api
  run --separate-stderr publish 0.4.7 "$OUT" "$C"
  assert_status 1
  [[ "$stderr" == *"main has moved on"* ]]
  [[ -z "$(fake_calls gh | grep -E 'release (create|upload|edit)')" ]]

  fake_reply -o "$C" -- gh api
  reanswer -o false -- gh release view fnkcsh-projects-v0.4.7
  run --separate-stderr publish 0.4.7 "$OUT" "$C"
  assert_status 1
  [[ "$stderr" == *"fnkcsh-projects-v0.4.7 is already published"* ]]
  [[ -z "$(fake_calls gh | grep -E 'release (create|upload|edit)')" ]]
}

@test "publish: a download that differs from the build is retried, then the draft stays unpublished" {
  publish_setup
  cp -R -- "$OUT" "$BATS_TEST_TMPDIR/bad"
  git -C "$W" show HEAD:client/fnkc >"$BATS_TEST_TMPDIR/bad/fnkc"
  resum "$BATS_TEST_TMPDIR/bad"
  export SERVED="$BATS_TEST_TMPDIR/bad"
  run --separate-stderr publish 0.4.7 "$OUT" "$C"
  assert_status 1
  [[ "$stderr" == *"the downloaded fnkc differs from the build"* ]]
  [[ "$stderr" == *"could not be completed; run the workflow again"* ]]
  [[ "$(fake_calls gh | grep -c 'release download')" -eq 3 ]]
  # the retries upload into the draft the first attempt made
  [[ "$(fake_calls gh | grep -c 'release create')" -eq 1 && "$(fake_calls gh | grep -c 'release upload')" -eq 2 ]]
  [[ -z "$(fake_calls gh | grep -- '--draft=false')" ]]
}

@test "publish: a failed upload surfaces; an earlier draft is completed instead of created" {
  publish_setup
  fake_reply -s 1 -e 'HTTP 502' -- gh release create
  RELEASE_ATTEMPTS=1 run --separate-stderr publish 0.4.7 "$OUT" "$C"
  assert_status 1
  [[ "$stderr" == *"could not be completed"* ]]

  reanswer -o true -- gh release view fnkcsh-projects-v0.4.7
  run --separate-stderr publish 0.4.7 "$OUT" "$C"
  assert_status 0
  assert_called gh release edit fnkcsh-projects-v0.4.7 --target "$C" --notes-file "$OUT/notes.md"
  [[ "$(fake_calls gh | grep -c 'release upload fnkcsh-projects-v0.4.7 --clobber --')" -eq 1 ]]
  assert_called gh release edit fnkcsh-projects-v0.4.7 --draft=false --latest=true
}

@test "publish: not the latest release when a newer one is (or the same version is)" {
  publish_setup
  fake_reply -o fnkcsh-projects-v0.4.12 -- gh release view --json
  publish 0.4.7 "$OUT" "$C"
  assert_called gh release edit fnkcsh-projects-v0.4.7 --draft=false --latest=false

  reanswer -s 1 -e "release not found" -- gh release view --json
  publish 0.4.7 "$OUT" "$C"
  assert_called gh release edit fnkcsh-projects-v0.4.7 --draft=false --latest=true

  fake_reply -s 1 -e 'HTTP 500' -- gh release view --json
  run --separate-stderr publish 0.4.7 "$OUT" "$C"
  assert_status 1
  [[ "$stderr" == *"cannot read the latest release"* ]]
}

needed() { (cd -- "$W" && bash .github/scripts/release-needed.sh); }

@test "release needed: first release, unchanged, changed in each released directory, not for other files" {
  run --separate-stderr needed
  assert_status 0
  [ "$output" = yes ]
  [[ "$stderr" == *"no release yet"* ]]

  git -C "$W" tag fnkcsh-projects-v0.4.7
  git -C "$W" tag not-a-release-tag
  mkdir -p -- "$W/docs"
  echo '# docs' >"$W/docs/x.md"
  commit_all docs
  run --separate-stderr needed
  assert_status 0
  [ "$output" = no ]
  [[ "$stderr" == *"as in fnkcsh-projects-v0.4.7"* ]]

  local d
  for d in server container client extension; do
    git -C "$W" tag -f fnkcsh-projects-v0.4.8 >/dev/null
    mkdir -p -- "$W/$d"
    echo "# $d" >>"$W/$d/changed"
    commit_all "$d"
    run --separate-stderr needed
    [ "$output" = yes ] || {
      echo "not released: $d"
      return 1
    }
    [[ "$stderr" == *"changed since fnkcsh-projects-v0.4.8"* ]]
  done
}

@test "release needed: a server change stays pending until a release tag covers it, whatever is pushed next" {
  git -C "$W" tag fnkcsh-projects-v0.4.7
  echo '# server' >>"$W/server/install.sh"
  commit_all server
  # its own run did not publish (main moved on): the next push, docs only, still releases it
  mkdir -p -- "$W/docs"
  echo '# docs' >"$W/docs/x.md"
  commit_all docs
  run --separate-stderr needed
  [ "$output" = yes ]
  # a release tag on another branch does not count
  git -C "$W" checkout -q -b other HEAD~2
  echo '# elsewhere' >>"$W/server/install.sh"
  commit_all elsewhere
  git -C "$W" tag fnkcsh-projects-v0.4.9
  git -C "$W" checkout -q main
  run --separate-stderr needed
  [ "$output" = yes ]
  [[ "$stderr" == *"since fnkcsh-projects-v0.4.7"* ]]
}

@test "publish: a push run whose commit is no longer main ends with a notice and publishes nothing" {
  publish_setup
  fake_reply -o 0123456789012345678901234567890123456789 -- gh api
  RELEASE_SUPERSEDED=skip run --separate-stderr publish 0.4.7 "$OUT" "$C"
  assert_status 0
  [[ "$output" == *'::notice::main has moved on to 012345678901: 0.4.7'* ]]
  [[ -z "$(fake_calls gh | grep -E 'release (create|upload|edit)')" ]]
  # any other value keeps the failure; so does a head of main that is not a commit SHA
  RELEASE_SUPERSEDED=fail run --separate-stderr publish 0.4.7 "$OUT" "$C"
  assert_status 1
  reanswer -o '::error::x' -- gh api
  RELEASE_SUPERSEDED=skip run --separate-stderr publish 0.4.7 "$OUT" "$C"
  assert_status 1
  [[ "$stderr" == *"not a commit SHA"* ]]
  [[ "$output" != *'::error::x'* ]]
}

@test "workflows: release.yml releases on push to main only when needed, after CI with the provenance check" {
  local rel="$REPO_ROOT/.github/workflows/release.yml" ci="$REPO_ROOT/.github/workflows/ci.yml"
  # triggers: push to main and by hand
  sed -n '/^on:/,/^permissions:/p' "$rel" | grep -qx '    branches: \[main\]'
  sed -n '/^on:/,/^permissions:/p' "$rel" | grep -qx '  workflow_dispatch:'
  # push runs ask release-needed.sh; checks and the release wait for its answer
  grep -qF 'release="$(.github/scripts/release-needed.sh)"' "$rel"
  [ "$(grep -c -- "if: needs.decide.outputs.release == 'yes'" "$rel")" -eq 2 ]
  grep -qx '    needs: \[decide, checks\]' "$rel"
  grep -qF "RELEASE_SUPERSEDED: \${{ github.event_name == 'push' && 'skip' || 'fail' }}" "$rel"
  # CI, which release.yml and checks.yml call, has the real provenance check of the template pin
  sed -n '/^  provenance-pin:/,/^  [a-z]/p' "$ci" | grep -qx '        run: .github/scripts/provenance-pin.sh'
  sed -n '/^  provenance-pin:/,/^  [a-z]/p' "$ci" | grep -qF 'GH_TOKEN: ${{ github.token }}'
  grep -qx '    uses: ./.github/workflows/ci.yml' "$REPO_ROOT/.github/workflows/checks.yml"
}
