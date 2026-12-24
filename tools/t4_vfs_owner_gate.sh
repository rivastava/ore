#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Native production ABI owner; the old assembly comparator is not linked.
set -eu
cd "$(dirname "$0")/.."
d=$(mktemp -d "${TMPDIR:-/tmp}/ore-vfs-owner.XXXXXX")
trap 'rm -rf "$d"' EXIT
tools/ore.sh --exe tests/t4/host_vfs_owner.ore "$d/program"
nm -gU "$d/program" >"$d/symbols"
for sym in vfs_open_raw vfs_open_write_raw vfs_create_raw vfs_seek_raw vfs_read_raw vfs_read_off_raw vfs_write_raw vfs_write_off_raw arch_svc_auth_root vh_open_result vh_seek_target;do
    awk -v name="_$sym" '$NF==name{n++}END{exit n!=1}' "$d/symbols"
done
[ "$("$d/program" "$d/fixture")" = ORE-HOST-VFS-OWNER-PASS ]
[ "$(wc -c < "$d/fixture" | tr -d ' ')" = 4096 ]
cp "$d/program" "$d/prior"
if FAIL_ORE_VFS=1 tools/ore.sh --exe tests/t4/host_vfs_owner.ore "$d/program" >"$d/negative" 2>&1;then
    echo 'vfs gate: disabling native owner did not stop publication' >&2;exit 1
fi
grep -Fq 'make_host_vfs: native VFS owner disabled by FAIL_ORE_VFS' "$d/negative"
cmp -s "$d/program" "$d/prior"
echo ORE-HOST-VFS-OWNER-GATE-PASS
