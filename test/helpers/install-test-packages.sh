#!/usr/bin/env bash
# Install the pinned unit-test tools and their dependencies from a signed Ubuntu snapshot.
set -euo pipefail
shopt -s inherit_errexit

apt_tls=(-o Acquire::https::CaInfo=/tmp/archive-ca.pem -o Acquire::Retries=2)
if [[ "$1" == --download ]]; then
  shift
  # The regular mirror is usually faster. Both copies must match the signed snapshot's SHA-256.
  /usr/lib/apt/apt-helper "${apt_tls[@]}" download-file "$1" "$3" "$4" ||
    /usr/lib/apt/apt-helper "${apt_tls[@]}" download-file "$2" "$3" "$4"
  exit
fi

archive="$1"
mirror="$(awk '$1 == "URIs:" {print $2; exit}' /etc/apt/sources.list.d/ubuntu.sources)"
mirror="${mirror/http:/https:}"
[[ "$mirror" == https://* ]]
mirror="${mirror%/}"
dpkg-deb --extract /tmp/archive-ca.deb /tmp/archive-ca
cat /tmp/archive-ca/usr/share/ca-certificates/mozilla/*.crt >/tmp/archive-ca.pem
printf 'Types: deb\nURIs: %s\nSuites: noble noble-updates noble-security\nComponents: main\nSigned-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\nCheck-Valid-Until: no\n' \
  "$archive" >/etc/apt/sources.list.d/ubuntu.sources

packages=(--no-install-recommends -y
  ca-certificates=20261130ubuntu0.24.04.1
  git=1:2.43.0-1ubuntu7.5
  jq=1.7.1-3ubuntu0.24.04.3
  python3=3.12.3-0ubuntu2.1)

apt-get "${apt_tls[@]}" -o APT::Update::Error-Mode=any update
install -d -o _apt -g root -m 0700 -- /tmp/package-downloads

# Fetch independent archives in parallel. Each download is checked against the SHA-256 from APT's signed indexes.
apt-get -o Acquire::ForceHash=sha256 --print-uris install "${packages[@]}" >/tmp/package-uris
while read -r uri filename _ hash; do
  [[ "$uri" == "'$archive/pool/"*"'" ]] || continue
  [[ "$filename" =~ ^[[:alnum:]._%+~:-]+\.deb$ && "$hash" =~ ^SHA256:[[:xdigit:]]{64}$ ]] || exit 1
  url="${uri:1:-1}"
  printf '%s\0%s\0%s\0%s\0' "$mirror${url#"$archive"}" "$url" "/tmp/package-downloads/$filename" "$hash"
done </tmp/package-uris | xargs -0 -r -n 4 -P 8 bash "$0" --download

find /tmp/package-downloads -maxdepth 1 -type f -name '*.deb' -exec mv -t /var/cache/apt/archives -- {} +
DEBIAN_FRONTEND=noninteractive apt-get --no-download install "${packages[@]}"
rm -rf /var/lib/apt/lists/* /tmp/archive-ca /tmp/archive-ca.deb /tmp/archive-ca.pem /tmp/package-downloads /tmp/package-uris
