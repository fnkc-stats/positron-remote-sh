#!/usr/bin/env bats
# shellcheck disable=SC2154 # stderr is set by bats' run --separate-stderr
# .github/scripts/provenance-pin.sh (ci.yml provenance-pin) with the fake docker and gh: the order of the steps (the
# host container leaves the network before the check), what is passed where, and that every failure surfaces.

bats_require_minimum_version 1.5.0

setup() {
  [[ "$(uname -s)" == Linux ]] || skip "provenance-pin.sh is Linux only"
  load '../helpers/common'
  setup_fakes
  # shellcheck source=test/helpers/versions.bash
  source "$REPO_ROOT/test/helpers/versions.bash"
  CID=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
  export CID GH_TOKEN=secret-token-value
  fake_reply -o '{"mediaType":"application/vnd.dev.sigstore.trustedroot+json;version=0.1","tlogs":[{"baseUrl":"x"}]}' \
    -- gh attestation trusted-root
  fake_reply -o '{"provenanceBundle":"{\"mediaType\":\"b\"}\n","provenanceSubject":"e30="}' -- docker run --rm
  fake_reply -o "$CID" -- docker run -d
  fake_reply -- docker exec
  fake_reply -- docker network disconnect
  fake_reply -- docker cp
  fake_reply -- docker rm
}

pin() { bash "$REPO_ROOT/.github/scripts/provenance-pin.sh" "$@"; }
# line_of <regex>: the first call-log line number matching it
line_of() { fake_calls | grep -n -E -- "$1" | head -n 1 | cut -d: -f1; }

@test "provenance-pin: proof from the extension's code, then the host's check offline, then cleanup" {
  run --separate-stderr pin
  assert_status 0
  [[ "$output" == *"$TEMPLATE_POSITRON_IMAGE, signed by fnkc-stats/positron-remote/.github/workflows/positron.yml"* ]]
  [[ "$output" == *"verified offline as on a host"* ]]
  # the proof: the Node container, GH_TOKEN passed by name only, the repository read-only
  assert_called docker run --rm --memory 1g -e GH_TOKEN -v "$REPO_ROOT:/work:ro" -- "$TEST_NODE_IMAGE" \
    node --disable-warning=ExperimentalWarning /work/.github/scripts/provenance-proof.mts fnkc-stats/positron-remote \
    "$TEMPLATE_POSITRON_IMAGE"
  [[ -z "$(grep -F secret-token-value -- "$FAKE_DIR/calls.log" || true)" ]]
  assert_called docker network disconnect -- bridge "$CID"
  # off the network before gh, the server and the proof go in, and before the check runs
  local off check
  off="$(line_of '^docker network disconnect')"
  check="$(line_of '^docker exec -e FNKC_LIB=/srv/server/lib')"
  [[ -n "$check" && "$off" -lt "$(line_of '^docker cp')" && "$off" -lt "$check" ]]
  fake_calls | sed -n "${check}p" | grep -qF -- "provenance-pin $TEMPLATE_POSITRON_IMAGE"
  [[ "$(line_of '^docker rm -f -- '"$CID")" -gt "$check" ]]
}

@test "provenance-pin: another signing repository; a bad one is refused before anything runs" {
  run --separate-stderr pin team/fork
  assert_status 0
  assert_output_contains 'signed by team/fork/.github/workflows/positron.yml'
  fake_calls docker | grep -q -- '/work/.github/scripts/provenance-proof.mts team/fork '

  : >"$FAKE_DIR/calls.log"
  run --separate-stderr pin 'team/fork;rm'
  assert_status 1
  [[ "$stderr" == *"not <owner>/<repo>"* ]]
  [[ ! -s "$FAKE_DIR/calls.log" ]]
}

@test "provenance-pin: no trust root stops before the proof" {
  fake_reply -s 1 -e 'HTTP 503' -- gh attestation trusted-root
  run --separate-stderr pin
  assert_status 1
  [[ "$stderr" == *"cannot get the Sigstore trust root"* ]]
  [[ -z "$(fake_calls docker)" ]]
}

@test "provenance-pin: no proof (not published or not attested) surfaces and starts no host container" {
  fake_reply -s 1 -e 'provenance-proof: no attestation for the image' -- docker run --rm
  run --separate-stderr pin
  assert_status 1
  [[ "$stderr" == *"provenance-proof: no attestation for the image"* ]]
  [[ "$stderr" == *"no provenance proof for $TEMPLATE_POSITRON_IMAGE"* ]]
  [[ -z "$(fake_calls docker | grep -- 'run -d')" ]]

  rm -rf -- "$(fake_dir docker run --rm)"
  fake_reply -o '{"provenanceBundle":""}' -- docker run --rm
  run --separate-stderr pin
  assert_status 1
  [[ "$stderr" == *"is not a bundle and a manifest"* ]]
}

@test "provenance-pin: a refusal by the host's check surfaces, and the container is removed" {
  fake_reply -s 1 -e "image provenance verification failed for $TEMPLATE_POSITRON_IMAGE: no matching attestations" \
    -- docker exec -e
  run --separate-stderr pin
  assert_status 1
  [[ "$stderr" == *"no matching attestations"* ]]
  [[ "$stderr" == *"did not pass the hosts' provenance verification"* ]]
  assert_called docker rm -f -- "$CID"
}

@test "provenance-pin: a host container that cannot leave the network is never used for the check" {
  fake_reply -s 1 -e 'network bridge not found' -- docker network disconnect
  run --separate-stderr pin
  assert_status 1
  [[ "$stderr" == *"cannot take the host container off the network"* ]]
  [[ -z "$(fake_calls docker | grep -- 'exec -e')" ]]
  assert_called docker rm -f -- "$CID"

  fake_reply -s 0 -o 'not-an-id' -- docker run -d
  fake_reply -s 0 -- docker network disconnect
  run --separate-stderr pin
  assert_status 1
  [[ "$stderr" == *"unexpected container ID"* ]]
}
