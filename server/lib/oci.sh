# shellcheck shell=bash disable=SC2034 # OCI_* are read by the callers
# oci.sh: image manifests as registries serve them (OCI and Docker v2 formats), checked before an upload reaches
# Docker (docs/spec.md «install-image stream»; ported from positron-remote src/oci.ts).
#
#   source "$FNKC_LIB/oci.sh"
#
#   oci_kind <file>                  OCI_KIND: index or manifest (isIndex)
#   oci_platform <file> <x64|arm64>  OCI_DIGEST, OCI_SIZE: the linux/<arch> manifest an index lists (platformManifest)
#   oci_manifest <file>              a single-architecture manifest (imageManifest, uploadBlobs):
#                                      OCI_CONFIG    the config's digest
#                                      OCI_BLOBS     distinct blobs in the order they are sent, config first, each
#                                                    "<digest> <size> <config|tar|gzip>"
#                                      OCI_LAYERS    the layers in manifest order (a layer may repeat), each
#                                                    "<digest> <tar|gzip>"
#                                      OCI_TOTAL     the bytes of all distinct blobs
#   oci_config_arch <file>           OCI_ARCH: the architecture the config declares (configArchitecture)
#
# Each sets OCI_ERROR to why the document is refused (empty when it is accepted) and returns 0; the caller answers
# image-rejected. Every digest that comes out matches sha256:<64 hex> and every size is a whole number of bytes, so
# both can name files. Text from the document in a message is cut to printable ASCII and 100 characters.

[[ -n "${FNKC_OCI_LOADED:-}" ]] && return 0
FNKC_OCI_LOADED=1

# Largest manifest, index or config accepted (real ones are a few KB); largest image, all blobs together.
readonly OCI_MAX_MANIFEST=$((4 * 1024 ** 2))
readonly OCI_MAX_IMAGE=$((32 * 1024 ** 3))
# Layers the manifest may list: at most this many.
readonly OCI_MAX_LAYERS=256

OCI_ERROR='' OCI_KIND='' OCI_DIGEST='' OCI_SIZE='' OCI_CONFIG='' OCI_TOTAL='' OCI_ARCH=''
declare -a OCI_BLOBS=() OCI_LAYERS=()

# Shared definitions: the media types, a descriptor check, and the document as an object.
# shellcheck disable=SC2016 # a jq program, not shell
readonly OCI_JQ='
  def index_types: ["application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json"];
  def manifest_types: ["application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json"];
  # Layers docker load unpacks everywhere: plain or gzip-compressed tar.
  def layer_types: ["application/vnd.oci.image.layer.v1.tar", "application/vnd.oci.image.layer.v1.tar+gzip",
    "application/vnd.docker.image.rootfs.diff.tar.gzip"];
  def shown: tostring | gsub("[^ -~]"; "?") | .[0:100];
  def object: if type == "object" then . else error("image: manifest is not a JSON object") end;
  def descriptor($what):
    if type == "object" and (.mediaType | type) == "string" and (.digest | type) == "string"
      and (.digest | test("\\Asha256:[0-9a-f]{64}\\z")) and (.size | type) == "number" and .size >= 0
      and .size == (.size | floor) and .size <= 9007199254740991
    then {mediaType, digest, size} else error("image: invalid \($what) descriptor") end;'

# _oci_run <program> <file> [jq options...]: OCI_OUT, the program's lines; OCI_ERROR when it raised an error or the
# file is not one JSON document.
_oci_run() {
  local program="$1" file="$2" out
  shift 2
  OCI_ERROR='' OCI_OUT=''
  if ! out="$(jq -r "$@" "$OCI_JQ"' try ('"$program"') catch ("E " + (. | tostring | gsub("[^ -~]"; "?") | .[0:300]))' \
    <"$file" 2>/dev/null)"; then
    OCI_ERROR='image: manifest is not a JSON object'
    return 0
  fi
  if [[ "$out" == 'E '* ]]; then
    OCI_ERROR="${out#E }"
    OCI_ERROR="${OCI_ERROR%%$'\n'*}"
    return 0
  fi
  OCI_OUT="$out"
}

oci_kind() {
  OCI_KIND=''
  # shellcheck disable=SC2016 # a jq program, not shell
  _oci_run 'object | if (.mediaType as $t | index_types | index([$t]))
      or (has("mediaType") | not) and (.manifests | type) == "array" then "index" else "manifest" end' "$1"
  [[ -n "$OCI_ERROR" ]] || OCI_KIND="$OCI_OUT"
}

