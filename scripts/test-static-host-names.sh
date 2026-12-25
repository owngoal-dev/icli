#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Host-side regression for the static host names against a stand-in for
# mDNSResponder; nothing is registered with this Mac's.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun clang -c -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter Tests/StaticHostNames/mdnsresponder.m -o "$work/mdnsresponder.o"
xcrun swiftc -swift-version 5 -warnings-as-errors -module-cache-path "$work/modules" \
  -import-objc-header Tests/StaticHostNames/mdnsresponder.h \
  Tests/StaticHostNames/main.swift Sources/IcliKit/Device/StaticHostNames.swift "$work/mdnsresponder.o" -o "$work/static-host-names-tests"
"$work/static-host-names-tests" "$work"
