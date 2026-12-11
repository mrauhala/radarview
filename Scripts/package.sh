#!/bin/bash
# Builds the release app bundle and packs it for distribution:
#
#   Scripts/package.sh [version]
#
# The Homebrew libraries the binary links (HDF5, libdeflate and what they load) are copied into
# Contents/Frameworks and the load paths rewritten, so the app runs on a Mac without Homebrew. Their licences go
# into Contents/Resources/Licenses. The bundle is signed ad hoc (not notarised) and zipped to
# build/RadarView-<version>-macos-arm64.zip, with a SHA-256 file beside it.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
default_version="$(sed -n 's/.*static let current = "\([^"]*\)".*/\1/p' "$root/Sources/RadarData/Version.swift")"
version="${1:-$(git describe --tags --always 2>/dev/null || echo "$default_version")}"
version="${version#v}"

RADARVIEW_VERSION="$version" Scripts/bundle.sh release >/dev/null
app="$root/build/RadarView.app"
binary="$app/Contents/MacOS/RadarView"
frameworks="$app/Contents/Frameworks"
licenses="$app/Contents/Resources/Licenses"
mkdir -p "$frameworks" "$licenses"

# Libraries outside the system, as otool lists them for a file.
external() { otool -L "$1" | awk 'NR > 1 { print $1 }' | grep -v -e '^/System/' -e '^/usr/lib/' -e '^@' || true; }

queue=("$binary")
while [ "${#queue[@]}" -gt 0 ]; do
    file="${queue[0]}"
    queue=("${queue[@]:1}")
    for lib in $(external "$file"); do
        name="$(basename "$lib")"
        if [ ! -f "$frameworks/$name" ]; then
            cp -L "$lib" "$frameworks/$name"
            chmod u+w "$frameworks/$name"
            install_name_tool -id "@executable_path/../Frameworks/$name" "$frameworks/$name"
            queue+=("$frameworks/$name")
            # The licence file of the Homebrew package the library came from.
            prefix="$(cd "$(dirname "$lib")/.." && pwd -P)"
            for text in LICENSE LICENSE.txt COPYING; do
                [ -f "$prefix/$text" ] && cp "$prefix/$text" "$licenses/$(basename "$(dirname "$prefix")")-$text"
            done
        fi
        install_name_tool -change "$lib" "@executable_path/../Frameworks/$name" "$file"
    done
done
cp LICENSE "$licenses/RadarView-LICENSE"
cp NOTICE.md "$licenses/NOTICE.md"

if [ -n "$(external "$binary")" ] || [ -z "$(ls "$frameworks")" ]; then
    echo "error: the binary still loads libraries from outside the bundle" >&2
    exit 1
fi

codesign --force --deep -s - "$app"
"$binary" --version >/dev/null

zip="$root/build/RadarView-$version-macos-arm64.zip"
rm -f "$zip" "$zip.sha256"
# No resource forks or extended attributes: `unzip` would write them out as `._` files, which break the signature.
ditto -c -k --norsrc --noextattr --noqtn --keepParent "$app" "$zip"
(cd "$root/build" && shasum -a 256 "$(basename "$zip")" > "$zip.sha256")
echo "$zip"
