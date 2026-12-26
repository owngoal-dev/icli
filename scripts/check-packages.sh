#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
python3 scripts/check-entitlements.py
python3 scripts/check-repo-invariants.py
./scripts/test-idroid-wake.sh
./scripts/test-file-search.sh
./scripts/test-system-settings.sh
./scripts/test-location-readback.sh
./scripts/test-static-host-names.sh
./scripts/test-service-ending.sh
./scripts/test-app-termination.sh
./scripts/test-process-list.sh
./scripts/test-jetsam-snapshot.sh
./packaging/build-deb.sh rootless
./packaging/build-deb.sh roothide
./packaging/build-deb.sh tvos
rm -rf .build/package-check
mkdir -p .build/package-check/rootless .build/package-check/roothide .build/package-check/tvos
version=$(python3 -c 'import plistlib; print(plistlib.load(open("Resources/Info.plist", "rb"))["CFBundleShortVersionString"])')
dpkg-deb -x ".build/com.icli.icli_${version}_iphoneos-arm64.deb" .build/package-check/rootless
dpkg-deb -x ".build/com.icli.icli_${version}_iphoneos-arm64e.deb" .build/package-check/roothide
dpkg-deb -x ".build/com.icli.icli_${version}_appletvos-arm64.deb" .build/package-check/tvos
cmp .build/icli .build/package-check/rootless/var/jb/usr/bin/icli
cmp .build/icli .build/package-check/roothide/usr/bin/icli
cmp .build/icli-tvos .build/package-check/tvos/usr/bin/icli
shasum -a 256 .build/icli .build/package-check/rootless/var/jb/usr/bin/icli .build/package-check/roothide/usr/bin/icli \
  .build/icli-tvos .build/package-check/tvos/usr/bin/icli
python3 scripts/verify-packages.py
