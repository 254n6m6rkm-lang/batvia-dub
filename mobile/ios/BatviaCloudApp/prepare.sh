#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$root"
dest=mobile/ios/BatviaCloudApp/Resources
mkdir -p "$dest" mobile/ios/.generated
xcrun swiftc mobile/ios/scripts/generate-brand-assets.swift -o "$RUNNER_TEMP/batvia-brand"
"$RUNNER_TEMP/batvia-brand" docs/logo.png mobile/contract/tokens.json mobile/ios/.generated/Brand.xcassets
mkdir -p "$dest/Assets.xcassets"
cp -R mobile/ios/VoiceStudio/Resources/Assets.xcassets/AppIcon.appiconset "$dest/Assets.xcassets/"
printf '{"info":{"author":"xcode","version":1}}\n' > "$dest/Assets.xcassets/Contents.json"
cp mobile/ios/PrivacyInfo.xcprivacy "$dest/PrivacyInfo.xcprivacy"
cp LICENSE LICENSE-NOTICE.md "$dest/"
xcodegen generate --spec mobile/ios/BatviaCloudApp/project.yml
