#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
owner=$("$(dirname "$0")/make_dev_owner.sh" lint)
exec "$owner" "$@"
