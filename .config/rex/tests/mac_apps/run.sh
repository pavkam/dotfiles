#!/bin/bash
# Run on a Mac. Only --live captures a window and posts real input.
set -eu -o pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/rex-mac-apps.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
compiler=(/usr/bin/xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -warnings-as-errors)
"${compiler[@]}" plugins/mac_apps/{Graphics,Input,Windows}.swift tests/mac_apps/main.swift -o "$work/checks"
"$work/checks"
"${compiler[@]}" plugins/mac_apps/*.swift -o "$work/rex-mac-apps"
if [[ ${1:-} == --live ]]; then
  "${compiler[@]}" tests/mac_apps/TestWindow.swift -o "$work/PaneSample"
  python3 -B tests/mac_apps/live.py "$work"
fi
