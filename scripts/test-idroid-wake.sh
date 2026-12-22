#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Host-side regression for waking idroid-installd as root through a FIFO in a
# folder mobile can write: compiles the pure IDroidInstalld.swift on its own.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 5 -module-cache-path "$work/modules" \
  Tests/IDroidWake/main.swift Sources/IcliKit/Apps/IDroidInstalld.swift \
  -o "$work/idroid-wake-tests"
mkdir "$work/files"
"$work/idroid-wake-tests" "$work/files"
