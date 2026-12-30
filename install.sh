#!/bin/bash
# Builds Quota Bar and puts it in /Applications. Settings and keys of an earlier copy stay.
set -euo pipefail
cd "$(dirname "$0")"
scripts/build-app.sh
pkill -x QuotaBar 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x QuotaBar >/dev/null || break; sleep 0.2; done
rm -rf "/Applications/Quota Bar.app"
ditto "dist/Quota Bar.app" "/Applications/Quota Bar.app"
# One copy only, so a search finds the installed app.
rm -rf "dist/Quota Bar.app"
open "/Applications/Quota Bar.app"
echo "Quota Bar is in Applications and open on your screen. Right-click the bar for Settings."
