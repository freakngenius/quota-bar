#!/bin/bash
# Builds Quota Bar and puts it in /Applications. Settings and keys of an earlier copy stay.
set -euo pipefail
cd "$(dirname "$0")"
scripts/build-app.sh
pkill -x QuotaBar 2>/dev/null || true
rm -rf "/Applications/Quota Bar.app"
ditto "dist/Quota Bar.app" "/Applications/Quota Bar.app"
open "/Applications/Quota Bar.app"
echo "Quota Bar is open, at the top right of your screen. Right-click it for Settings."
