#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Single mechanical Apple SDK/ld invocation for the fixed target. All
# callers supply an ORE-selected entry plus immutable staged inputs;
# callers must verify the bytes before installing the output.
set -eu
[ "$#" -ge 3 ] || exit 2
entry=$1;out=$2;shift 2
case "$entry" in _*) :;; *) exit 2;; esac
for path do case "$path" in -*) exit 2;; esac; [ -f "$path" ] || exit 2; done
sdk=$(xcrun --sdk macosx --show-sdk-path)
exec ld -arch arm64 -platform_version macos 26.0 26.1 -no_deduplicate -fixup_chains \
    -e "$entry" -o "$out" "$@" -lSystem -syslibroot "$sdk"
