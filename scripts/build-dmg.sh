#!/bin/bash
set -euo pipefail

project_root="$(cd "$(dirname "$0")/.." && pwd)"
"$project_root/scripts/build-app.sh"
app_path="$project_root/dist/QuotaPeek.app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app_path/Contents/Info.plist")"
if [[ ! "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    printf '应用版本号无效：%s（应为数字版本，例如 0.1.0）\n' "$version" >&2
    exit 1
fi
dmg_path="$project_root/dist/QuotaPeek-$version.dmg"
mkdir -p "$project_root/.build" "$project_root/dist"
staging_dir="$(mktemp -d "$project_root/.build/quotapeek-dmg.XXXXXX")"
trap 'rm -rf "$staging_dir"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
staging_dmg="$staging_dir/QuotaPeek-$version.dmg"
staging_root="$staging_dir/root"
mkdir -p "$staging_root"
ditto "$app_path" "$staging_root/QuotaPeek.app"
ln -s /Applications "$staging_root/Applications"
hdiutil create -volname QuotaPeek -srcfolder "$staging_root" -format UDZO -ov "$staging_dmg"
hdiutil verify "$staging_dmg"
mv -f "$staging_dmg" "$dmg_path"
printf '已打包：%s\n' "$dmg_path"
