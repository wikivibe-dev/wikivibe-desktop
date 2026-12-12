#!/bin/bash
# Run from the repository root on a disposable macOS runner.
set -euo pipefail
die() { echo "$*" >&2; exit 1; }
[[ $# == 2 && $2 == *.dmg ]] || die 'Expected build|verify path.dmg'
mode=$1
output=$2
[[ ${APPLE_TEAM_ID:-} =~ ^[A-Z0-9]{10}$ ]] || die 'Missing or invalid APPLE_TEAM_ID'
tmp=$(mktemp -d)
kc="$tmp/signing.keychain-db"
mount="$tmp/mounted"
mounted=false
cleanup() {
    if $mounted; then hdiutil detach "$mount" || return 1; fi
    if [[ -f $kc ]]; then security delete-keychain "$kc" || true; fi
    rm -rf "$tmp"
}
trap cleanup EXIT

verify_app() {
    local app=$1 arch details requirement
    codesign --verify --deep --strict --all-architectures "$app"
    for arch in arm64 x86_64; do
        details=$(codesign -dv --verbose=4 --arch "$arch" "$app" 2>&1)
        grep -Fxq 'Identifier=dev.wikivibe.desktop' <<< "$details" || die 'Unexpected bundle ID'
        grep -q '^Authority=Developer ID Application:' <<< "$details" || die 'Missing Developer ID'
        grep -Fxq "TeamIdentifier=$APPLE_TEAM_ID" <<< "$details" || die 'Unexpected team'
        grep -q '^Timestamp=' <<< "$details" || die 'Missing secure timestamp'
        grep -Eq 'flags=.*runtime' <<< "$details" || die 'Missing hardened runtime'
        requirement=$(codesign -d -r- --arch "$arch" "$app" 2>&1)
        [[ $requirement == *"designated =>"* && $requirement == *"$APPLE_TEAM_ID"* && $requirement != *cdhash* ]] ||
            die "Unstable designated requirement for $arch"
        echo "$requirement"
    done
}

verify_dmg() {
    local image=$1
    hdiutil verify "$image"
    codesign --verify --strict -R "anchor apple generic and certificate leaf[subject.OU] = \"$APPLE_TEAM_ID\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" "$image"
    xcrun stapler validate "$image"
    spctl --assess --type open --context context:primary-signature --verbose=4 "$image"
    mkdir "$mount"
    hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$image"
    mounted=true
    verify_app "$mount/WikiVibe.app"
    xcrun stapler validate "$mount/WikiVibe.app"
    spctl --assess --type execute --verbose=4 "$mount/WikiVibe.app"
    hdiutil detach "$mount"
    mounted=false
}

notarize() {
    local archive=$1 target=$2
    xcrun notarytool submit "$archive" --key "$tmp/key.p8" --key-id "$APPLE_API_KEY_ID" \
        --issuer "$APPLE_API_ISSUER" --wait --output-format json > "$tmp/result.json"
    [[ $(plutil -extract status raw "$tmp/result.json") == Accepted ]] ||
        die "Notarization failed: $(cat "$tmp/result.json")"
    xcrun stapler staple "$target"
    xcrun stapler validate "$target"
}

case "$mode" in
    verify) verify_dmg "$output"; exit 0 ;;
    build) ;;
    *) die 'Unknown operation' ;;
esac
for name in DEVELOPER_ID_P12_BASE64 DEVELOPER_ID_P12_PASSWORD APPLE_API_KEY_BASE64 APPLE_API_KEY_ID APPLE_API_ISSUER; do
    [[ -n ${!name:-} ]] || die "Missing $name"
done
[[ ! -e $output ]] || die 'Refusing to overwrite an existing DMG'
(umask 077
 printf %s "$DEVELOPER_ID_P12_BASE64" | base64 -D > "$tmp/cert.p12"
 printf %s "$APPLE_API_KEY_BASE64" | base64 -D > "$tmp/key.p8")
unset DEVELOPER_ID_P12_BASE64 APPLE_API_KEY_BASE64
password=$(openssl rand -hex 32)
security create-keychain -p "$password" "$kc"
security unlock-keychain -p "$password" "$kc"
security import "$tmp/cert.p12" -k "$kc" -P "$DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign
unset DEVELOPER_ID_P12_PASSWORD
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$kc" >/dev/null
identity=$(security find-identity -v -p codesigning "$kc" |
    awk -v team="($APPLE_TEAM_ID)" '/"Developer ID Application: / && index($0,team) {print $2}')
[[ $identity =~ ^[[:xdigit:]]{40}$ ]] || die 'Expected exactly one valid Developer ID Application identity for this team'

stage="$tmp/stage"
mkdir "$stage"
app="$stage/WikiVibe.app"
bash scripts/stage-app.sh build/DerivedData/Build/Products/Release/WikiVibe.app build/DerivedData "$stage"
sign() { codesign --force --keychain "$kc" --sign "$identity" --timestamp --options runtime "$1"; }
# Sign nested Sparkle services before their enclosing framework.
find "$app/Contents/Frameworks" -depth \( -type d \( -name '*.xpc' -o -name '*.app' -o -name '*.framework' \) \
    -o -type f \( -name Autoupdate -o -name '*.dylib' \) \) -print0 > "$tmp/nested"
while IFS= read -r -d '' item; do sign "$item"; done < "$tmp/nested"
sign "$app"
verify_app "$app"
ditto -c -k --keepParent "$app" "$tmp/app.zip"
notarize "$tmp/app.zip" "$app"
image="$tmp/WikiVibe.dmg"
hdiutil create -volname WikiVibe -fs HFS+ -format UDZO -srcfolder "$stage" "$image"
codesign --keychain "$kc" --sign "$identity" --timestamp "$image"
notarize "$image" "$image"
verify_dmg "$image"
mkdir -p "$(dirname "$output")"
mv "$image" "$output"
