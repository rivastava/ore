#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
only=
if [ "${1:-}" = --only ];then [ "$#" -eq 3 ] || exit 2;only=$2;shift 2;fi
[ "$#" -eq 1 ] && [ -d "$1" ] || { echo "ore_test: not a directory: ${1:-}" >&2;exit 2; }
owner=$(./tools/make_dev_owner.sh test)
exec python3 ./tools/test_transport.py "$owner" "$PWD/tools/ore.sh" "$1" "$only"
