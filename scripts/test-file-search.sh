#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Host-side regression for `fs find`: a walk over a large tree must not keep the
# paths it has looked at, and must say when it stopped at its limit. Compiles
# the Foundation-only FileSearch.swift on its own.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -O -swift-version 5 -warnings-as-errors -module-cache-path "$work/modules" \
  Tests/FileSearch/main.swift Sources/IcliKit/FileSearch.swift -o "$work/file-search-tests"
mkdir "$work/files"
"$work/file-search-tests" "$work/files"
