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
staging_dir="$(mktemp -d "${TMPDIR:-/tmp}/quotapeek-dmg.XXXXXX")"
trap 'rm -rf "$staging_dir"' EXIT
ditto "$app_path" "$staging_dir/QuotaPeek.app"
ln -s /Applications "$staging_dir/Applications"
hdiutil create -volname QuotaPeek -srcfolder "$staging_dir" -format UDZO -ov "$dmg_path"
hdiutil verify "$dmg_path"
printf '已打包：%s\n' "$dmg_path"
