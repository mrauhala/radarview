#!/bin/bash
# Builds RadarView and assembles build/RadarView.app (ad-hoc signed).
#
#   Scripts/bundle.sh [debug|release]
#
# SwiftPM resource bundles (compiled Metal library, basemap) are copied into Contents/Resources, where the
# generated Bundle.module accessors look first (Bundle.main.resourceURL).
set -euo pipefail

config="${1:-debug}"
case "$config" in
    debug | release) ;;
    *) echo "usage: $0 [debug|release]" >&2; exit 2 ;;
esac

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="${RADARVIEW_SCRATCH:-$root/.build-app}"
cd "$root"

# The Swift Build system compiles the Metal shaders; the older native one copies their sources instead. Where it is
# not yet the default it is asked for by name, and for this machine only (it otherwise builds for Intel as well).
system=()
if swift build --help 2>/dev/null | grep -q swiftbuild; then
    system=(--build-system swiftbuild --arch arm64)
fi
swift build --scratch-path "$scratch" -c "$config" ${system[@]+"${system[@]}"} --product RadarView
bin="$(swift build --scratch-path "$scratch" -c "$config" ${system[@]+"${system[@]}"} --show-bin-path)"

app="$root/build/RadarView.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/RadarView" "$app/Contents/MacOS/RadarView"

found=0
for bundle in "$bin"/RadarView_*.bundle; do
    [ -d "$bundle" ] || continue
    cp -R "$bundle" "$app/Contents/Resources/"
    found=$((found + 1))
done
if [ "$found" -eq 0 ]; then
    echo "error: no resource bundles in $bin" >&2
    exit 1
fi
# The basemaps: the coarse file, the fine tier of place names (read after the first frame) and the high-detail
# coast and lake tiles (memory-mapped at run time). The compiled Metal library: a toolchain that does not compile the
# shaders leaves it out, and the app then stops at launch.
for file in basemap.bin basemap-places.bin basemap-detail.bin default.metallib; do
    if ! find "$app/Contents/Resources" -name "$file" -size +0 | grep -q .; then
        echo "error: $file missing from the app bundle" >&2
        exit 1
    fi
done

# The one version constant (also --version and the User-Agent).
default_version="$(sed -n 's/.*static let current = "\([^"]*\)".*/\1/p' "$root/Sources/RadarData/Version.swift")"
version="$(git -C "$root" describe --tags --always 2>/dev/null || echo "$default_version")"
short="${RADARVIEW_VERSION:-$default_version}"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>net.radarview.app</string>
    <key>CFBundleName</key><string>RadarView</string>
    <key>CFBundleDisplayName</key><string>RadarView</string>
    <key>CFBundleExecutable</key><string>RadarView</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${short}</string>
    <key>CFBundleVersion</key><string>${version}</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.weather</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSRequiresAquaSystemAppearance</key><false/>
    <key>UTImportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key><string>org.hdfgroup.hdf5</string>
            <key>UTTypeDescription</key><string>HDF5 file</string>
            <key>UTTypeConformsTo</key><array><string>public.data</string></array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array><string>h5</string><string>hdf5</string><string>hdf</string></array>
            </dict>
        </dict>
    </array>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>ODIM HDF5 radar volume</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key><array><string>org.hdfgroup.hdf5</string></array>
            <key>CFBundleTypeExtensions</key>
            <array><string>h5</string><string>hdf5</string><string>hdf</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST

codesign --force --deep -s - "$app"
echo "$app"
