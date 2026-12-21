#!/bin/zsh
# Runs the tests of the Swift packages.
# With only the Command Line Tools (no Xcode), SwiftPM sometimes cannot find the Swift Testing macro
# plugin; its path is passed explicitly if it exists.
set -euo pipefail
ROOT=${0:A:h:h}
PLUGIN=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
EXTRA=()
if [[ -d $PLUGIN ]] && ! xcode-select -p | grep -q Xcode.app; then
  EXTRA=(-Xswiftc -plugin-path -Xswiftc $PLUGIN)
fi
for pkg in ScanCore ReconKit; do
  echo "== $pkg"
  (cd $ROOT/Packages/$pkg && swift test $EXTRA "$@")
done
