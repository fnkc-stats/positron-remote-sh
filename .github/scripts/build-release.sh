#!/usr/bin/env bash
# build-release.sh <version> <compat.json> <vsix> <out-dir>: the assets of one release, from the commit at HEAD of the
# repository this script lives in (release.yml; docs/spec.md «Release»):
#   fnkc-ctl-sh-server.tar.gz       the server bundle: server/ and container/ at the top level, as committed (exec
#                                   bits kept), with server/VERSION stamped to <version>; what server/install.sh installs
#   fnkc                            the executable bash client (client/fnkc), stamped to <version>
#   fnkcsh-projects.vsix            the extension, built by `npm run package` with its version set to <version>
#   fnkcsh-projects-compat.json     what the extension needs from every server: {"protocol": n, "capabilities": [...]}
#                                   (its PROTOCOL_VERSION and CAPABILITIES, compared with each server's `ping`)
#   <asset>.sha256, SHA256SUMS      checksums ("<hex>  <name>", as sha256sum writes them)
#   notes.md                        release notes (not an asset): whether the server bundle changed since the previous
#                                   release; the staged server must serve both clients before packaging
# The bundle is reproducible: sorted entries, owner 0, every mtime the commit's time, gzip without a name or time.
set -euo pipefail
shopt -s inherit_errexit
umask 022
export LC_ALL=C

source "$(dirname -- "${BASH_SOURCE[0]}")/release-common.sh"

