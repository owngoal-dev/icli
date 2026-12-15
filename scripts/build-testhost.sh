#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
KIND="${1:-rootless}"
case "$KIND" in
  rootless) ARCH=iphoneos-arm64; PREFIX=/var/jb ;;
  roothide) ARCH=iphoneos-arm64e; PREFIX= ;;
  *) echo "unknown package layout: $KIND" >&2; exit 64 ;;
esac
stage=.build/testhost-deb; app="$stage$PREFIX/Applications/IcliTestHost.app"
rm -rf -- .build/testhost-deb
mkdir -p "$app" "$stage/DEBIAN" .build/testhost-app
xcrun clang -target arm64-apple-ios15.0 -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
  -fobjc-arc -fmodules -fmodules-cache-path=.build/module-cache -framework Foundation -framework UIKit -framework Vision -framework AVFoundation -framework Security \
  Tests/TestHost/main.m -o "$app/IcliTestHost"
cp Tests/TestHost/Info.plist "$app/Info.plist"
ldid -STests/TestHost/entitlements.plist "$app/IcliTestHost"
ldid -STests/TestHost/entitlements.plist "$app"
cp "$app/IcliTestHost" .build/testhost-app/IcliTestHost
printf 'Package: dev.owngoal.icli.testhost\nName: icli TestHost\nVersion: 1.0\nArchitecture: %s\nMaintainer: OwnGoal\nSection: Development\nDepends: firmware (>= 15.0), com.icli.icli (>= 0.8.5)\nDescription: Test-only fixture for icli acceptance\n' "$ARCH" > "$stage/DEBIAN/control"
# RootHide runs maintainer scripts inside jbroot, so paths drop the prefix.
hook() {
  { printf '#!%s/bin/sh\n' "$PREFIX"; if [ -n "$2" ]; then printf '%s\n' "$2"; fi
    printf 'root=$(%s/usr/bin/icli env --human | sed -n '\''s/^jbroot: //p'\'')\ntest -n "$root"%s\n%s/usr/bin/icli app %s\n' "$PREFIX" "$3" "$PREFIX" "$4"
  } > "$stage/DEBIAN/$1"
}
hook postinst 'set -e' '' 'register "$root/Applications/IcliTestHost.app"'
hook prerm '' ' || exit 1' 'unregister "$root/Applications/IcliTestHost.app" --force'
chmod 755 "$stage/DEBIAN/postinst" "$stage/DEBIAN/prerm"
dpkg-deb --root-owner-group -b "$stage" ".build/icli-testhost_1.0_$ARCH.deb"
