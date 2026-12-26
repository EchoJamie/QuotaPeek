#!/usr/bin/env python3
"""核对发布标签，并从 CHANGELOG.md 生成 Release 说明。"""

import argparse
import pathlib
import plistlib
import re
import subprocess

ROOT = pathlib.Path(__file__).resolve().parent.parent
TAG_PATTERN = re.compile(r"v(\d+)\.(\d+)\.(\d+)")


def git(root, *args):
    return subprocess.check_output(["git", *args], cwd=root, text=True).strip()


def check_version(root, tag):
    if not TAG_PATTERN.fullmatch(tag):
        raise ValueError("发布标签必须为 v主版本.次版本.修订号，例如 v0.1.0")
    with (root / "Resources/Info.plist").open("rb") as source:
        version = plistlib.load(source)["CFBundleShortVersionString"]
    if tag != f"v{version}":
        raise ValueError(f"标签 {tag} 与应用版本 {version} 不一致")
    if git(root, "rev-parse", f"refs/tags/{tag}^{{commit}}") != git(root, "rev-parse", "HEAD"):
        raise ValueError("发布标签没有指向当前提交")
    return version


def changelog_section(root, version):
    """CHANGELOG.md 中与版本号一致的条目正文；缺失或为空时直接报错。"""
    path = root / "CHANGELOG.md"
    if not path.is_file():
        raise ValueError(f"缺少 CHANGELOG.md，无法生成 {version} 的更新记录")
    text = path.read_text(encoding="utf-8")
    pattern = re.compile(rf"^## {re.escape(version)}(?![\d.\-+_A-Za-z])[^\n]*\n(.*?)(?=^## |\Z)", re.S | re.M)
    match = pattern.search(text)
    if not match:
        raise ValueError(f"CHANGELOG.md 中没有 {version} 的条目，请先按发布批次整理更新记录")
    section = match.group(1).strip()
    if not section:
        raise ValueError(f"CHANGELOG.md 中 {version} 的条目为空，请先补充用户可见变化")
    return section


def check_release(root, tag):
    version = check_version(root, tag)
    changelog_section(root, version)
    return version


def generate_notes(root, tag):
    version = check_version(root, tag)
    record = changelog_section(root, version)
    return f"""QuotaPeek {version}，macOS 菜单栏额度工具，支持 Codex、MiniMax、DeepSeek 与 Antigravity。

## 安装

- 下载 `QuotaPeek-{version}.dmg`，打开后将 QuotaPeek 拖入“应用程序”。
- 安装包面向 Apple Silicon，最低部署目标为 macOS 14；不包含 Intel 版本。
- 安装包采用开发者签名，尚未经 Apple 公证。
- `SHA256SUMS.txt` 提供安装包 SHA-256 校验值。
- 首次打开遇到 macOS 提示时，关闭提示框，进入“系统设置 → 隐私与安全性”，找到 QuotaPeek 并点击“仍要打开”，按系统提示完成验证，再点击“打开”。

## 更新记录

{record}

构建提交：`{git(root, 'rev-parse', 'HEAD')}`
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--output", type=pathlib.Path)
    args = parser.parse_args()
    if args.check:
        print(f"版本核对通过：{check_release(ROOT, args.tag)}")
    else:
        notes = generate_notes(ROOT, args.tag)
        if args.output:
            args.output.write_text(notes, encoding="utf-8")
        else:
            print(notes)


if __name__ == "__main__":
    main()
