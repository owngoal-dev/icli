#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
python3 scripts/check-repo-invariants.py
python3 scripts/check-entitlements.py
