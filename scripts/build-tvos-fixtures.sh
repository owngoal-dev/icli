#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
out=.build/tvos-fixtures; app="$out/IcliTVTestHost.app"; ctr="$out/ipa/Payload/IcliTVTestHost.app"
cid=dev.owngoal.icli.TVTestHost.Container; sdk="$(xcrun --sdk appletvos --show-sdk-path)"
cc() { xcrun --sdk appletvos clang -target arm64-apple-tvos15.0 -isysroot "$sdk" "$@"; }
rm -rf -- .build/tvos-fixtures
mkdir -p "$app" "$out/ipa/Payload"
cc -fobjc-arc -Wall -Werror -framework Foundation -framework UIKit Tests/TVTestHost/main.m -o "$app/IcliTVTestHost"
cp Tests/TVTestHost/Info.plist "$app/Info.plist"
cp -R "$app" "$ctr"
ldid -STests/TVTestHost/entitlements.plist "$app/IcliTVTestHost"
plutil -replace CFBundleIdentifier -string "$cid" "$ctr/Info.plist"
plutil -replace CFBundleDisplayName -string "icli TV Container" "$ctr/Info.plist"
sed "s/dev.owngoal.icli.TVTestHost</$cid</" Tests/TVTestHost/entitlements.plist > "$out/container-entitlements.plist"
ldid -S"$out/container-entitlements.plist" "$ctr/IcliTVTestHost"
(cd "$out/ipa" && zip -qr ../IcliTVTestHostContainer.ipa Payload)
rm -rf -- .build/tvos-fixtures/ipa .build/tvos-fixtures/container-entitlements.plist
for v in 1 2; do
  cc -DICLI_DAEMON_VERSION="$v" -Wall -Werror Tests/LaunchdKickstart/main.c -o "$out/kickstart-daemon-$v"
  ldid -S "$out/kickstart-daemon-$v"
done
echo "built $out"
