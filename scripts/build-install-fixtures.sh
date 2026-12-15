#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
case "${1:-rootless}" in
  rootless) ARCH=iphoneos-arm64 ;;
  roothide) ARCH=iphoneos-arm64e ;;
  *) echo "unknown package layout: $1" >&2; exit 64 ;;
esac
root="$PWD/.build/install-fixtures"
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
make_app() {
  mkdir -p "$1"; cp .build/testhost-app/IcliTestHost "$1/IcliTestHost"
  python3 -c "import plistlib,sys; from pathlib import Path
b,bid,name,ent,*fl=sys.argv[1:]; i=plistlib.loads(Path('Tests/TestHost/Info.plist').read_bytes())
i.pop('CFBundleURLTypes',None); i.update(CFBundleIdentifier=bid,CFBundleDisplayName=name)
(Path(b)/'Info.plist').write_bytes(plistlib.dumps(i))
e={'get-task-allow':True} if '--container' in fl else plistlib.loads(Path('Tests/TestHost/entitlements.plist').read_bytes())
e['application-identifier']=bid; Path(ent).write_bytes(plistlib.dumps(e))" "$@"
}
mkdir -p "$root/deb/DEBIAN" "$root/deb/var/mobile/Library/Caches/icli-install-test"
for v in 1 2; do
  xcrun clang -target arm64-apple-ios15.0 -isysroot "$sdk" -Wall -Wextra -Werror -DICLI_DAEMON_VERSION="$v" Tests/LaunchdKickstart/main.c -o "$root/kickstart-daemon-$v"
  ldid -S "$root/kickstart-daemon-$v"
done
make_app "$root/Payload/IcliInstallFixture.app" dev.owngoal.icli.InstallFixture 'icli Install Fixture' "$root/entitlements.plist"
ldid -S"$root/entitlements.plist" "$root/Payload/IcliInstallFixture.app"
make_app "$root/SelfTestFixture.app" dev.owngoal.icli.SelfTestFixture 'icli Self-Test Fixture' "$root/selftest-entitlements.plist"
ldid -S"$root/selftest-entitlements.plist" "$root/SelfTestFixture.app/IcliTestHost"
ldid -S"$root/selftest-entitlements.plist" "$root/SelfTestFixture.app"
(cd "$root" && rm -f icli-install-fixture.ipa && zip -qr icli-install-fixture.ipa Payload)
# App Store-shaped sandboxed fixture plus a plug-in so container install checks extension registration.
rm -rf -- .build/install-fixtures/container
ctr="$root/container/Payload/IcliContainerFixture.app"; ext="$ctr/PlugIns/IcliContainerFixtureTunnel.appex"
make_app "$ctr" dev.owngoal.icli.ContainerFixture 'icli Container Fixture' "$root/container-entitlements.plist" --container
mkdir -p "$ext"; cp "$ctr/IcliTestHost" "$ext/IcliContainerFixtureTunnel"
python3 -c "import plistlib,sys; from pathlib import Path
(Path(sys.argv[1])/'Info.plist').write_bytes(plistlib.dumps({
 'CFBundleIdentifier':'dev.owngoal.icli.ContainerFixture.Tunnel','CFBundleExecutable':'IcliContainerFixtureTunnel',
 'CFBundleName':'IcliContainerFixtureTunnel','CFBundlePackageType':'XPC!','CFBundleVersion':'1',
 'CFBundleShortVersionString':'1.0','CFBundleSupportedPlatforms':['iPhoneOS'],'MinimumOSVersion':'15.0',
 'NSExtension':{'NSExtensionPointIdentifier':'com.apple.networkextension.packet-tunnel','NSExtensionPrincipalClass':'NSObject'}}))" "$ext"
ldid -S"$root/container-entitlements.plist" "$ctr"
(cd "$root/container" && rm -f ../icli-container-fixture.ipa && zip -qr ../icli-container-fixture.ipa Payload)
printf 'Package: dev.owngoal.icli.installtest\nName: icli install acceptance fixture\nVersion: 1.0\nArchitecture: %s\nMaintainer: OwnGoal\nDescription: Removable data-only installation fixture\n' "$ARCH" > "$root/deb/DEBIAN/control"
printf 'icli installation verified\n' > "$root/deb/var/mobile/Library/Caches/icli-install-test/marker.txt"
dpkg-deb --root-owner-group -b "$root/deb" "$root/icli-install-fixture.deb"
