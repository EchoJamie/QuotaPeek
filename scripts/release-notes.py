#!/usr/bin/env python3
"""核对发布标签，并从 Git 历史生成 Release 说明。"""

import argparse
import html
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


def generate_notes(root, tag):
    version = check_version(root, tag)
    current = tuple(map(int, TAG_PATTERN.fullmatch(tag).groups()))
    tags = git(root, "tag", "--merged", "HEAD").splitlines()
    candidates = [value for value in tags if TAG_PATTERN.fullmatch(value)
                  and tuple(map(int, TAG_PATTERN.fullmatch(value).groups())) < current]
    previous = max(candidates, key=lambda value: tuple(map(int, TAG_PATTERN.fullmatch(value).groups())), default=None)
    revision = f"{previous}..{tag}" if previous else tag
    commits = git(root, "log", "--no-merges", "--format=%h %s", revision).splitlines()
    changes = []
    for commit in commits:
        sha, subject = commit.split(" ", 1)
        subject = re.sub(r"([\\`*_\[\]])", r"\\\1", html.escape(subject))
        changes.append(f"- {subject} (`{sha}`)")
    comparison = f"相对 {previous} 的提交变更" if previous else "首个版本的提交记录"
    return f"""QuotaPeek {version}，macOS 菜单栏额度工具，支持 Codex、MiniMax 与 DeepSeek。

## 安装

- 下载 `QuotaPeek-{version}.dmg`，打开后将 QuotaPeek 拖入“应用程序”。
- 安装包面向 Apple Silicon，最低部署目标为 macOS 14；不包含 Intel 版本。
- 安装包采用开发者签名，尚未经 Apple 公证。
- `SHA256SUMS.txt` 提供安装包 SHA-256 校验值。
- 首次打开遇到 macOS 提示时，关闭提示框，进入“系统设置 → 隐私与安全性”，找到 QuotaPeek 并点击“仍要打开”，按系统提示完成验证，再点击“打开”。

## 更新记录

{comparison}，根据 Git 提交标题自动生成：

{chr(10).join(changes) or '- 此版本没有独立的非合并提交。'}

构建提交：`{git(root, 'rev-parse', 'HEAD')}`
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--output", type=pathlib.Path)
    args = parser.parse_args()
    if args.check:
        print(f"版本核对通过：{check_version(ROOT, args.tag)}")
    else:
        notes = generate_notes(ROOT, args.tag)
        if args.output:
            args.output.write_text(notes, encoding="utf-8")
        else:
            print(notes)


if __name__ == "__main__":
    main()
