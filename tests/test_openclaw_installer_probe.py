"""只跑 install.sh 里检测解压库的那一段，并用一个不会真装东西的假 python3 顶替。"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

BASH = shutil.which("bash") or ""
INSTALLER_RUNS_HERE = bool(BASH) and os.name == "posix"
INSTALL_SH = Path(__file__).resolve().parents[1] / "install.sh"

STUB_BODY = """#!{interpreter}
import json, os, sys
with open(os.environ["PROBE_LOG"], "a") as sink:
    sink.write(json.dumps(sys.argv[1:]) + "\\n")
raise SystemExit(int(os.environ["PROBE_EXIT"]))
"""


def probe_section():
    text = INSTALL_SH.read_text()
    begin = text.index("# 4.")
    return text[begin:text.index("# 5.", begin)]


@unittest.skipUnless(INSTALLER_RUNS_HERE, "install.sh needs bash on a POSIX system")
class InstallerDecoderProbeTests(unittest.TestCase):
    def probe(self, python_exit):
        section = probe_section()
        with tempfile.TemporaryDirectory() as scratch:
            folder = Path(scratch)
            stub = folder / "python3"
            stub.write_text(STUB_BODY.format(interpreter=sys.executable))
            stub.chmod(0o700)
            log = folder / "calls.jsonl"
            env = dict(os.environ, PATH=str(folder), PROBE_LOG=str(log), PROBE_EXIT=str(python_exit),
                       TOKEI_DIR=str(folder / "tokei"))
            run = subprocess.run([BASH, "-c", section], env=env, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, text=True, timeout=5)
            invocations = [json.loads(row) for row in log.read_text().splitlines()]
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(len(invocations), 1, "probe must never launch pip installation")
        self.assertNotIn("--break-system-packages", section)
        return run.stdout

    def test_decoder_already_present_skips_installation(self):
        self.assertIn("已可用", self.probe(0))

    def test_absent_decoder_only_prints_a_venv_hint(self):
        printed = self.probe(1)
        for fragment in ("-m venv", "venv/bin/python", "暂时跳过"):
            self.assertIn(fragment, printed)


if __name__ in ("__main__",):
    raise SystemExit(unittest.main())
