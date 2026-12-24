#!/bin/zsh
# Release build at build/Build/Products/Release/Pleat.app. Extra arguments go to xcodebuild.
set -euo pipefail
cd "$(dirname "$0")/.."
xcodegen generate --quiet
xcodebuild -project Pleat.xcodeproj -scheme Pleat -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath build ARCHS=arm64 ONLY_ACTIVE_ARCH=NO -quiet "$@" build
