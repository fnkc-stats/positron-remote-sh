#!/usr/bin/env bash
# publish-release.sh <version> <dir> <commit>: publishes the assets build-release.sh wrote to <dir> as the GitHub
# release fnkcsh-projects-v<version> of $GH_REPO at <commit> (release.yml; gh with $GH_TOKEN).
#   1. Only the newest commit of main is released: if main has moved on, nothing is published (run it again). With
#      RELEASE_SUPERSEDED=skip (release.yml on a push to main) that ends the run successfully with a notice instead:
#      the push that moved main starts its own run, which releases what this one did not (release-needed.sh).
#   2. The release is made as a draft (invisible to the extension's updates and to releases/latest), gets every
#      asset, is downloaded back and checked against the build (same bytes, verify-release.sh); a failed step is
#      retried. A draft left by an earlier failed run of the same version is reused; a published one is never touched.
#   3. Then it is published. It becomes "latest" (what the extension's updates read) only if it is newer than the
#      current latest release, so a late or repeated run never replaces a newer release.
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C
here="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$here/release-common.sh"

(($# == 3)) || die "usage: publish-release.sh <version> <dir> <commit>"
version="$1" dir="$2" commit="$3"
[[ "$version" =~ $VERSION_RE ]] || die "version must be <major>.<minor>.<patch>"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "commit must be a full SHA-1"
[[ "${GH_REPO:-}" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$ ]] || die "GH_REPO must be <owner>/<repo>"
dir="$(cd -P -- "$dir" && pwd)"
tag="$TAG_PREFIX$version"
attempts="${RELEASE_ATTEMPTS:-3}" delay="${RELEASE_RETRY_DELAY:-20}"
[[ "$attempts" =~ ^[1-9]$ && "$delay" =~ ^[0-9]{1,3}$ ]] || die "bad RELEASE_ATTEMPTS or RELEASE_RETRY_DELAY"

"$here/verify-release.sh" "$version" "$dir" >/dev/null
[[ -f "$dir/notes.md" ]] || die "no notes.md in $dir"
files=()
for a in "${ASSETS[@]}"; do files+=("$dir/$a" "$dir/$a.sha256"); done
files+=("$dir/SHA256SUMS")

head="$(gh api "repos/$GH_REPO/commits/main" --jq .sha)" || die "cannot read the head of main"
[[ "$head" =~ ^[0-9a-f]{40}$ ]] || die "the head of main is not a commit SHA"
if [[ "$head" != "$commit" ]]; then
  if [[ "${RELEASE_SUPERSEDED:-}" == skip ]]; then
    printf '::notice::main has moved on to %s: %s (%s) is not published; the run for main releases it\n' \
      "${head:0:12}" "$version" "${commit:0:12}"
    exit 0
  fi
  die "main has moved on to ${head:0:12}: $version (${commit:0:12}) is not published; run the release again"
fi

# state: draft, published or none
err="$(mktemp)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$err" "$tmp"' EXIT
if draft="$(gh release view "$tag" --json isDraft --jq .isDraft 2>"$err")"; then
  case "$draft" in
    true) state=draft ;;
    false) die "$tag is already published" ;;
    *) die "unexpected answer about $tag: $draft" ;;
  esac
elif grep -q 'release not found' -- "$err"; then
  state=none
else
  cat -- "$err" >&2
  die "cannot read the release $tag"
fi

# upload_and_check: the draft holds exactly the built files
upload_and_check() {
  if [[ "$state" == none ]]; then
    gh release create "$tag" --draft --target "$commit" --title "FNKC Projects SH $version" \
      --notes-file "$dir/notes.md" -- "${files[@]}" >/dev/null || return 1
    state=draft
  else
    gh release edit "$tag" --target "$commit" --notes-file "$dir/notes.md" >/dev/null || return 1
    gh release upload "$tag" --clobber -- "${files[@]}" >/dev/null || return 1
  fi
  rm -rf -- "$tmp/back" && mkdir -- "$tmp/back" || return 1
  gh release download "$tag" --dir "$tmp/back" || return 1
  # Match the local build before verify-release.sh runs the downloaded client's version command.
  local f
  for f in "${files[@]}"; do
    cmp -s -- "$f" "$tmp/back/${f##*/}" || {
      printf 'the downloaded %s differs from the build\n' "${f##*/}" >&2
      return 1
    }
  done
  "$here/verify-release.sh" "$version" "$tmp/back" >/dev/null || return 1
}

n=1
until upload_and_check; do
  ((n < attempts)) || die "the draft $tag could not be completed; run the workflow again to finish it"
  printf 'Attempt %d of %d failed; retrying in %ds\n' "$n" "$attempts" "$delay" >&2
  sleep "$delay"
  n=$((n + 1))
done

# Latest only if newer than the current latest release (none yet, or another tag scheme: this one)
latest=true
if current="$(gh release view --json tagName --jq .tagName 2>"$err")"; then
  if [[ "$current" =~ ^${TAG_PREFIX}([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
    newest="$(printf '%s\n%s\n' "${BASH_REMATCH[1]}" "$version" | sort -V | tail -n 1)"
    [[ "$newest" == "$version" && "${BASH_REMATCH[1]}" != "$version" ]] || latest=false
  fi
elif ! grep -q 'release not found' -- "$err"; then
  cat -- "$err" >&2
  die "cannot read the latest release"
fi

gh release edit "$tag" --draft=false --latest="$latest" >/dev/null || die "publishing $tag failed; run the workflow again"
printf 'Published %s (%s)%s\n' "$tag" "${commit:0:12}" "$([[ "$latest" == true ]] && echo ', now the latest release')"
