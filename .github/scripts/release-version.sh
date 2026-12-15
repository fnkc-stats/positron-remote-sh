#!/usr/bin/env bash
# release-version.sh <package.json>: print the release version, <major>.<minor> of the extension's package.json
# version and as the patch 1 + the highest published release tag <TAG_PREFIX><major>.<minor>.<patch> in the current
# git repository (0 when there is none), so releases count up without gaps (release.yml, in the job that builds,
# after a checkout with all tags; docs/spec.md «Release»). Tags of other major.minor versions and tags that are not
# exactly a release version (pre-release suffixes, leading zeros) do not count; a draft release has no tag yet, so
# the next run takes its number again and publish-release.sh completes that draft. Two runs never take the same
# number: release.yml runs one at a time, and a push run whose commit is no longer main publishes nothing.
# Fails, before anything is built, on a package version or tag that does not make a valid release version.
set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C

source "$(dirname -- "${BASH_SOURCE[0]}")/release-common.sh"

[ $# -eq 1 ] || die "usage: release-version.sh <package.json>"
pkg="$1"
base="$(jq -r '.version | if type == "string" then . else "" end' -- "$pkg")" || die "cannot read the version in $pkg"
# Major and minor are captured here: any later [[ =~ ]] replaces BASH_REMATCH
[[ "$base" =~ $VERSION_RE ]] || die "bad version in $pkg: $base"
major="${BASH_REMATCH[1]}"
minor="${BASH_REMATCH[2]}"
tags="$(git tag --list -- "$TAG_PREFIX$major.$minor.*")" || die "cannot list the release tags"
# major and minor are digits only (VERSION_RE), so they are safe inside the pattern
tag_re="^${TAG_PREFIX}${major}\.${minor}\.(0|[1-9][0-9]{0,8})$"
patch=0
while IFS= read -r t; do
  [[ "$t" =~ $tag_re ]] || continue
  n="${BASH_REMATCH[1]}"
  if ((n + 1 > patch)); then patch=$((n + 1)); fi
done <<<"$tags"
version="$major.$minor.$patch"
[[ "$version" =~ $VERSION_RE ]] || die "bad release version: $version"
printf '%s\n' "$version"
