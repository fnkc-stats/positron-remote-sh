#!/usr/bin/env bash
# provenance-pin.sh [<owner>/<repo>]: real image provenance of the template pin's published Positron build
# (TEMPLATE_POSITRON_IMAGE in test/helpers/versions.bash, the image Open starts), checked as a host checks it
# (ported from positron-remote's ctl/test/provenance-pin.sh, run by its ctl-checks.yml before every release):
#   1. the trust root as hosts get it: server/refresh-trust-root.sh (gh attestation trusted-root, then its checks);
#   2. the client's proof as the extension makes it: provenanceProof (extension/src/client/provenance.ts: attestations
#      from the GitHub API, the top manifest from the registry), in a Node container (provenance-proof.mts);
#   3. the host's check: server/lib/provenance.sh provenance_verify with requireProvenance, in an Ubuntu container
#      with no network (only jq is installed first), with this runner's gh binary, as on a host.
# Everything else tests provenance with a fake gh or with it off, and enrolled hosts require it, so a pin whose
# Positron build is not attested, or a change that breaks real verification, fails here (ci.yml, so also release.yml
# and checks.yml). <owner>/<repo> is the repository whose .github/workflows/positron.yml must have signed the image
# (hosts' provenanceRepository; default fnkc-stats/positron-remote). Needs Docker, gh, jq and network access; Linux
# only (the runner's gh runs inside a Linux container). GH_TOKEN avoids GitHub's anonymous API rate limit.
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C

REPO="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=test/helpers/versions.bash
source "$REPO/test/helpers/versions.bash"

die() {
  printf 'provenance-pin: %s\n' "$*" >&2
  exit 1
}

(($# <= 1)) || die "usage: provenance-pin.sh [<owner>/<repo>]"
repository="${1:-fnkc-stats/positron-remote}"
[[ "$repository" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$ ]] || die "not <owner>/<repo>: $repository"
image="$TEMPLATE_POSITRON_IMAGE"
[[ "$image" =~ ^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$ ]] || die "the pin is not repository@sha256:<hex>: $image"
[[ "$(uname -s)" == Linux ]] || die "Linux only (gh runs inside a Linux container); CI runs it"
for tool in docker gh jq; do command -v -- "$tool" >/dev/null || die "$tool is required"; done
gh_bin="$(command -v -- gh)"

work='' cid=''
cleanup() {
  [[ -z "$cid" ]] || docker rm -f -- "$cid" >/dev/null 2>&1 || true
  [[ -z "$work" ]] || rm -rf -- "$work"
}
trap cleanup EXIT
work="$(mktemp -d)"
mkdir -- "$work/check"

echo "provenance-pin: $image, signed by $repository/.github/workflows/positron.yml on refs/heads/main"

# 1. The trust root
bash "$REPO/server/refresh-trust-root.sh" "$work/check/trusted-root.jsonl" >/dev/null ||
  die "cannot get the Sigstore trust root (gh attestation trusted-root)"

# 2. The client's proof: {provenanceBundle, provenanceSubject}, as the StartRequest carries it
if ! docker run --rm --memory 1g -e GH_TOKEN -v "$REPO:/work:ro" -- "$TEST_NODE_IMAGE" \
  node --disable-warning=ExperimentalWarning /work/.github/scripts/provenance-proof.mts "$repository" "$image" \
  >"$work/check/request.json"; then
  die "no provenance proof for $image: is it published and attested by $repository?"
fi
jq -e '(.provenanceBundle | type == "string" and length > 0) and (.provenanceSubject | type == "string" and length > 0)' \
  -- "$work/check/request.json" >/dev/null || die "the proof for $image is not a bundle and a manifest"
jq -n --arg repo "$repository" '{requireProvenance: true, provenanceRepository: $repo,
  trustedRootFile: "/check/trusted-root.jsonl", verifiedDir: "/check/verified"}' >"$work/check/agent.json"

# 3. The host's check, offline. Its program is fixed text; the image and the files are its arguments.
cid="$(docker run -d --memory 512m -- "$TEST_UBUNTU_IMAGE" sleep infinity)" || die "cannot start the host container"
[[ "$cid" =~ ^[0-9a-f]{64}$ ]] || die "unexpected container ID from docker run: $cid"
docker exec -- "$cid" sh -c 'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  --no-install-recommends jq >/dev/null' || die "cannot install jq in the host container"
docker network disconnect -- bridge "$cid" || die "cannot take the host container off the network"
docker cp -- "$gh_bin" "$cid:/usr/local/bin/gh" || die "cannot copy gh into the host container"
docker cp -- "$REPO/server" "$cid:/srv/server" || die "cannot copy the server into the host container"
docker cp -- "$work/check" "$cid:/check" || die "cannot copy the proof into the host container"
# shellcheck disable=SC2016 # the program runs in the container, with its own arguments
if ! docker exec -e FNKC_LIB=/srv/server/lib -- "$cid" bash -c '
  set -euo pipefail
  shopt -s inherit_errexit
  [[ -z "$(tail -n +2 /proc/net/route)" ]] || { echo "the host container still has a network route" >&2; exit 1; }
  source "$FNKC_LIB/config.sh"
  config_require /check/agent.json /root
  source "$FNKC_LIB/provenance.sh"
  provenance_verify "$1" /check/request.json
  [[ "$PROVENANCE_OK" == true ]] || { printf "%s\n" "${PROVENANCE_ERROR:-not verified}" >&2; exit 1; }
  [[ -f "/check/verified/${1##*@sha256:}" ]] || { echo "verified, but no verifiedDir mark" >&2; exit 1; }
' provenance-pin "$image"; then
  die "$image did not pass the hosts' provenance verification"
fi
echo "provenance-pin: verified offline as on a host"
