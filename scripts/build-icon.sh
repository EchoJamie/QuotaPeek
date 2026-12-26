#!/bin/bash
set -euo pipefail

force=false
if [ "${1:-}" = "--force" ]; then
    force=true
fi

project_root="$(cd "$(dirname "$0")/.." && pwd)"
source_png="$project_root/Resources/AppIcon.png"
target_icns="$project_root/Resources/AppIcon.icns"
if [ ! -f "$source_png" ]; then
    printf '缺少源图标：%s\n' "$source_png" >&2
    exit 1
fi
if [ "$force" != true ] && [ -f "$target_icns" ] && [ ! "$source_png" -nt "$target_icns" ]; then
    printf '应用图标已是最新：%s\n' "$target_icns"
    exit 0
fi

mkdir -p "$project_root/.build"
staging_dir="$(mktemp -d "$project_root/.build/quotapeek-icon.XXXXXX")"
iconset="$staging_dir/QuotaPeek.iconset"
staging_icns="$staging_dir/AppIcon.icns"
mkdir -p "$iconset"
trap 'rm -rf "$staging_dir"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$source_png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    retina_size=$((size * 2))
    sips -z "$retina_size" "$retina_size" "$source_png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$staging_icns"
mv -f "$staging_icns" "$target_icns"
printf '已生成应用图标：%s\n' "$target_icns"
