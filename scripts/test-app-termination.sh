#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Host-side regression for waiting on FrontBoard process cleanup after killApp.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 5 -warnings-as-errors -module-cache-path "$work/modules" \
  Tests/AppTermination/main.swift Sources/IcliKit/Apps/AppTermination.swift -o "$work/app-termination-tests"
"$work/app-termination-tests"
