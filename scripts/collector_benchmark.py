#!/usr/bin/env python3
"""Synthetic WorkBuddy scanner benchmark, never a full collector run.

Each worker has a fresh temporary HOME and all live quota switches disabled.
--compare-head compares the checkout to HEAD in independent synthetic trees.
Logical stream bytes are measured; they are not physical disk reads or energy.
"""
import argparse
import builtins
import importlib.util
import json
import os
from pathlib import Path
import resource
import subprocess
import sys
import tempfile
import time
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


class Reader:
    def __init__(self, stream, counter, label):
        self.stream, self.counter, self.label = stream, counter, label
    def __getattr__(self, name):
        return getattr(self.stream, name)
    def __enter__(self):
        self.stream.__enter__()
        return self
    def __exit__(self, *args):
        return self.stream.__exit__(*args)
    def count(self, value):
        self.counter[self.label] += len(value)  # ASCII synthetic input only.
        return value
    def read(self, *args):
        return self.count(self.stream.read(*args))
    def readline(self, *args):
        return self.count(self.stream.readline(*args))
    def __iter__(self):
        for line in self.stream:
            yield self.count(line)


def worker(source, home, scenario):
    # Do not allow this internal entry point to accidentally target a real HOME.
    marker = home / ".synthetic-tokei-benchmark"
    if not marker.is_file() or Path(os.environ.get("HOME", "")).resolve() != home.resolve():
        raise RuntimeError("Worker requires the marked synthetic HOME")
    def audit(event, args):
        if event == "socket.connect":
            raise RuntimeError("Benchmark forbids network")
    sys.addaudithook(audit)
    spec = importlib.util.spec_from_file_location("benchmark_collector", source)
    usage = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(usage)  # __main__ collection is never called.
    log_root = home / ".workbuddy/projects"
    counts = {"logs": 0, "cache_and_ledger": 0}
    log_opens = set()
    original_open = builtins.open
    original_write = usage._write_sharded_scan_cache
    writes = 0
    def counted_open(path, mode="r", *args, **kwargs):
        stream = original_open(path, mode, *args, **kwargs)
        if isinstance(path, (str, os.PathLike)) and "r" in mode:
            label = "logs" if str(path).startswith(str(log_root)) else "cache_and_ledger"
            if label == "logs": log_opens.add(str(path))
            return Reader(stream, counts, label)
        return stream
    def counted_write(cache):
        nonlocal writes
        writes += 1
        return original_write(cache)
    start = time.perf_counter()
    with mock.patch("builtins.open", counted_open), \
         mock.patch.object(usage, "_write_sharded_scan_cache", counted_write):
        cache = usage._load_scan_cache()
        result = usage.scan_workbuddy(usage.range_bounds(), cache)
        usage._save_scan_cache(cache)
        usage.ledger_flush()
        usage._save_scan_cache(cache)  # The same two-phase save used by compute.
    rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    rss_bytes = rss if sys.platform == "darwin" else rss * 1024
    return {"scenario": scenario, "seconds": round(time.perf_counter() - start, 4),
            "peak_rss_mib": round(rss_bytes / 2**20, 2), "logical_read_bytes": counts,
            "log_files_opened": len(log_opens), "sharded_save_calls": writes,
            "tokens": usage.token_total(result["ranges"]["all"])}


def synthetic_event(file_index, record_index):
    return {"type": "message", "id": f"event-{record_index}",
            "sessionId": f"fixture-{file_index}", "timestamp": "2026-10-03T12:00:00+08:00",
            "message": {"usage": {"input_tokens": 100, "output_tokens": 20,
                                     "total_tokens": 120}},
            "providerData": {"requestModelName": "unknown-synthetic-model"}}


def benchmark(source, files, records):
    with tempfile.TemporaryDirectory(prefix="tokei-synthetic-benchmark-") as directory:
        home = Path(directory)
        (home / ".synthetic-tokei-benchmark").write_text("synthetic")
        logs = home / ".workbuddy/projects"
        paths = []
        for index in range(files):
            path = logs / f"project-{index}" / "session.jsonl"
            path.parent.mkdir(parents=True)
            with path.open("w") as stream:
                for record in range(records):
                    stream.write(json.dumps(synthetic_event(index, record), separators=(",", ":")) + "\n")
            paths.append(path)
        size = sum(path.stat().st_size for path in paths)
        environment = dict(os.environ)
        for key in list(environment):
            if key.startswith("TOKEI_") or key in ("GROK_HOME", "KIMI_CODE_HOME", "KIMI_SHARE_DIR",
                    "QWEN_RUNTIME_DIR", "MIMOCODE_HOME", "XDG_DATA_HOME", "APPDATA", "LOCALAPPDATA"):
                environment.pop(key)
        environment.update(HOME=directory, USERPROFILE=directory, TOKEI_CACHE_DIR=directory + "/cache")
        for name in ("CODEX_LIVE_QUOTA", "GROK_LIVE_QUOTA", "KIMI_LIVE_QUOTA", "QWENWORK_QUOTA",
                     "CURSOR_QUOTA", "GROK_BOT_QUOTA", "ZED_QUOTA", "SUB2API_QUOTA", "ZAI_QUOTA",
                     "ANTIGRAVITY_QUOTA", "DEVIN_QUOTA", "MINIMAX_QUOTA"):
            environment["TOKEI_" + name] = "0"
        rows = []
        for scenario in ("cold", "hot", "append_one", "delete_one"):
            if scenario == "append_one":
                with paths[0].open("a") as stream:
                    stream.write(json.dumps(synthetic_event(0, records), separators=(",", ":")) + "\n")
            if scenario == "delete_one":
                paths[-1].unlink()  # Only a file generated in this temporary tree.
            result = subprocess.run([sys.executable, str(Path(__file__).resolve()),
                "--worker", str(source), str(home), scenario], env=environment,
                capture_output=True, text=True, timeout=180)
            if result.returncode:
                raise RuntimeError("Synthetic worker failed: " + result.stderr[-2000:])
            rows.append(json.loads(result.stdout))
        return {"files": files, "records_per_file": records, "fixture_bytes": size, "results": rows}


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--worker":
        print(json.dumps(worker(Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4])))
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--files", type=int, default=224)
    parser.add_argument("--records", type=int, default=2200)
    parser.add_argument("--compare-head", action="store_true")
    args = parser.parse_args()
    if not (1 <= args.files <= 2000 and 1 <= args.records <= 20000):
        parser.error("Use 1..2000 files and 1..20000 records per file")
    output = {}
    with tempfile.TemporaryDirectory(prefix="tokei-benchmark-source-") as directory:
        if args.compare_head:
            baseline = subprocess.run(["git", "show", "HEAD:usage.30s.py"], cwd=ROOT,
                                      check=True, capture_output=True).stdout
            source = Path(directory) / "baseline.py"
            source.write_bytes(baseline)
            output["HEAD"] = benchmark(source, args.files, args.records)
        output["working_tree"] = benchmark(ROOT / "usage.30s.py", args.files, args.records)
    print(json.dumps(output, indent=2))


if __name__ == "__main__":
    main()
