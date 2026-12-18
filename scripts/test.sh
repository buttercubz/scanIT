#!/bin/zsh
# Ejecuta los tests de los paquetes Swift.
# Con solo Command Line Tools (sin Xcode), SwiftPM a veces no encuentra el plugin de macros de
# Swift Testing; se le pasa la ruta explícita si existe.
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
