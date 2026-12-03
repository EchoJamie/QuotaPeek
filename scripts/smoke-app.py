#!/usr/bin/env python3
"""启动演示模式并导出本应用视图；不读取桌面画面或真实账号。"""
import subprocess
import sys
import time
from pathlib import Path

root = Path(__file__).resolve().parent.parent
binary = root / "dist/QuotaPeek.app/Contents/MacOS/QuotaPeek"
for language, expected_title in [("zh-Hans", "设置"), ("zh-Hant", "設置"), ("en", "Settings"), ("fr", "Settings")]:
    destination = root / ".build/previews" / language
    destination.mkdir(parents=True, exist_ok=True)
    log = root / f".build/preview-export-{language}.log"
    if not binary.is_file():
        raise SystemExit("请先运行 scripts/build-app.sh")

    started = time.time()
    with log.open("w") as output:
        process = subprocess.Popen(
            [str(binary), "-AppleLanguages", f"({language})", "--demo", "--export-preview", str(destination)] + (["--verify-language-switch"] if language == "zh-Hans" else []),
            stdout=output, stderr=output,
        )
        peak_rss = 0
        failure = None
        try:
            deadline = time.monotonic() + 20
            while process.poll() is None:
                if time.monotonic() >= deadline:
                    failure = "启动或渲染超过 20 秒"
                    break
                result = subprocess.run(
                    ["ps", "-o", "rss=", "-p", str(process.pid)], capture_output=True, text=True, check=False,
                ).stdout.strip()
                if result:
                    peak_rss = max(peak_rss, int(result))
                if peak_rss > 512 * 1024:
                    failure = "演示进程的内存占用超过 512 MiB"
                    break
                time.sleep(0.2)
        finally:
            if process.poll() is None:
                process.kill()
            status = process.wait()

    if failure or status != 0:
        print(failure or f"演示进程异常退出：{status}", file=sys.stderr)
        print(f"诊断日志：{log}", file=sys.stderr)
        raise SystemExit(1)
    for kind in ("menu", "menu-empty", "settings", "settings-codex", "settings-minimax", "settings-deepseek", "settings-antigravity", "settings-alerts"):
        for scheme in ("light", "dark"):
            path = destination / f"{kind}-preview-{scheme}.png"
            if not path.is_file() or path.stat().st_mtime < started or path.stat().st_size < 1000:
                raise SystemExit(f"未生成有效的新预览：{path}")
    if language == "zh-Hans" and "Language switching: passed" not in log.read_text():
        raise SystemExit("运行中语言切换检查失败")
    if "Menu fits: passed" not in log.read_text():
        raise SystemExit("默认额度面板仍存在溢出")
    if "Status bar unpin: passed" not in log.read_text():
        raise SystemExit("状态栏取消固定检查失败")
    if "Status bar values: passed" not in log.read_text():
        raise SystemExit("实际状态栏控件与数字切换验证失败")
    if "Preview localization: " + expected_title not in log.read_text():
        raise SystemExit(f"语言未正确匹配：{language}，详见 {log}")
    print(f"{language} 启动、语言匹配与视图导出通过：13 张预览；采样峰值 RSS {peak_rss / 1024:.1f} MiB")

reorder_log = root / ".build/reorder-selftest.log"
reorder_log.parent.mkdir(parents=True, exist_ok=True)
try:
    result = subprocess.run([str(binary), "--demo", "--verify-reorder"],
        capture_output=True, text=True, timeout=30)
except subprocess.TimeoutExpired as expired:
    raise SystemExit(f"排序自验未在 30 秒内结束：{(expired.stdout or '')[-400:]}")
if "Reorder drag: passed" not in result.stdout:
    raise SystemExit(f"真实菜单面板长按拖拽排序自验失败：{result.stdout[-400:]} {result.stderr[-400:]}")
print("真实菜单面板长按拖拽排序自验通过")
