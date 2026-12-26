#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Host-side regression for the network settings, static host names, APFS
# snapshot rules and trusted roots. Compiles the files that need nothing from
# the device on their own, against a stand-in for trustd; no setting,
# certificate or snapshot of this Mac is read or changed.
# ICLI_TEST_LIVE_NAMES=1 also registers two names with this Mac's
# mDNSResponder, for this Mac only, until the test ends.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun clang -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
  -ISources/IcliPrivate -ISources/IcliPrivate/include -ISources/IcliSystemPrivate/include -ISources/IcliLaunchPrivate/include \
  Sources/IcliPrivate/Snapshots.m Tests/SystemSettings/snapshots.m -framework Foundation -o "$work/snapshot-tests"
"$work/snapshot-tests"
certificate() {
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$work/key.pem" -subj "$2" -out "$work/$1.pem" 2>/dev/null
}
certificate root '/CN=Test Root'
certificate other "/CN=Line$(printf '\033')Break"
openssl x509 -in "$work/root.pem" -outform DER | shasum -a 256 | cut -d ' ' -f 1 > "$work/root.sha256"
xcrun swiftc -swift-version 5 -warnings-as-errors -module-cache-path "$work/modules" \
  Tests/SystemSettings/main.swift Sources/IcliKit/FilesAppStorage.swift Sources/IcliKit/Device/NetworkConfiguration.swift Sources/IcliKit/Device/StaticHostNames.swift \
  Sources/IcliKit/Host/SnapshotPolicy.swift Sources/IcliKit/Host/TrustedRoots.swift -o "$work/system-settings-tests"
"$work/system-settings-tests" "$work"
