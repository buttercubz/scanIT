#!/bin/zsh
# Xcode build phase: writes into the app which commit it was built from. The version (0.3) is MARKETING_VERSION in the project; the
# build number is the number of commits.
set -eu
PLIST=$TARGET_BUILD_DIR/$INFOPLIST_PATH
git -C $SRCROOT rev-parse --git-dir > /dev/null 2>&1 || exit 0 # downloaded without git: only the version
COUNT=$(git -C $SRCROOT rev-list --count HEAD)
COMMIT=$(git -C $SRCROOT rev-parse --short HEAD)
git -C $SRCROOT diff --quiet HEAD -- Apps Packages scanIT.xcodeproj || COMMIT+=+
[[ $(plutil -extract ScanITCommit raw $PLIST 2> /dev/null) == $COMMIT ]] && exit 0
plutil -replace CFBundleVersion -string $COUNT $PLIST
plutil -replace ScanITCommit -string $COMMIT $PLIST
