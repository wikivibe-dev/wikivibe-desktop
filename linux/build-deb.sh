#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
out=${1:-"$root/build/linux"}
mkdir -p "$out"
out=$(CDPATH='' cd -- "$out" && pwd)
[ "$(dpkg --print-architecture)" = amd64 ] || { echo 'Build on amd64 Linux.' >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

node_version=22.23.5
node_archive="node-v$node_version-linux-x64"
node_sha=cdeb8670a0c81f51b4dc4ac61919f9b1ad917b304bf8221eb939570663d240f8
curl --fail --silent --show-error --max-time 120 --retry 2 \
    "https://nodejs.org/dist/v$node_version/$node_archive.tar.xz" -o "$work/node.tar.xz"
printf '%s  %s\n' "$node_sha" "$work/node.tar.xz" | sha256sum -c -
tar -xJf "$work/node.tar.xz" -C "$work" "$node_archive/bin/node" "$node_archive/LICENSE"
"$work/$node_archive/bin/node" --version

pkg="$work/package"
app="$pkg/usr/lib/wikivibe-linux"
doc="$pkg/usr/share/doc/wikivibe-linux"
install -d "$pkg/DEBIAN" "$app" "$doc" "$pkg/usr/bin" "$pkg/usr/share/applications" \
    "$pkg/usr/share/icons/hicolor/256x256/apps"
install -m 644 "$root/linux/control" "$pkg/DEBIAN/control"
for module in app client session i18n dashboard usage speed speed_ui updates widget hover installer; do
    install -m 644 "$root/linux/$module.py" "$app/"
done
install -m 755 "$work/$node_archive/bin/node" "$app/node"
install -m 644 "$work/$node_archive/LICENSE" "$doc/copyright.node"
install -m 644 "$root/LICENSE" "$doc/copyright"
install -m 755 "$root/linux/wikivibe-linux" "$pkg/usr/bin/wikivibe-linux"
install -m 644 "$root/linux/dev.wikivibe.Desktop.desktop" "$pkg/usr/share/applications/"
icon="$root/Sources/Assets.xcassets/glyph-wikivibe.imageset/wikivibe.png"
install -m 644 "$icon" "$app/wikivibe.png"
install -m 644 "$icon" "$pkg/usr/share/icons/hicolor/256x256/apps/dev.wikivibe.Desktop.png"
cp -R "$root/Sources/Resources/AgentSetup" "$app/AgentSetup"
version=$(awk '$1 == "Version:" { print $2; exit }' "$root/linux/control")
printf '%s\n' "$version" > "$app/version"
name="wikivibe-linux_${version}_amd64.deb"
dpkg-deb --root-owner-group -Zxz -z3 --build "$pkg" "$out/$name"
(cd "$out" && sha256sum "$name" > "$name.sha256")
