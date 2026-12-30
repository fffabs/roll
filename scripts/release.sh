#!/bin/bash
# Makes a signed, notarized build/release/Roll.zip that opens on any Mac without a warning.
#   scripts/release.sh sign     build and sign with your Developer ID
#   scripts/release.sh          the same, then notarize and staple
# Notarizing needs a saved Apple sign-in, once:  xcrun notarytool store-credentials roll
set -euo pipefail
cd "$(dirname "$0")/.."
app=build/release/Roll.app zip=build/release/Roll.zip
profile=${ROLL_PROFILE:-roll}
id=${ROLL_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Developer ID Application/ {print $2; exit}')}
[ -n "$id" ] || { echo "No Developer ID Application certificate in the keychain."; exit 1; }

ROLL_APP=$app scripts/build.sh
codesign --force --options runtime --timestamp --sign "$id" "$app"
codesign --verify --strict "$app"
[ "${1:-}" = sign ] && { echo "signed $app"; exit 0; }

ditto -c -k --norsrc --keepParent "$app" "$zip"
xcrun notarytool submit "$zip" --keychain-profile "$profile" --wait --timeout 30m | tee build/release/notary.log
grep -q "status: Accepted" build/release/notary.log || { echo "Apple did not accept it. See: xcrun notarytool log <id> --keychain-profile $profile"; exit 1; }
xcrun stapler staple "$app"
ditto -c -k --norsrc --keepParent "$app" "$zip"     # again, now with the ticket inside
spctl --assess --type execute -vv "$app"
echo "ready: $zip"
