#!/bin/bash
# Exercise publication guards without an Apple account or real disk mounts.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export APPLE_TEAM_ID=ABCDE12345
export PATH="$tmp:$PATH"
cat > "$tmp/codesign" <<'STUB'
#!/bin/bash
case "$1" in
    --verify) exit 0 ;;
    -dv)
        echo Identifier=dev.wikivibe.desktop
        echo 'Authority=Developer ID Application: Example'
        echo 'flags=0x10000(runtime)'
        echo Timestamp=example
        if [[ $4 == x86_64 && $CASE == team ]]; then echo TeamIdentifier=OTHER; else echo TeamIdentifier=$APPLE_TEAM_ID; fi ;;
    -d)
        if [[ $CASE == hash ]]; then echo 'designated => cdhash H"1234"'; else echo "designated => certificate leaf[subject.OU] = $APPLE_TEAM_ID"; fi ;;
    *) exit 2 ;;
esac
STUB
cat > "$tmp/xcrun" <<'STUB'
#!/bin/bash
[[ $CASE != ticket ]]
STUB
for tool in hdiutil spctl; do printf '#!/bin/bash\nexit 0\n' > "$tmp/$tool"; done
chmod +x "$tmp"/*
for CASE in good team hash ticket; do
    export CASE
    if bash scripts/developer-id.sh verify fixture.dmg > "$tmp/log" 2>&1; then
        [[ $CASE == good ]] || { echo "Unexpected acceptance: $CASE"; exit 1; }
    elif [[ $CASE == good ]]; then
        cat "$tmp/log"
        exit 1
    fi
done
unset DEVELOPER_ID_P12_BASE64
if bash scripts/developer-id.sh build "$tmp/test.dmg" > "$tmp/log" 2>&1; then exit 1; fi
grep -q 'Missing DEVELOPER_ID_P12_BASE64' "$tmp/log"
[[ ! -e $tmp/test.dmg ]]
