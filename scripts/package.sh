#!/bin/zsh
# Signs, notarizes and staples dist/Pleat.zip.
set -euo pipefail
cd "$(dirname "$0")/.."

identity="Developer ID Application: Cohen Benjamin Coolidge (CU8NTJWQ43)"
scripts/build.sh CODE_SIGN_IDENTITY="$identity" CODE_SIGN_STYLE=Manual \
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS=--timestamp

rm -rf dist
mkdir dist
ditto build/Build/Products/Release/Pleat.app dist/Pleat.app
codesign --verify --deep --strict dist/Pleat.app
pleat=dist/Pleat.app/Contents/Helpers/pleat
$pleat compress dist/Pleat.app --to dist
asc notarization submit --file dist/Pleat.app.zip --wait
xcrun stapler staple dist/Pleat.app
rm dist/Pleat.app.zip
$pleat compress dist/Pleat.app --to dist
mv dist/Pleat.app.zip dist/Pleat.zip

# Check what people will get, unpacked by Apple's own tool.
ditto -xk dist/Pleat.zip dist/check
xcrun stapler validate dist/check/Pleat.app
spctl --assess --type execute --verbose dist/check/Pleat.app
rm -rf dist/check
shasum -a 256 dist/Pleat.zip
