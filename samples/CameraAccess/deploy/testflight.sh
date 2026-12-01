#!/usr/bin/env bash
# Archives the EDITH app and uploads it to App Store Connect (TestFlight).
# Runs on the chairman's Mac, the self-hosted GitHub runner: signing uses that
# Mac's keychain and Xcode account, so no certificate lives in GitHub.
# Build numbers are YYYYMMDDHHMM because an older upload used that scheme and
# TestFlight offers only the highest number.
set -euo pipefail
cd "$(dirname "$0")/.."

# Secrets.swift is gitignored; a fresh checkout takes the Mac's local copy.
SECRETS="${EDITH_SECRETS_SWIFT:-$HOME/IdeaProjects/VisionClaw/samples/CameraAccess/CameraAccess/Secrets.swift}"
[ -f CameraAccess/Secrets.swift ] || cp "$SECRETS" CameraAccess/Secrets.swift

BUILD=$(date +%Y%m%d%H%M)
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT

xcodebuild -project CameraAccess.xcodeproj -scheme CameraAccess -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$OUT/app.xcarchive" \
  -allowProvisioningUpdates CURRENT_PROJECT_VERSION="$BUILD" archive -quiet
xcodebuild -exportArchive -archivePath "$OUT/app.xcarchive" \
  -exportOptionsPlist deploy/exportOptions.appstore.plist -exportPath "$OUT/export" \
  -allowProvisioningUpdates -quiet
echo "Uploaded EDITH build $BUILD to App Store Connect."
