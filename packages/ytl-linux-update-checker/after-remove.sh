#!/usr/bin/env bash

set -euo pipefail

rm -f /var/lib/ytl-linux-update-check/snooze-until
rmdir /var/lib/ytl-linux-update-check 2>/dev/null || true

# This script is also run on package upgrades, which must not lose the timestamp
if [[ "${1-}" == "remove" || "${1-}" == "purge" ]]; then
  rm -rf /var/lib/ytl-linux-software-update
fi
