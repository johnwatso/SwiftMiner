#!/usr/bin/env bash
# Refresh the checked-in menu bar, WebUI, website and Safari icons from the Mac app icon.
set -euo pipefail
cd "$(dirname "$0")/.."

ictool="${DEVELOPER_DIR:-$(xcode-select -p)}/../Applications/Icon Composer.app/Contents/Executables/ictool"
[[ -x "$ictool" ]] || { echo "Select Xcode 27 or later with Icon Composer." >&2; exit 1; }
command -v cwebp >/dev/null || { echo "Install WebP tools (brew install webp)." >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
site=Website/public
landing=$site/assets/landing

xcrun swift scripts/export_menu_bar_icons.swift

# Downsample the full render so thin glass highlights stay smooth at favicon sizes.
for appearance in Default Dark; do
    "$ictool" SwiftMiner.icon --export-image --platform macOS --design-generation 27 \
        --rendition "$appearance" --width 1024 --height 1024 --scale 1 \
        --output-file "$work/render.png" >/dev/null
    # Convert Display P3 before web encoding so untagged WebP colours match the PNGs.
    sips -m "/System/Library/ColorSync/Profiles/sRGB Profile.icc" "$work/render.png" \
        --out "$work/$appearance.png" >/dev/null
done

resize_icon() {
    sips -Z "$1" "$work/${3:-Default}.png" --out "$2" >/dev/null
}

resize_icon 152 "$landing/web-logo-light.png"
resize_icon 152 "$landing/web-logo-dark.png" Dark
cp "$landing/web-logo-light.png" "$landing/web-logo-dark.png" Sources/SwiftMiner/WebAssets/
# Transparent layers for the Web Dashboard loading illustration.
for layer in pickaxe gem; do
    cwebp -quiet -q 95 -sharp_yuv -resize 480 480 "SwiftMiner.icon/Assets/$layer.png" \
        -o "Sources/SwiftMiner/WebAssets/loading-$layer.webp"
done
resize_icon 96 Sources/SwiftMinerSafariExtension/Resources/swiftminer-icon.png
resize_icon 16 "$site/favicon-16x16.png"
resize_icon 32 "$site/favicon-32x32.png"
resize_icon 180 "$site/apple-touch-icon.png"
resize_icon 192 "$site/icon-192.png"
resize_icon 512 "$site/icon-512.png"
resize_icon 256 "$work/help.png"
cwebp -quiet -q 95 -sharp_yuv "$work/help.png" -o "$landing/swiftminer-icon.webp"
cwebp -quiet -q 95 -sharp_yuv "$work/Default.png" -o "$landing/app-icon-light.webp"
