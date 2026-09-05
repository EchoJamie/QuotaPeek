#!/bin/bash
set -euo pipefail

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"
"$project_root/scripts/build-icon.sh"
swift build -c release
binary_dir="$(swift build -c release --show-bin-path)"
app_path="$project_root/dist/QuotaPeek.app"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
cp "$binary_dir/QuotaPeek" "$app_path/Contents/MacOS/QuotaPeek"
cp "$project_root/Resources/Info.plist" "$app_path/Contents/Info.plist"
cp "$project_root/Resources/AppIcon.icns" "$app_path/Contents/Resources/AppIcon.icns"
cp -R "$binary_dir/QuotaPeek_QuotaPeekCore.bundle" "$app_path/Contents/Resources/"
cp -R "$binary_dir/QuotaPeek_QuotaPeek.bundle" "$app_path/Contents/Resources/"
cp -R "$project_root/Resources/en.lproj" "$project_root/Resources/zh-Hans.lproj" "$project_root/Resources/zh-Hant.lproj" "$app_path/Contents/Resources/"
codesign --force --sign - --identifier com.jamie.tokenplanbar "$app_path"
codesign --verify --strict "$app_path"
printf '已构建：%s\n' "$app_path"