oci_platform() {
  local want
  OCI_DIGEST='' OCI_SIZE=''
  case "${2-}" in
    x64) want=amd64 ;;
    arm64) want=arm64 ;;
    *) die "oci_platform: arch must be x64 or arm64" ;;
  esac
  # Attestations (platform unknown/unknown) are skipped; an arm64 manifest may say variant v8 or nothing.
  # shellcheck disable=SC2016 # a jq program, not shell
  _oci_run 'object | if (.manifests | type) != "array" then error("image: index lists no manifests") else . end
    | [.manifests[] | . as $m | ((.platform | objects) // {}) as $p
       | select($p.os == "linux" and $p.architecture == $want)
       | select($want != "arm64" or ($p.variant // "") == "" or $p.variant == "v8")]
    | if length == 0 then error("image has no linux/\($want) version") else .[0] end
    | descriptor("platform manifest")
    | if (.mediaType as $t | manifest_types | index([$t]) | not)
      then error("image: unsupported manifest type \(.mediaType | shown)") else . end
    | "\(.digest) \(.size)"' "$1" --arg want "$want"
  [[ -z "$OCI_ERROR" ]] || return 0
  read -r OCI_DIGEST OCI_SIZE <<<"$OCI_OUT"
}

oci_manifest() {
  local line kind digest size
  OCI_CONFIG='' OCI_TOTAL='' OCI_BLOBS=() OCI_LAYERS=()
  # shellcheck disable=SC2016 # a jq program, not shell
  _oci_run 'object
    | if has("mediaType") and (.mediaType as $t | manifest_types | index([$t]) | not)
      then error("image: unsupported manifest type \(.mediaType | shown)") else . end
    | (.config | descriptor("config")) as $config
    | if (.layers | type) != "array" or (.layers | length) == 0 or (.layers | length) > $max_layers
      then error("image: invalid layer list") else . end
    | [.layers[] | descriptor("layer")
       | . + {kind: (if (.mediaType | endswith("gzip")) then "gzip" else "tar" end)}] as $layers
    | ($layers[] | select(.mediaType as $t | layer_types | index([$t]) | not)
       | error("image: unsupported layer type \(.mediaType | shown)")),
      (if $config.size > $max_manifest or ([$config.size, $layers[].size] | add) > $max_image
       then error("image is too large") else empty end),
      "C \($config.digest)",
      ($layers[] | "L \(.digest) \(.kind)"),
      ([$config + {kind: "config"}, $layers[]]
       | reduce .[] as $b ([]; if any(.[]; .digest == $b.digest) then . else . + [$b] end)
       | (.[] | "B \(.digest) \(.size) \(.kind)"), "T \([.[].size] | add)")' "$1" \
    --argjson max_layers "$OCI_MAX_LAYERS" --argjson max_manifest "$OCI_MAX_MANIFEST" \
    --argjson max_image "$OCI_MAX_IMAGE"
  [[ -z "$OCI_ERROR" ]] || return 0
  while IFS= read -r line; do
    case "$line" in
      'C '*) OCI_CONFIG="${line#C }" ;;
      'L '*) OCI_LAYERS+=("${line#L }") ;;
      'B '*) OCI_BLOBS+=("${line#B }") ;;
      'T '*) OCI_TOTAL="${line#T }" ;;
    esac
  done <<<"$OCI_OUT"
  # The jq program checked these; checked again here before they name files.
  for line in "${OCI_BLOBS[@]}"; do
    read -r digest size kind <<<"$line"
    is_match 'sha256:[0-9a-f]{64}' "$digest" 71 && is_uint "$size" && is_match 'config|tar|gzip' "$kind" 6 ||
      die "oci_manifest: unexpected blob line"
  done
  for line in "${OCI_LAYERS[@]}"; do
    is_match 'sha256:[0-9a-f]{64} (tar|gzip)' "$line" 76 || die "oci_manifest: unexpected layer line"
  done
  is_uint "$OCI_TOTAL" || die "oci_manifest: unexpected total"
}

oci_config_arch() {
  OCI_ARCH=''
  _oci_run 'object | .architecture | if type == "string" then shown
    else error("image: config names no architecture") end' "$1"
  [[ -n "$OCI_ERROR" ]] || OCI_ARCH="$OCI_OUT"
}
