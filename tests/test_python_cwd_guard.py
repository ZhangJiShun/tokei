"""同步、安装相关的 shell 片段里，以 `python3 -c` / `python3 -`（读标准输入）运行的 Python 不能从当前目录导入模块。

这两种运行方式会把当前目录放在模块搜索路径最前面；同步脚本、安装脚本常在同步仓库里运行，别的设备推上来的
json.py、signal.py 会盖掉标准库被执行。要么加 `-I`，要么脚本第一句先把当前目录移出 sys.path
（需要用户目录里装的包时，例如检测 zstandard）。直接运行 .pyz 不受影响（搜索路径第一项是压缩包本身）。

App 里用参数数组拼出的启动代码（UsageFeedLoader、SyncGitTransaction）由 test_collector_launcher 实际运行检查。
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FILES = [ROOT / "install.sh", ROOT / "README.md", ROOT / "Tokei" / "Sources" / "Tokei" / "SyncSetupService.swift",
         *sorted((ROOT / "skills").glob("*.md"))]
RUN = re.compile(r"\bpython3((?:\s+-[A-Za-z]+)*)\s+(-c\b|-(?=\s|$))")
FILTER = 'sys.path[:] = [p for p in sys.path if p not in ("", ".")]'


class PythonIgnoresCurrentDirectory(unittest.TestCase):
    def test_inline_python_cannot_import_from_the_current_directory(self):
        problems = []
        for path in FILES:
            lines = path.read_text(encoding="utf-8").splitlines()
            for number, line in enumerate(lines, 1):
                for match in RUN.finditer(line):
                    flags = match.group(1).split()
                    if any(flag.startswith("-") and "I" in flag[1:] for flag in flags):
                        continue
                    following = "\n".join(lines[number:number + 3])
                    if match.group(2) == "-" and FILTER in following:
                        continue
                    problems.append(f"{path.relative_to(ROOT)}:{number}: {line.strip()}")
        self.assertEqual(problems, [], "改成 python3 -I，或在脚本第一句先执行 " + FILTER)


if __name__ == "__main__":
    unittest.main()
