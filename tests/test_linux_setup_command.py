"""App 给 Linux 设备的同步配置命令（SyncSetupService.linuxSetupCommand）：

这段命令是用户粘贴进终端运行的。下载采集器失败时不能写配置、装定时任务（否则之后每轮同步都报
“生成快照失败”，看不出是下载的问题），也不能用 exit（会把用户的终端关掉）。
"""

import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "Tokei" / "Sources" / "Tokei" / "SyncSetupService.swift"


def setup_command(remote="git@example.com:me/sync.git"):
    """把 Swift 多行字符串还原成 App 实际给出的命令文本。"""
    text = SOURCE.read_text(encoding="utf-8")
    body = re.search(r'static func linuxSetupCommand\(remote: String\) -> String \{.*?return """\n(.*?)\n\s*"""',
                     text, re.S).group(1)
    url = re.search(r'collectorDownloadURL = "([^"]+)"', text).group(1)
    lines = [line[8:] if line.startswith("        ") else line.lstrip(" ") for line in body.split("\n")]
    joined = "\n".join(lines)
    out, i = [], 0
    while i < len(joined):
        ch = joined[i]
        if ch == "\\" and i + 1 < len(joined):
            nxt = joined[i + 1]
            if nxt == "\n":            # Swift 行尾反斜杠：两行接成一行
                i += 2
                continue
            if nxt == "n":
                out.append("\n")
            elif nxt == "\\":
                out.append("\\")
            elif nxt == "(":
                end = joined.index(")", i)
                name = joined[i + 2:end]
                out.append({"quotedRemote": "'" + remote + "'", "collectorDownloadURL": url}[name])
                i = end + 1
                continue
            else:
                raise AssertionError(f"没处理的转义 \\{nxt}")
            i += 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _tool(directory, name, body):
    path = Path(directory) / name
    path.write_text("#!/bin/sh\n" + body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)


class LinuxSetupCommandTests(unittest.TestCase):
    def run_setup(self, curl_ok):
        work = tempfile.mkdtemp()
        home = Path(work) / "home"
        home.mkdir()
        fake = Path(work) / "bin"
        fake.mkdir()
        log = Path(work) / "crontab.log"
        _tool(fake, "curl", ('out=""; while [ $# -gt 0 ]; do [ "$1" = -o ] && out="$2"; shift; done\n'
                             + ('echo pyz > "$out"\n' if curl_ok else "exit 22\n")))
        _tool(fake, "git", 'for a; do last="$a"; done; mkdir -p "$last/.git"\n')
        _tool(fake, "crontab", f'cat >> "{log}" 2>/dev/null; echo called >> "{log}"\n')
        script = setup_command().replace("/usr/bin/git", str(fake / "git"))
        # 模拟用户在交互终端里粘贴：命令之后还有一句，能执行到说明终端没被 exit 关掉
        result = subprocess.run(["bash", "-c", script + "\necho STILL-HERE"], capture_output=True, text=True,
                                env={"HOME": str(home), "PATH": f"{fake}:/usr/bin:/bin"})
        return result, home / ".tokei", log

    def test_failed_download_stops_without_closing_the_terminal(self):
        result, tokei, log = self.run_setup(curl_ok=False)
        self.assertIn("STILL-HERE", result.stdout, result.stderr)
        self.assertIn("下载 Tokei 采集器失败", result.stderr)
        self.assertFalse((tokei / "config.json").exists())
        self.assertFalse((tokei / "tokei-sync.sh").exists())
        self.assertFalse(log.exists(), "下载失败不该装定时任务")

    def test_successful_download_writes_config_and_schedule(self):
        result, tokei, log = self.run_setup(curl_ok=True)
        self.assertIn("STILL-HERE", result.stdout, result.stderr)
        self.assertTrue((tokei / "tokei-collector.pyz").exists())
        self.assertTrue((tokei / "config.json").exists())
        self.assertTrue(os.access(tokei / "tokei-sync.sh", os.X_OK))
        self.assertIn("tokei-sync.sh", log.read_text())


if __name__ == "__main__":
    unittest.main()
