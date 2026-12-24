#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Run the vector compiler and execution checks from a standalone tree.
set -u
cd "$(dirname "$0")/.." || exit 1
FAIL=0
PASS=0
fail() { echo "T3-GATE-FAIL $1"; FAIL=$((FAIL+1)); }
pass() { echo "T3-GATE-PASS $1"; PASS=$((PASS+1)); }

. ./tools/vector_checks.inc
