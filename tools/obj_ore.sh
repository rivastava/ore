#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Normal object construction has one route, including a cold checkout.
# The builder verifies seed custody and its warm cache on every selection.
set -eu
cd "$(dirname "$0")/.."
[ "$#" = 2 ] || { echo 'usage: obj_ore.sh input.s output.o' >&2; exit 2; }
[ -z "${FAIL_ORE_OBJ:-}" ] || { echo 'obj_ore: ORE object owner disabled by FAIL_ORE_OBJ' >&2; exit 1; }
bin=$(tools/make_assembler.sh)
exec tools/ore_assemble_with.sh "$bin" "$1" "$2"
