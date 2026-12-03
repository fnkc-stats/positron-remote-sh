#!/usr/bin/env bash
# verify-release.sh <version> <dir> [--attest <owner/repo>]: checks the assets of release <version> in <dir>, as built
# (release.yml, before publishing), as downloaded back from the draft release, and weekly for the latest release
# (checks.yml):
#   - the directory holds exactly the assets, their .sha256 files and SHA256SUMS (notes.md may be there too)
#   - SHA256SUMS lists exactly the assets and matches them; each .sha256 names its asset and matches it
#   - the compatibility file has the expected shape; the .vsix is a zip file; fnkc --version reports <version>
#   - the server bundle holds only directories and regular files under server/ and container/ with names
#     server/install.sh accepts, the files install.sh needs, and server/VERSION is <version>
#   - with --attest: every asset has a build provenance attestation from this repository's release workflow on main
#     (gh attestation verify); without --attest, pass local builds or downloads already compared with the build
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C
source "$(dirname -- "${BASH_SOURCE[0]}")/release-common.sh"

usage="usage: verify-release.sh <version> <dir> [--attest <owner/repo>]"
(($# == 2 || $# == 4)) || die "$usage"
version="$1" dir="$2" repo=''
if (($# == 4)); then
  [[ "$3" == --attest ]] || die "$usage"
  repo="$4"
  [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$ ]] || die "bad repository: $repo"
fi
[[ "$version" =~ $VERSION_RE ]] || die "version must be <major>.<minor>.<patch>"
[[ -d "$dir" && ! -L "$dir" ]] || die "no directory: $dir"
cd -P -- "$dir"

# Exactly the expected files, all regular
want=(SHA256SUMS)
for a in "${ASSETS[@]}"; do want+=("$a" "$a.sha256"); done
shopt -s nullglob dotglob
for f in *; do
  ok=0
  for a in "${want[@]}" notes.md; do [[ "$f" != "$a" ]] || ok=1; done
  ((ok)) || die "unexpected file in the release: $(printf '%q' "$f")"
done
shopt -u nullglob dotglob
for f in "${want[@]}"; do
  [[ -f "$f" && ! -L "$f" ]] || die "missing from the release: $f"
done

# Checksums: SHA256SUMS lists exactly the assets, in their order, and every line matches
expected="$(sha256sum -- "${ASSETS[@]}")"
[[ "$(cat SHA256SUMS)" == "$expected" ]] || die "SHA256SUMS does not match the assets"
for a in "${ASSETS[@]}"; do
  [[ "$(cat -- "$a.sha256")" == "$(sha256sum -- "$a")" ]] || die "$a.sha256 does not match $a"
done

compat_ok "$COMPAT" || die "$COMPAT does not have the expected shape"
is_zip "$VSIX" || die "$VSIX is not a zip file"

# The server bundle: entry types and names first (tar -tv), then the contents install.sh needs
listing="$(tar -tvzf "$BUNDLE")" || die "$BUNDLE is not a readable tar.gz"
while IFS= read -r line; do
  case "${line:0:1}" in
    - | d) ;;
    *) die "$BUNDLE holds something other than files and directories: $line" ;;
  esac
done <<<"$listing"
names="$(tar -tzf "$BUNDLE")"
while IFS= read -r name; do
  name="${name%/}"
  [[ "$name" == server || "$name" == container || "$name" =~ $FILE_RE ]] ||
    die "$BUNDLE holds a name install.sh refuses: $(printf '%q' "$name")"
done <<<"$names"
for f in "${REQUIRED[@]}"; do
  grep -qxF -- "$f" <<<"$names" || die "$BUNDLE lacks $f"
done
stamped="$(tar -xOzf "$BUNDLE" server/VERSION)"
[[ "$stamped" == "$version" ]] || die "$BUNDLE: server/VERSION is $(printf '%q' "$stamped"), not $version"

if [[ -n "$repo" ]]; then
  for a in "${ASSETS[@]}"; do
    gh attestation verify "$a" --repo "$repo" --signer-workflow "$repo/$SIGNER_WORKFLOW" \
      --source-ref refs/heads/main >/dev/null || die "$a: no valid attestation from $repo/$SIGNER_WORKFLOW on main"
  done
fi
# Downloads may lack the executable bit. On the download path, the caller has compared the bytes with the
# local build or the attestation check above has verified their provenance.
if ! reported="$(bash -- "./$CLIENT" --version)" || [[ "$reported" != "fnkc $version" ]]; then
  die "$CLIENT --version did not report fnkc $version"
fi

printf 'Release %s verified%s\n' "$version" "${repo:+ (with attestations)}"
