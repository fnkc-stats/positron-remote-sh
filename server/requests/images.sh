#!/usr/bin/env bash
# images: the environment images on this host, only those in allowedImages, with how many project containers use
# each (docs/spec.md «Requests»; src/agent.ts images). HostImage[], newest first:
#
#   [{"references": ["<repository>@sha256:<hex>", ...], "id": "sha256:...", "architecture": "amd64", "size": n,
#     "created": "<time>", "labels": {the r-env.* and positron.* labels}, "containers": n, "running": n,
#     "projects": [the asking user's own projects among them]}]
#
# references: the digests an image was pulled by and the upload tags it carries (pinsOf). Containers of other users
# are only counted: their names stay private. Read-only, no lock.
# shellcheck source=server/lib/request.sh
source "$FNKC_LIB/request.sh"
# shellcheck source=server/lib/images.sh
source "$FNKC_LIB/images.sh"

images_list_json "$FNKC_USER"
