#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun clang -fobjc-arc -Wall -Wextra -Werror \
  -ISources/IcliPrivate -ISources/IcliPrivate/include -ISources/IcliSystemPrivate/include -ISources/IcliLaunchPrivate/include \
  Tests/LocationReadback/main.m -framework Foundation -framework CoreLocation -o "$work/location-readback"
"$work/location-readback"
