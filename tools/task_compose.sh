#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# task_compose.sh — sourced helper: canonical W^X task-image composition.
#
# Every ORE backend (stdlib/backend.ore, backend_reg.ore, ircodegen.ore,
# src/codegen.rs) emits its writable bytes below a single `ore_data_zone:`
# label on page-aligned trailing pages, with nothing executable after it
# (I1 W^X separation). Composition of a task image therefore must group ALL
# text parts into one executable prefix followed by one page-aligned
# writable region — concatenating raw emitter outputs would duplicate the
# marker label and scatter writable pages through the executable prefix.
#
# Usage (source this file, then):
#   compose_task_image <out.s> <txt> <dat> <input.s>...
# For each input, exactly one marker line is required; content above it is
# appended to <txt>, below it to <dat>. Finally writes:
#   <txt parts> / ".align 12" / marker / <dat parts>
# Markerless inputs are not accepted here: pure-data fragments (ramdisk
# blobs) belong on the dat side by caller decision — pass them through the
# dat bucket of their own file or append them after composing.

TASK_MARK='ore_data_zone:'

# NOTE: the former task_exec_max_pages bound helper lived here.
# The bound is now owned by the ORE machine driver (derive_exec_pages in
# stdlib/machine.ore), which enforces it against the built artifact on
# every pagetables construction. Shell no longer computes page bounds.

task_split_at_marker() {
    # $1 in.s  $2 out.txt  $3 out.dat
    local CNT MRL
    CNT=$(grep -c -F -x "$TASK_MARK" "$1")
    if [ "$CNT" != "1" ]; then
        echo "task_compose: expected exactly one $TASK_MARK marker in $1, found ${CNT:-0}" >&2
        return 1
    fi
    MRL=$(grep -n -F -x "$TASK_MARK" "$1" | head -1 | cut -d: -f1)
    head -n $((MRL-1)) "$1" > "$2"
    tail -n +"$((MRL+1))" "$1" > "$3"
}

compose_task_image() {
    # $1 out.s  $2 txt-accumulator  $3 dat-accumulator  $4.. input .s files
    # Marker contract: emitter-produced files carry exactly one marker.
    # Markerless inputs are classified by content:
    #   no __DATA at all -> provably pure text (hand-written leaf/stress)
    #   has __DATA      -> pure data fragment (ramdisk blobs) -> DAT bucket
    # Anything with writable content plus marker must carry exactly one marker;
    # marker count !=1 with data is an error (modernize the emitter).
    local OUT="$1" TXT="$2" DAT="$3"; shift 3
    : > "$TXT"; : > "$DAT"
    local f
    for f in "$@"; do
        local CNT
        CNT=$(grep -c -F -x "$TASK_MARK" "$f")
        if [ "$CNT" = "1" ]; then
            task_split_at_marker "$f" "$TXT.part" "$DAT.part" || return 1
            cat "$TXT.part" >> "$TXT"
            cat "$DAT.part" >> "$DAT"
            rm -f "$TXT.part" "$DAT.part"
        elif [ "$CNT" = "0" ] && ! grep -q "__DATA" "$f"; then
            cat "$f" >> "$TXT"
        elif [ "$CNT" = "0" ] && grep -q "__DATA" "$f"; then
            # Hand-written assembly with both text and data (e.g. kernel_abuse.s):
            # split at first __DATA so text stays executable and data goes writable.
            # Pure-data fragments (blobs.s) have __DATA at line 1, so TXT will be empty.
            local DATA_LINE
            DATA_LINE=$(grep -n "__DATA" "$f" | head -1 | cut -d: -f1)
            head -n $((DATA_LINE-1)) "$f" > "$TXT.part"
            tail -n +"$DATA_LINE" "$f" > "$DAT.part"
            cat "$TXT.part" >> "$TXT"
            cat "$DAT.part" >> "$DAT"
            rm -f "$TXT.part" "$DAT.part"
        else
            echo "task_compose: $f has ${CNT} markers but also carries __DATA content" >&2
            return 1
        fi
    done
    cat "$TXT" > "$OUT"
    echo ".align 12" >> "$OUT"
    echo "$TASK_MARK" >> "$OUT"
    cat "$DAT" >> "$OUT"
}
