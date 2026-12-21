#!/bin/zsh
# Runs all the tests at the same time: the two Swift packages and, if Xcode is installed, the iPhone app in a simulator.
# Arguments go to `swift test` (for example, `--filter Risers`), and then the iPhone app is left out.
set -uo pipefail
ROOT=${0:A:h:h}
# With only the Command Line Tools, SwiftPM sometimes cannot find the Swift Testing macro plugin.
PLUGIN=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
EXTRA=()
XCODE=0
if xcode-select -p | grep -q Xcode; then XCODE=1; elif [[ -d $PLUGIN ]]; then EXTRA=(-Xswiftc -plugin-path -Xswiftc $PLUGIN); fi
LOGS=$(mktemp -d)
NAMES=() PIDS=()
# Nothing is left running behind: a forgotten run would reinstall the app in the middle of the next one.
trap 'kill $PIDS 2>/dev/null' EXIT INT TERM

for pkg in ScanCore ReconKit; do
  (cd $ROOT/Packages/$pkg && swift test -Xswiftc -O $EXTRA "$@") > $LOGS/$pkg.log 2>&1 &
  PIDS+=("$!") NAMES+=($pkg)
done
if (( XCODE && $# == 0 )); then
  PHONE=${SIMULATOR:-$(xcrun simctl list devices available | grep -m1 -E '^ +iPhone' | grep -oE '[0-9A-F-]{36}')}
  if [[ -n $PHONE ]]; then
    xcodebuild test -project $ROOT/scanIT.xcodeproj -scheme CaptureApp -destination "id=$PHONE" -parallel-testing-enabled NO > $LOGS/CaptureApp.log 2>&1 &
    PIDS+=("$!") NAMES+=(CaptureApp)
  else
    echo "CaptureApp: no iPhone simulator, its tests are left out"
  fi
fi

FAILED=0
for i in {1..$#PIDS}; do
  name=$NAMES[$i]
  if wait $PIDS[$i]; then
    echo "ok     $name: $(sed -nE 's/.*Test run with ([0-9]+) tests?.* passed.*/\1/p' $LOGS/$name.log | paste -sd+ - | bc) tests"
  else
    FAILED=1
    echo "FAILED $name (whole log in $LOGS/$name.log)"
    grep -E 'error:|✘' $LOGS/$name.log | head -30
  fi
done
exit $FAILED
