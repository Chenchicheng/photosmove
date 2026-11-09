#!/bin/sh
set -eu
cd "$(dirname "$0")"
if [ "${SIGN:-0}" = "1" ]; then
  xcodebuild -project PhotosMove.xcodeproj -scheme PhotosMove -destination 'generic/platform=iOS' -archivePath build/PhotosMove.xcarchive archive -allowProvisioningUpdates
else
  xcodebuild -project PhotosMove.xcodeproj -scheme PhotosMove -destination 'generic/platform=iOS' -archivePath build/PhotosMove.xcarchive archive CODE_SIGNING_ALLOWED=NO
fi
