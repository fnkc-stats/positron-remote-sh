#!/usr/bin/env bash
# build-release.sh <version> <compat.json> <vsix> <out-dir>: the assets of one release, from the commit at HEAD of the
# repository this script lives in (release.yml; docs/spec.md «Release»):
#   fnkc-ctl-sh-server.tar.gz       the server bundle: server/ and container/ at the top level, as committed (exec
#                                   bits kept), with server/VERSION stamped to <version>; what server/install.sh installs
#   fnkc                            the bash client (client/fnkc)
#   fnkcsh-projects.vsix            the extension, built by `npm run package` with its version set to <version>
#   fnkcsh-projects-compat.json     what the extension needs from every server: {"protocol": n, "capabilities": [...]}
#                                   (its PROTOCOL_VERSION and CAPABILITIES, compared with each server's `ping`)
#   <asset>.sha256, SHA256SUMS      checksums ("<hex>  <name>", as sha256sum writes them)
#   notes.md                        release notes (not an asset): whether the server bundle changed since the previous
#                                   release and whether this release's server serves this release's extension
# The bundle is reproducible: sorted entries, owner 0, every mtime the commit's time, gzip without a name or time.
set -euo pipefail
shopt -s inherit_errexit
umask 022
export LC_ALL=C

source "$(dirname -- "${BASH_SOURCE[0]}")/release-common.sh"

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
jq -cS . -- "$compat" >"$out/$COMPAT"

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
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$mtime" --mode=go-w --format=gnu \
  -C "$stage" -cf - -- server container | gzip -n -9 >"$out/$BUNDLE"

# The client: as committed, executable
[[ "$(git ls-tree --full-tree HEAD -- client/fnkc | cut -d' ' -f1)" == 100755 ]] || die "client/fnkc is not an executable file at HEAD"
git cat-file blob HEAD:client/fnkc >"$out/$CLIENT"
chmod 0755 -- "$out/$CLIENT"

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

# Does this release's server serve this release's extension? The same rule as the extension's serves(): protocol in
# the server's range and every required capability declared by a request file (what ping advertises).
server_protocol="$(git cat-file blob HEAD:server/requests/ping.sh | sed -n 's/^FNKC_PROTOCOL=\([0-9]\{1,3\}\)$/\1/p')"
server_min="$(git cat-file blob HEAD:server/requests/ping.sh | sed -n 's/^FNKC_MIN_PROTOCOL=\([0-9]\{1,3\}\)$/\1/p')"
[[ "$server_protocol" =~ ^[0-9]+$ && "$server_min" =~ ^[0-9]+$ ]] || die "server/requests/ping.sh: no FNKC_PROTOCOL or FNKC_MIN_PROTOCOL"
rc=0
lines="$(git grep -h -E '^# fnkc-capabilities:( [a-z0-9-]+)+$' HEAD -- 'server/requests/*.sh')" || rc=$?
((rc <= 1)) || die "git grep failed ($rc)"
declared="$(printf '%s\n' "$lines" | sed 's/^# fnkc-capabilities://' | tr ' ' '\n' | sed '/^$/d' | sort -u)"
protocol="$(jq -r .protocol -- "$out/$COMPAT")"
missing="$(jq -r --arg have "$declared" '.capabilities - ($have | split("\n")) | join(", ")' -- "$out/$COMPAT")"
if ((protocol < server_min || protocol > server_protocol)); then
  serves="no: the extension speaks protocol $protocol, the server $server_min to $server_protocol"
elif [[ -n "$missing" ]]; then
  serves="no: the server does not declare $missing yet (the extension refuses such hosts)"
else
  serves=yes
fi

{
  printf 'FNKC Projects SH %s, commit %s.\n\n' "$version" "${commit:0:12}"
  printf -- '- Server bundle (`%s`: server/, container/) changed: %s\n' "$BUNDLE" "$changed"
  printf -- '- The extension needs protocol %s and capabilities: %s (`%s`)\n' "$protocol" \
    "$(jq -r '.capabilities | join(", ")' -- "$out/$COMPAT")" "$COMPAT"
  printf -- '- The server in this release serves this extension: %s\n\n' "$serves"
  printf 'Upgrade servers first, then clients: the extension offers this release only once every configured server\n'
  printf 'answers with the protocol and capabilities above.\n\n'
  printf 'Check a download: `sha256sum -c SHA256SUMS` and `gh attestation verify <file> --repo <this repository>`.\n'
} >"$out/notes.md"

printf 'Built release %s from %s in %s\n' "$version" "${commit:0:12}" "$out"
