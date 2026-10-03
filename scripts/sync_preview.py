"""Preview upstream merge without changing source branches/index/working files.

Default: query upstream/main live, fetch its object if missing (no ref destination).
--offline: inspect the existing local --ref; --dry-run: no worktree or fetch.
Worktree registration temporarily writes Git metadata; cleanup removes only ours.
Uncommitted edits are intentionally excluded. No project code is executed.
"""
import argparse
import json
import re
import signal
import subprocess
import tempfile
from pathlib import Path

SHA = re.compile(r"^[0-9a-f]{40}(?:[0-9a-f]{24})?$")
SAFE_CONFIG = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
               "-c", "rerere.enabled=false", "-c", "gc.auto=0",
               "-c", "merge.autoStash=false", "-c", "commit.gpgSign=false"]


def git(repo, *args, check=True):
    result = subprocess.run(["git", "--no-optional-locks", *SAFE_CONFIG, "-C", str(repo), *args],
                            capture_output=True, text=True, errors="replace", timeout=90)
    if check and result.returncode:
        # Remote URLs / transport errors may include credentials. Do not echo them.
        raise RuntimeError(f"git {args[0]} failed (exit {result.returncode})")
    return result


def conflict_blocks(data):
    return sum(line.startswith(b"<<<<<<< ") for line in data.splitlines())


def local_refs(repo):
    return git(repo, "for-each-ref", "--format=%(refname) %(objectname)").stdout


def is_registered(lines, path):
    return any(line.startswith("worktree ") and Path(line[9:]).resolve() == path.resolve()
               for line in lines)


def preview(args):
    if args.ref.startswith("-") or args.remote.startswith("-"):
        raise RuntimeError("reference/remote must not be an option")
    repo = Path(args.repo).resolve()
    head = git(repo, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
    refs_before = local_refs(repo)
    report = {"head": head, "uncommitted_excluded": bool(git(repo, "status", "--porcelain").stdout),
              "dry_run": args.dry_run, "offline": args.offline, "conflicts": []}
    if args.offline:
        target = git(repo, "rev-parse", "--verify", args.ref + "^{commit}").stdout.strip()
        report["source"] = args.ref
    else:
        remote = git(repo, "ls-remote", args.remote, "refs/heads/main").stdout.split()
        if not remote or not SHA.fullmatch(remote[0]):
            raise RuntimeError("upstream main did not resolve to a commit")
        target = remote[0]
        report["source"] = args.remote + "/main (live)"
    report["upstream"] = target
    available = git(repo, "cat-file", "-e", target + "^{commit}", check=False).returncode == 0
    if not available and not args.dry_run:
        # Using a URL instead of the configured remote name avoids updating
        # remote-tracking refs via remote.<name>.fetch. Never print this value.
        remote_url = git(repo, "remote", "get-url", args.remote).stdout.strip()
        git(repo, "fetch", "--no-tags", "--no-write-fetch-head", remote_url, target)
        available = True
    report["target_object_available"] = available
    if available:
        report["upstream_commits"] = git(repo, "log", "--format=%h %s", head + ".." + target).stdout.splitlines()
        report["upstream_files"] = git(repo, "diff", "--name-status", head + "..." + target).stdout.splitlines()
    if args.dry_run:
        report["refs_unchanged"] = local_refs(repo) == refs_before
        return report
    # Refuse external merge drivers and checkout filters rather than run them.
    for pattern in (r"^merge\..*\.driver$", r"^filter\..*\.(smudge|process|clean)$"):
        drivers = git(repo, "config", "--get-regexp", pattern, check=False)
        if drivers.returncode == 0 and drivers.stdout.strip():
            raise RuntimeError("custom merge driver/filter configured; preview refuses external commands")
    with tempfile.TemporaryDirectory(prefix="tokei-sync-preview-") as tmp:
        worktree = Path(tmp, "checkout").resolve()
        try:
            git(repo, "worktree", "add", "--detach", str(worktree), head)
            merge = git(worktree, "merge", "--no-commit", "--no-ff", target, check=False)
            names = git(worktree, "diff", "--name-only", "--diff-filter=U", "-z").stdout.split("\0")
            for name in filter(None, names):
                path = worktree / name
                # Symlink conflicts must not cause reads outside the temp tree.
                blocks = conflict_blocks(path.read_bytes()) if path.is_file() and not path.is_symlink() else 0
                report["conflicts"].append({"file": name, "blocks": blocks})
            report["merge_exit"] = merge.returncode
            if merge.returncode and not report["conflicts"]:
                raise RuntimeError(f"trial merge failed without content conflicts (exit {merge.returncode})")
        finally:
            registered = git(repo, "worktree", "list", "--porcelain").stdout.splitlines()
            if is_registered(registered, worktree):
                # Exactly the generated path, never prune/remove other worktrees.
                git(repo, "worktree", "remove", "--force", str(worktree))
            remaining = git(repo, "worktree", "list", "--porcelain").stdout.splitlines()
            if is_registered(remaining, worktree):
                raise RuntimeError("generated worktree registration remains after cleanup")
        report["worktree_cleaned"] = True
    report["refs_unchanged"] = local_refs(repo) == refs_before
    if not report["refs_unchanged"]:
        raise RuntimeError("source refs changed during preview; no rollback performed")
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=str(Path(__file__).resolve().parents[1]))
    parser.add_argument("--remote", default="upstream")
    parser.add_argument("--ref", default="upstream/main", help="local reference used only with --offline")
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    def stop(_signum, _frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, stop)
    try:
        result = preview(args)
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 1 if result["conflicts"] else 0
    except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
        print(json.dumps({"error": type(error).__name__ + ": " + str(error)}, ensure_ascii=False))
        return 2
    except KeyboardInterrupt:
        print(json.dumps({"error": "interrupted; generated worktree cleanup attempted"}))
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
