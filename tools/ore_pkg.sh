#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
tools=$(CDPATH= cd "$(dirname "$0")" && pwd)
owner=$("$tools/make_dev_owner.sh" pkg)
exec python3 "$tools/pkg_transport.py" "$owner" "$@"
