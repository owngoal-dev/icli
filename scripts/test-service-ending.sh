#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Host-side regression for what icli reads from launchd's description of a job
# that is being unloaded.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 5 -warnings-as-errors -module-cache-path "$work/modules" \
  Tests/ServiceEnding/main.swift Sources/IcliKit/ServiceEnding.swift -o "$work/service-ending-tests"
"$work/service-ending-tests"
