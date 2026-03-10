#!/usr/bin/env bash
# Copyright (C), MinIO, Inc.
# Licensed under the MinIO Software License.
# Use of this software is governed by your Enterprise Agreement with MinIO,
# or, if you do not have one, by the terms permitting a single non-production,
# internal evaluation instance only.
# See the LICENSE file for details.
#
# Run on host: ./mc-alias.sh [host]
# Default host: localhost (use node IP for remote access)
set -euo pipefail
HOST="${1:-localhost}"
mc alias set myminio "http://${HOST}:30900" minioadmin minioadmin
