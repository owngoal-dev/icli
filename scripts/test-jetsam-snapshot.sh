#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
# Host-side regression for jetsamSnapshot(includeProperties:), verifying that
# includeProperties: false skips reading com.apple.jetsamproperties.*.plist while
# preserving the zero-argument overload signature.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/stub" "$work/plists"
cat > "$work/stub/module.modulemap" <<'EOF'
module IcliSystemPrivate {
    header "stub.h"
    export *
}
EOF
cat > "$work/stub/stub.h" <<'EOF'
#pragma once
void icli_string_free(char *s);
char *icli_jetsam_json(void);
EOF
cat > "$work/stub/stub.c" <<'EOF'
#include "stub.h"
#include <stdlib.h>
#include <string.h>
void icli_string_free(char *s) { free(s); }
char *icli_jetsam_json(void) {
    return strdup("{\"priorities\":[{\"pid\":1,\"priority\":18}],\"memory\":{\"hw_memsize\":1024}}");
}
EOF
xcrun clang -c "$work/stub/stub.c" -I "$work/stub" -o "$work/stub.o"
xcrun swiftc -swift-version 5 -warnings-as-errors -module-cache-path "$work/modules" \
  -I "$work/stub" \
  Tests/JetsamSnapshot/main.swift \
  Sources/IcliSystem/Jetsam.swift \
  Sources/IcliSystem/Errors.swift \
  Sources/IcliSystem/JSONSafe.swift \
  "$work/stub.o" \
  -o "$work/jetsam-snapshot-tests"
"$work/jetsam-snapshot-tests" "$work/plists"
