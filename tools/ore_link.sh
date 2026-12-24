#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
[ -x seed/orelink ] || { echo 'ore_link: missing ORE link policy owner (seed/orelink)' >&2; exit 1; }
tools/check_boot_anchors.sh
exec tools/ore_link_bound.sh "$PWD/seed/orelink" "$@"
