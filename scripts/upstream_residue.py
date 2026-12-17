#!/usr/bin/env python3
"""统计仓库里还剩多少行是上游（cclank/tokei）写的。

判断办法：对每个受版本管理的文本文件做 `git blame`，某一行最后改动它的提交如果属于上游历史
（即 UPSTREAM_TIP 能走到的提交），这一行就算上游残留。二进制文件看最后一次改动它的提交。
没有内容的行不算（谁写都一样）：空行、只有括号和标点的行、单纯的 import 行、shebang、
独占一行的语言关键字（else、fi、done、return、pass 等）、Markdown 代码块框线 / 分隔线 /
表格分隔行 / 只有标签的 HTML、Swift 与 SwiftUI 规定的固定写法（var body、@main、main()、
单独一行的特性标记等）。规则见 is_trivial()。

用法：
  python3 scripts/upstream_residue.py              按文件列出残留行数（多的在前）
  python3 scripts/upstream_residue.py --summary    只看总数
  python3 scripts/upstream_residue.py --write-baseline   重新记基线（只在残留减少后用）
  python3 scripts/upstream_residue.py --check      和基线比：任何文件残留变多、或出现新的残留文件就失败

基线 `scripts/upstream_residue_baseline.json` 只许减不许增，全部清零即去上游化完成。
"""
import argparse
import json
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# 最后一次合并进来的上游提交（v1.0.59 之后的上游 main）。从这里起不再合并上游。
UPSTREAM_TIP = "efce938073467f3fec10393ed31e7327fd25ae12"
BASELINE = ROOT / "scripts" / "upstream_residue_baseline.json"
# 第三方开源代码（自带许可证，不是上游作者写的），不计入。
# 第三方原件，不是上游作者写的：CZstd 是 Meta 的 zstd 解压库（BSD 许可）；
# github-mark.png 是 GitHub 官方发布的 Octocat 标志图（商标素材，只能原样使用，不能重绘）。
THIRD_PARTY = ("Tokei/Sources/CZstd/", "Tokei/Sources/Tokei/Resources/github-mark.png")
BINARY_SUFFIXES = {".png", ".jpg", ".jpeg", ".gif", ".icns", ".ico", ".pdf", ".ttf", ".otf",
                   ".woff", ".woff2", ".mp4", ".mov", ".mp3", ".m4a", ".wav", ".aiff", ".dmg", ".zip", ".zst", ".zstd", ".sqlite", ".db"}


_PUNCT_ONLY = re.compile(r"^[\s{}()\[\];,]*$")
_IMPORT = re.compile(r"^(@testable\s+)?import\s+[\w.]+$"
                     r"|^from\s+[\w.]+\s+import\s+[\w.]+(\s*,\s*[\w.]+)*$"
                     r"|^#!\S+(\s+\S+)?$")
# Markdown 纯排版：代码块上下框线（可带语言名）、分隔线、表格分隔行、只有标签没有文字的 HTML
_MARKDOWN = re.compile(r"^```[\w+-]*$|^-{3,}$|^\|?(\s*:?-{3,}:?\s*\|)+\s*:?-{0,}:?\s*$"
                       r"|^</?(p|details|div|br)(\s+[\w-]+=\"[^\"]*\")*\s*/?>$")
# Swift 语言和 SwiftUI / AppKit 规定的固定写法：整行内容由框架决定，没有作者的选择
_SWIFT_IDIOMS = re.compile(r"^(var body: some View \{|@main|static func main\(\)( throws)? \{"
                           r"|@(ViewBuilder|MainActor|propertyWrapper|discardableResult|objc)"
                           r"|var wrappedValue: Value \{|_modify \{|///"
                           r"|(ZStack|VStack|HStack|Group|LazyVStack|LazyHStack) \{"
                           r"|DispatchQueue\.main\.async \{|(let app =|_ =) NSApplication\.shared"
                           r"|extension View \{|Spacer\((minLength: 0)?\))$")
_KEYWORDS = {"} else {", "else {", "else:", "else", "fi", "done", "esac", "then", "do", "return",
             "pass", "break", "continue", "default:", "try:", "finally:", "end"}


def is_trivial(line):
    """这一行没有作者内容：空行、纯括号标点、单纯 import、shebang、独占一行的关键字。"""
    text = line.strip()
    return bool(_PUNCT_ONLY.match(text) or _IMPORT.match(text) or _MARKDOWN.match(text)
                or _SWIFT_IDIOMS.match(text) or text in _KEYWORDS)


def git(*args):
    return subprocess.run(["git", "-C", str(ROOT), *args], check=True,
                          capture_output=True, text=True).stdout


def upstream_commits():
    return set(git("rev-list", UPSTREAM_TIP).split())


def tracked_files():
    return [f for f in git("ls-files", "-z").split("\0") if f and (ROOT / f).is_file()
            and not (ROOT / f).is_symlink() and not f.startswith(THIRD_PARTY)]


def residue_of(path, upstream):
    if Path(path).suffix.lower() in BINARY_SUFFIXES:
        last = git("log", "-1", "--format=%H", "--", path).strip()
        return 1 if last in upstream else 0
    out = subprocess.run(["git", "-C", str(ROOT), "blame", "--porcelain", "--", path],
                         capture_output=True, text=True, errors="replace")
    if out.returncode != 0:
        return 0
    count = 0
    current = None
    for line in out.stdout.splitlines():
        if line.startswith("\t"):
            # 内容行（前面一个制表符），归属于紧挨着的头部行记下的提交
            if current in upstream and not is_trivial(line[1:]):
                count += 1
            current = None
            continue
        # 每行内容前的头部以 40 位提交号开头：<sha> <原行号> <现行号> [<本组行数>]
        head = line.split(" ", 1)[0]
        if len(head) == 40 and line.count(" ") >= 2:
            current = head
    return count


def measure():
    upstream = upstream_commits()
    files = tracked_files()
    with ThreadPoolExecutor(max_workers=8) as pool:
        counts = pool.map(lambda f: residue_of(f, upstream), files)
    return {f: c for f, c in zip(files, counts) if c}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--summary", action="store_true")
    ap.add_argument("--write-baseline", action="store_true")
    ap.add_argument("--check", action="store_true")
    args = ap.parse_args()

    current = measure()
    total = sum(current.values())

    if args.write_baseline:
        BASELINE.write_text(json.dumps(dict(sorted(current.items())), ensure_ascii=False, indent=1) + "\n")
        print(f"基线已更新：{len(current)} 个文件，{total} 行上游残留")
        return 0

    if args.check:
        baseline = json.loads(BASELINE.read_text())
        problems = []
        for f, c in sorted(current.items()):
            before = baseline.get(f)
            if before is None:
                problems.append(f"{f}: 新出现 {c} 行上游残留（新文件不能从上游代码复制）")
            elif c > before:
                problems.append(f"{f}: 上游残留从 {before} 行增加到 {c} 行")
        if problems:
            print("上游残留只许减不许增：\n" + "\n".join(problems))
            return 1
        shrunk = sum(baseline.values()) - total
        print(f"通过：{total} 行上游残留（基线 {sum(baseline.values())}）"
              + (f"；已减少 {shrunk} 行，可运行 --write-baseline 更新基线" if shrunk > 0 else ""))
        return 0

    print(f"上游残留：{len(current)} 个文件，{total} 行")
    if not args.summary:
        for f, c in sorted(current.items(), key=lambda kv: -kv[1]):
            print(f"{c:7d}  {f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
