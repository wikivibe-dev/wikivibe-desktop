#!/bin/bash
set -eu
app=$1
derived=$2
stage=$3
ditto "$app" "$stage/WikiVibe.app"
licenses="$stage/WikiVibe.app/Contents/Resources/DependencyLicenses"
mkdir -p "$licenses"
ditto LICENSE "$licenses/WikiVibe-MIT.txt"
for notice in "$derived"/SourcePackages/checkouts/*/LICENSE* "$derived"/SourcePackages/checkouts/*/NOTICE*; do
    [ -f "$notice" ] || continue
    package=$(basename "$(dirname "$notice")")
    mkdir -p "$licenses/$package"
    ditto "$notice" "$licenses/$package/$(basename "$notice")"
done
ln -s /Applications "$stage/Applications"
