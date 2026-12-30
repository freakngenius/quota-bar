#!/bin/bash
# Plants one failing test and one type error, and checks that each turns its gate red. Works on a copy.
set -uo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
probe() { # name, planted file, its text, gate command
  mkdir -p "$root/$1" && cp -R Package.swift Sources Tests "$root/$1/" && printf '%s\n' "$3" > "$root/$1/$2"
  if (cd "$root/$1" && eval "$4") > "$root/$1.log" 2>&1; then echo "NOT CAUGHT $1"; return 1; fi
  grep -q gateCanary "$root/$1.log" || { echo "NOT CAUGHT $1 (red for another reason)"; return 1; }
  echo "caught $1"
}
probe test Tests/QuotaCoreTests/CanaryTests.swift 'import Testing
@Test func gateCanary() { #expect(1 == 2) }' "swift test" & a=$!
probe typecheck Sources/QuotaCore/Canary.swift 'let gateCanary: Int = "text"' "swift build" & b=$!
wait $a; first=$?; wait $b; second=$?
exit $((first + second))
