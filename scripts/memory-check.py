#!/usr/bin/env python3
"""在独立演示进程中检查窗口释放、RSS 趋势及原生泄漏报告。"""
import csv
import json
import subprocess
import time
from pathlib import Path

root = Path(__file__).resolve().parent.parent
destination = root / ".build/memory-check"
destination.mkdir(parents=True, exist_ok=True)
binary = root / "dist/QuotaPeek.app/Contents/MacOS/QuotaPeek"
if not binary.is_file():
    raise SystemExit("请先运行 scripts/build-app.sh")
log_path = destination / "app.log"
samples = []
leak_checks = {}
started = time.monotonic()
failure = None

with log_path.open("w", encoding="utf-8") as output:
    process = subprocess.Popen([str(binary), "--demo", "--memory-check"], stdout=output, stderr=output)
    print(f"演示检查进程 PID {process.pid}", flush=True)
    phase = "warmup"
    try:
        while process.poll() is None:
            elapsed = time.monotonic() - started
            if elapsed > 600:
                failure = "内存检查超时"
                break
            log = log_path.read_text(encoding="utf-8", errors="replace")
            if "Memory phase: idle" in log:
                phase = "idle"
            elif "Memory phase: baseline" in log:
                phase = "cycles"
            result = subprocess.run(["ps", "-o", "rss=", "-p", str(process.pid)], capture_output=True, text=True, encoding="utf-8", errors="replace").stdout.strip()
            if result:
                rss = int(result) / 1024
                samples.append({"seconds": round(elapsed, 2), "phase": phase, "rss_mib": round(rss, 2)})
                if rss > 512:
                    failure = "演示进程 RSS 超过 512 MiB"
                    break
            stage = "baseline" if phase == "cycles" else "final" if phase == "idle" else None
            if stage and stage not in leak_checks:
                report = subprocess.run(["leaks", "--noContent", str(process.pid)], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=60)
                (destination / f"leaks-{stage}.txt").write_text(report.stdout + report.stderr, encoding="utf-8")
                mapping = subprocess.run(["vmmap", "-summary", str(process.pid)], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=30)
                (destination / f"vmmap-{stage}.txt").write_text(mapping.stdout + mapping.stderr, encoding="utf-8")
                descriptors = subprocess.run(["lsof", "-p", str(process.pid), "-F", "f"], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=15).stdout
                count = sum(line[1:].isdigit() for line in descriptors.splitlines() if line.startswith("f"))
                footprint = [line.strip() for line in mapping.stdout.splitlines() if line.startswith("Physical footprint")]
                leak_checks[stage] = {"exit_code": report.returncode, "file_descriptors": count, "footprint": footprint}
                print(f"{stage} 原生泄漏扫描完成，退出码 {report.returncode}，文件描述符 {count}", flush=True)
            time.sleep(0.5)
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        failure = str(error)
    finally:
        if process.poll() is None:
            process.kill()
        status = process.wait()

with (destination / "samples.csv").open("w", encoding="utf-8", newline="") as output:
    writer = csv.DictWriter(output, fieldnames=["seconds", "phase", "rss_mib"])
    writer.writeheader()
    writer.writerows(samples)
log = log_path.read_text(encoding="utf-8", errors="replace")
summary = {
    "duration_seconds": round(time.monotonic() - started, 1),
    "peak_rss_mib": max((sample["rss_mib"] for sample in samples), default=0),
    "phases": {
        phase: {"first": values[0], "last": values[-1], "min": min(values), "max": max(values)}
        for phase in ("warmup", "cycles", "idle")
        if (values := [sample["rss_mib"] for sample in samples if sample["phase"] == phase])
    },
    "leaks": leak_checks,
    "lifecycle_passed": "Memory lifecycle: passed" in log,
    "completed": "Memory check: passed" in log,
    "exit_code": status,
    "failure": failure,
}
(destination / "report.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2), encoding="utf-8")
print(json.dumps(summary, ensure_ascii=False, indent=2), flush=True)
if failure or status != 0 or not summary["completed"] or not summary["lifecycle_passed"]:
    raise SystemExit(1)
if len(leak_checks) != 2 or any(check["exit_code"] != 0 for check in leak_checks.values()):
    raise SystemExit("原生泄漏报告需要检查，不能标记为零泄漏通过")