# Check one real gateway reply from the staged server. The extension's compatibility file comes from its
# protocol module. For the CLI replay that reply through a local SSH stand-in so fnkc runs its own checks.
check_compatibility() {
  local server="$1" check_dir="$2" protocol server_protocol server_min missing doctor
  mkdir -p -- "$check_dir/keys" "$check_dir/bin"
  printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample releasecheck\n' >"$check_dir/keys/releasecheck.pub"
  jq -n --arg keys "$check_dir/keys" '{keysDir: $keys}' >"$check_dir/agent.json"
  SSH_ORIGINAL_COMMAND='fnkc-ctl agent ping' "$server" serve --user releasecheck \
    --agent-config "$check_dir/agent.json" </dev/null >"$check_dir/ping.json" ||
    die "the staged server failed to answer ping"
  jq -es --arg version "$version" '
    length == 1 and (.[0] | .ok == true and (.result |
      .version == $version and (.protocol | type == "number" and . == floor)
      and (.minProtocol | . == null or (type == "number" and . == floor))
      and (.capabilities | type == "array" and all(.[]; type == "string"))))' \
    -- "$check_dir/ping.json" >/dev/null || die "the staged server gave an invalid ping reply"

  protocol="$(jq -r .protocol -- "$check_dir/$COMPAT")"
  server_protocol="$(jq -r .result.protocol -- "$check_dir/ping.json")"
  server_min="$(jq -r '.result.minProtocol // .result.protocol' -- "$check_dir/ping.json")"
  jq -e --argjson protocol "$protocol" '.result |
    (.minProtocol // .protocol) <= $protocol and $protocol <= .protocol' \
    -- "$check_dir/ping.json" >/dev/null ||
    die "the extension speaks protocol $protocol, the server $server_min to $server_protocol"
  missing="$(jq -r --slurpfile ping "$check_dir/ping.json" \
    '.capabilities - $ping[0].result.capabilities | join(", ")' -- "$check_dir/$COMPAT")"
  [[ -z "$missing" ]] || die "the extension requires missing capabilities: $missing"

  # doctor expects a configured key path. It never uses the contents with this SSH stand-in.
  touch -- "$check_dir/client-key"
  jq -n --arg key "$check_dir/client-key" '{hosts: [{name: "staged-release", ssh: "release.invalid"}], sshKey: $key}' \
    >"$check_dir/client.json"
  cat >"$check_dir/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit
if [[ $# -eq 1 && "$1" == -V ]]; then
  printf 'local release compatibility check\n'
elif [[ "${*: -4}" == 'release.invalid fnkc-ctl agent ping' ]]; then
  cat -- "$FNKC_RELEASE_PING_REPLY"
else
  printf 'unexpected SSH invocation during the release compatibility check\n' >&2
  exit 1
fi
SSH
  chmod 0755 -- "$check_dir/bin/ssh"
  if ! doctor="$(PATH="$check_dir/bin:$PATH" FNKC_RELEASE_PING_REPLY="$check_dir/ping.json" \
    "$check_dir/$CLIENT" --config "$check_dir/client.json" doctor)"; then
    printf '%s\n' "$doctor" >&2
    die "the shipped fnkc cannot use the staged server"
  fi
}

(($# == 4)) || die "usage: build-release.sh <version> <compat.json> <vsix> <out-dir>"
version="$1" compat="$2" vsix="$3" out="$4"
[[ "$version" =~ $VERSION_RE ]] || die "version must be <major>.<minor>.<patch>"
[[ -f "$compat" && ! -L "$compat" ]] || die "no compatibility file: $compat"
[[ -f "$vsix" && ! -L "$vsix" && -s "$vsix" ]] || die "no extension package: $vsix"
is_zip "$vsix" || die "the extension package is not a zip file: $vsix"
compat="$(cd -P -- "$(dirname -- "$compat")" && pwd)/$(basename -- "$compat")"
vsix="$(cd -P -- "$(dirname -- "$vsix")" && pwd)/$(basename -- "$vsix")"
mkdir -p -- "$out"
out="$(cd -P -- "$out" && pwd)"
[[ -z "$(ls -A -- "$out")" ]] || die "the output directory is not empty: $out"

cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
commit="$(git rev-parse --verify 'HEAD^{commit}')"
mtime="$(git log -1 --format=%ct HEAD)"

# The compatibility file: an integer protocol and a list of unique capability names, nothing else
compat_ok "$compat" || die "the compatibility file must be {\"protocol\": <n>, \"capabilities\": [<unique names>]}"

# The tracked files of server/ and container/ at HEAD: regular files only, with names install.sh accepts
stage="$(mktemp -d)"
trap 'rm -rf -- "$stage"' EXIT
n=0
while IFS= read -r -d '' rec; do
  mode="${rec%% *}" path="${rec#*$'\t'}"
  [[ "$mode" == 100644 || "$mode" == 100755 ]] || die "not a regular file in the bundle (mode $mode): $(printf '%q' "$path")"
  [[ "$path" =~ $FILE_RE ]] || die "a file name server/install.sh refuses: $(printf '%q' "$path")"
  n=$((n + 1))
done < <(git ls-tree -r -z --full-tree HEAD -- server container)
((n)) || die "no server/ or container/ at HEAD"
for f in "${REQUIRED[@]}"; do
  git cat-file -e "HEAD:$f" 2>/dev/null || die "the bundle lacks $f"
done
git archive --format=tar HEAD -- server container | tar -x -C "$stage" -f -
printf '%s\n' "$version" >"$stage/server/VERSION"

# Stamp the committed development version before checking and hashing the client.
check_dir="$stage/check"
mkdir -- "$check_dir"
jq -cS . -- "$compat" >"$check_dir/$COMPAT"
[[ "$(git ls-tree --full-tree HEAD -- client/fnkc | cut -d' ' -f1)" == 100755 ]] || die "client/fnkc is not an executable file at HEAD"
git cat-file blob HEAD:client/fnkc | awk -v version="$version" '
  /^FNKC_VERSION="dev"([[:blank:]]|$)/ { sub(/"dev"/, "\"" version "\""); stamps++ }
  { print }
  END { if (stamps != 1) exit 1 }
' >"$check_dir/$CLIENT" || die "client/fnkc must have exactly one development version stamp at HEAD"
chmod 0755 -- "$check_dir/$CLIENT"
check_compatibility "$stage/server/fnkc-ctl" "$check_dir"

tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$mtime" --mode=go-w --format=gnu \
  -C "$stage" -cf - -- server container | gzip -n -9 >"$out/$BUNDLE"
mv -- "$check_dir/$CLIENT" "$check_dir/$COMPAT" "$out/"
cp -- "$vsix" "$out/$VSIX"

assets=("${ASSETS[@]}")
(
  cd -- "$out"
  for a in "${assets[@]}"; do sha256sum -- "$a" >"$a.sha256"; done
  sha256sum -- "${assets[@]}" >SHA256SUMS
)

# Release notes. The previous release is the newest tag of this name scheme below HEAD.
prev=''
mapfile -t tags < <(git tag --list "${TAG_PREFIX}*" --merged HEAD --sort=-v:refname)
for t in "${tags[@]}"; do
  if [[ "$t" =~ ^${TAG_PREFIX}[0-9]+\.[0-9]+\.[0-9]+$ && "$t" != "$TAG_PREFIX$version" ]]; then
    prev="$t"
    break
  fi
done
if [[ -z "$prev" ]]; then
  changed="yes (first release)"
elif git diff --quiet "$prev" HEAD -- server container; then
  changed="no (same as $prev)"
else
  changed="yes (since $prev)"
fi

protocol="$(jq -r .protocol -- "$out/$COMPAT")"

{
  printf 'FNKC Projects SH %s, commit %s.\n\n' "$version" "${commit:0:12}"
  printf -- '- Server bundle (`%s`: server/, container/) changed: %s\n' "$BUNDLE" "$changed"
  printf -- '- The extension needs protocol %s and capabilities: %s (`%s`)\n' "$protocol" \
    "$(jq -r '.capabilities | join(", ")' -- "$out/$COMPAT")" "$COMPAT"
  printf -- '- The staged server serves this extension and fnkc: yes (checked with ping).\n\n'
  printf 'Upgrade servers first, then clients: the extension offers this release only once every configured server\n'
  printf 'answers with the protocol and capabilities above.\n\n'
  printf 'Check a download: `sha256sum -c SHA256SUMS` and `gh attestation verify <file> --repo <this repository>`.\n'
} >"$out/notes.md"

printf 'Built release %s from %s in %s\n' "$version" "${commit:0:12}" "$out"
