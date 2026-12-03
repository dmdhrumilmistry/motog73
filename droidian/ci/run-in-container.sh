#!/usr/bin/env bash
#
# SPDX-License-Identifier: Apache-2.0
#
# Run a droidian/ci script inside Droidian's build container
# (quay.io/droidian/build-essential:trixie-arm64), with the same docker flags
# the upstream CI (droidian-buildd-orb) uses. The repository is mounted at
# /buildd/sources, which is also the working directory. Needs an arm64 host
# (or qemu-user binfmt) and docker.
#
# Usage:
#   run-in-container.sh <script, relative to the repository> [args...]
#
# Arguments that are paths must be relative to the repository root.
#
set -euo pipefail

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

case "${1:-}" in -h|--help|"") sed -n '/^# Usage:/,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;; esac
command -v docker >/dev/null || die "docker not found"

SCRIPT="$1"
shift

KEYRING_DEB="$(fetch_droidian_keyring "$ROOT/droidian/work/keyring")"

info "Pulling $DROIDIAN_BUILD_ESSENTIAL_IMAGE"
docker pull "$DROIDIAN_BUILD_ESSENTIAL_IMAGE"

exec docker run --rm \
    -e CI=true \
    -e DROIDIAN_IN_CONTAINER=1 \
    -e HOST_UID="$(id -u)" \
    -e HOST_GID="$(id -g)" \
    -e DROIDIAN_BOOTIMAGE_PATCH_LEVEL="${DROIDIAN_BOOTIMAGE_PATCH_LEVEL:-}" \
    -e DROIDIAN_KEYRING_DEB="$(rel_to_root "$KEYRING_DEB")" \
    -v "$ROOT":/buildd/sources \
    -w /buildd/sources \
    --cap-add=SYS_ADMIN \
    --security-opt apparmor:unconfined \
    --security-opt seccomp=unconfined \
    "$DROIDIAN_BUILD_ESSENTIAL_IMAGE" \
    /bin/bash "$SCRIPT" "$@"
