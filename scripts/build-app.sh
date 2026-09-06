#!/bin/bash
set -euo pipefail

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

signing_identity="${QUOTAPEEK_SIGNING_IDENTITY-EDAF5540E35BBA649726925FC5E5B0176BB07AEB}"
signing_options=(--force)
if [ "$signing_identity" != "-" ]; then
    if [[ ! "$signing_identity" =~ ^[[:xdigit:]]{40}$ ]]; then
        printf 'QUOTAPEEK_SIGNING_IDENTITY 配置格式无效。\n' >&2
        exit 1
    fi
    signing_identity="$(printf '%s' "$signing_identity" | tr '[:lower:]' '[:upper:]')"
    identities="$(security find-identity -p codesigning)"
    selected_identity="$(printf '%s\n' "$identities" | awk -v identity="$signing_identity" '$2 == identity && /"(Apple Development|Developer ID Application):/ { print; exit }')"
    if [ -z "$selected_identity" ]; then
        printf '所需构建身份不可用：%s。\n' "$signing_identity" >&2
        exit 1
    fi
    if [[ "$selected_identity" == *'"Developer ID Application:'* ]]; then
        signing_options+=(--timestamp --options runtime)
    fi
else
    printf '已选择本地检查模式。\n' >&2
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
codesign "${signing_options[@]}" --sign "$signing_identity" --identifier com.jamie.quotapeek "$app_path"
codesign --verify --strict "$app_path"
printf '已构建：%s\n' "$app_path"
