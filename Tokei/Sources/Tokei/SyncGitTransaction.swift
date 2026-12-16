import Foundation

/// 在同步仓库里跑一次「生成本机快照 → 提交 → 变基 → 推送」。规格见 docs/app-spec/sync.md 第 6 节。
///
/// 安全底线：
/// - 只提交、只推送本机自己的快照文件；仓库里有任何别的改动、别的进程留下的 Git 操作现场，都停下不碰。
/// - 不跑仓库里配置的钩子、不签名、不跟推标签；推送的是审计过的那个提交号，而不是 HEAD。
/// - 同一仓库同时只跑一个事务（`.git/tokei-sync.lock`）；拿不到锁立刻放弃。
/// - 不继承任何能把 Git 指向别的仓库、改 Git 配置或弹出交互的环境变量。
struct SyncGitTransaction {
    var repository: String
    var deviceID: String
    var snapshot: SyncCommand

    /// 事务脚本的退出码 → 结果。数值是脚本与监督进程的约定，不能改。
    static let outcomes: [Int32: GitSyncCode] = [
        0: .success, 20: .invalidRepository, 21: .foreignOperation, 22: .detachedHead,
        23: .dirtyRepository, 24: .snapshotFailed, 25: .fetchFailed, 26: .commitFailed,
        27: .rebaseFailed, 28: .recoveryFailed, 29: .pushFailed, 30: .timedOut, 75: .busy,
    ]

    private var gitDirectory: String { (repository as NSString).appendingPathComponent(".git") }
    private var lockPath: String { (gitDirectory as NSString).appendingPathComponent("tokei-sync.lock") }

    func start(completion: @escaping (GitSyncResult) -> Void) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: gitDirectory, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            completion(GitSyncResult(code: .invalidRepository, output: L("同步目录不是普通 Git 仓库：%@", repository)))
            return
        }
        let process = makeProcess()
        DispatchQueue.global(qos: .utility).async {
            let result = Self.run(process)
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func makeProcess() -> Process {
        let script = Self.script(snapshot: snapshot, deviceID: deviceID)
        let shell = ["/bin/zsh", "-f", "-c", script] // -f：不读任何 zsh 启动文件
        let process = Process()
        if let supervisor = snapshot.supervisorExecutable {
            let seconds = Int(min(max(snapshot.transactionTimeout, 1), 3600))
            process.executableURL = URL(fileURLWithPath: supervisor)
            process.arguments = snapshot.supervisorArguments
                + ["-c", Self.supervisorProgram, lockPath, String(seconds)] + shell
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
            process.arguments = ["-k", "-t", "0", lockPath] + shell
        }
        process.currentDirectoryURL = URL(fileURLWithPath: repository, isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        process.environment = Self.environment(from: ProcessInfo.processInfo.environment)
        return process
    }

    private static func run(_ process: Process) -> GitSyncResult {
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return GitSyncResult(code: .unknown, output: error.localizedDescription)
        }
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let status = process.terminationStatus
        let code = outcomes[status] ?? .unknown
        let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty else { return GitSyncResult(code: code, output: text) }
        switch code {
        case .success: return GitSyncResult(code: code, output: L("GitHub 已同步"))
        case .busy: return GitSyncResult(code: code, output: L("另一同步任务正在运行"))
        default: return GitSyncResult(code: code, output: L("同步失败，退出码 %@", status))
        }
    }

    // MARK: 环境

    /// 会把 Git 指到别的仓库、改 Git 配置、换 SSH 或 zsh 启动目录的变量，一律不继承。
    static let strippedVariables: Set<String> = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_PREFIX", "GIT_EXEC_PATH",
        "GIT_SHALLOW_FILE", "GIT_GRAFT_FILE", "GIT_QUARANTINE_PATH", "GIT_CEILING_DIRECTORIES",
        "GIT_DISCOVERY_ACROSS_FILESYSTEM", "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
        "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_ASKPASS",
        "SSH_ASKPASS", "GIT_SSH_VARIANT", "ZDOTDIR", "TOKEI_OPENCODE_GO_API_KEY",
    ]

    /// 绝不交互、不走替换对象、SSH 有超时；同步快照不去查 OpenCode Go 额度。
    static let forcedVariables: [String: String] = [
        "GIT_TERMINAL_PROMPT": "0",
        "GIT_ASKPASS": "/usr/bin/false",
        "SSH_ASKPASS": "/usr/bin/false",
        "SSH_ASKPASS_REQUIRE": "never",
        "GCM_INTERACTIVE": "Never",
        "GIT_EDITOR": "true",
        "GIT_SEQUENCE_EDITOR": "true",
        "GIT_NO_REPLACE_OBJECTS": "1",
        "GIT_SSH_VARIANT": "ssh",
        "GIT_SSH_COMMAND": "/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=15 -o ConnectionAttempts=2"
            + " -o ServerAliveInterval=15 -o ServerAliveCountMax=2",
        "TOKEI_OPENCODE_GO_QUOTA": "0",
    ]

    static func environment(from inherited: [String: String]) -> [String: String] {
        var env = inherited.filter { key, _ in
            !strippedVariables.contains(key)
                && !key.hasPrefix("GIT_CONFIG_KEY_") && !key.hasPrefix("GIT_CONFIG_VALUE_")
        }
        env.merge(forcedVariables) { _, forced in forced }
        return env
    }

    // MARK: 事务脚本

    /// 单引号包住，内部单引号转成 '\''。
    static func shellWord(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// 生成事务脚本（zsh）。快照命令和设备名都作为单引号字面量嵌入，不会被 shell 再解释。
    static func script(snapshot: SyncCommand, deviceID: String) -> String {
        let snapshotLine = ([snapshot.executable] + snapshot.arguments).map(shellWord).joined(separator: " ")
        return #"""
        set -u
        set -o pipefail

        # ---- 基础工具 ----------------------------------------------------------
        die() {
          local code="$1"; shift
          printf 'Tokei sync error: %s\n' "$*" >&2
          exit "$code"
        }

        # 每条 Git 命令都关掉钩子、文件监视、签名、标签跟推、变基连带改分支与自动暂存、镜像推送。
        g() {
          /usr/bin/git \
            -c core.hooksPath=/dev/null \
            -c core.fsmonitor=false \
            -c commit.gpgSign=false \
            -c rebase.updateRefs=false \
            -c rebase.autoStash=false \
            -c push.gpgSign=false \
            -c push.followTags=false \
            -c remote.origin.mirror=false \
            "$@"
        }

        device=\#(shellWord(deviceID))
        own_file=":(icase,literal)${device}.json"
        not_own_file=":(exclude,icase,literal)${device}.json"
        not_finder_junk=":(exclude,icase)*.ds_store"
        top_level_json=":(top,glob)*.json"

        # ---- 1. 仓库自检 --------------------------------------------------------
        git_dir=$(g rev-parse --absolute-git-dir 2>/dev/null) \
          || die 20 "同步目录不是 Git 仓库"
        work_root=$(g rev-parse --show-toplevel 2>/dev/null) \
          || die 20 "读不到同步仓库的工作树"
        work_root=$(cd -- "$work_root" 2>/dev/null && /bin/pwd -P) \
          || die 20 "解析不了同步仓库的工作树路径"
        [ "$work_root" = "$(/bin/pwd -P)" ] \
          || die 20 "同步仓库的工作树指向别的目录（core.worktree），已停止"

        rebase_marker="$git_dir/tokei-sync-rebase"
        audit_list="$git_dir/tokei-sync-audit.$$"
        trap '/bin/rm -f "$audit_list"' EXIT

        # 恢复标记 v2：第 1、2、4 行固定，第 5 行是 40 或 64 位小写十六进制的变基目标。
        marker_is_ours() {
          [ -f "$rebase_marker" ] || return 1
          [ "$(/usr/bin/sed -n '1p' "$rebase_marker" 2>/dev/null)" = "tokei-sync-rebase-v2" ] || return 1
          [ "$(/usr/bin/sed -n '2p' "$rebase_marker" 2>/dev/null)" = "refs/heads/main" ] || return 1
          [ "$(/usr/bin/sed -n '4p' "$rebase_marker" 2>/dev/null)" = "origin/main" ] || return 1
          local onto
          onto=$(/usr/bin/sed -n '5p' "$rebase_marker" 2>/dev/null)
          case "$onto" in
            ''|*[!0-9a-f]*) return 1 ;;
          esac
          [ "${#onto}" -eq 40 ] || [ "${#onto}" -eq 64 ]
        }

        # ---- 2. 别的 Git 操作留下的现场：一律保留、不自动收拾 -------------------
        if [ -d "$git_dir/rebase-merge" ] || [ -d "$git_dir/rebase-apply" ]; then
          if marker_is_ours; then
            die 21 "上次 Tokei 同步的 rebase 没有完成，现场已保留，不会自动放弃，请人工检查同步仓库"
          fi
          die 21 "同步仓库里有未完成的 rebase（不是 Tokei 发起的），已停止，仓库未改动"
        fi
        if [ -f "$rebase_marker" ]; then
          marker_is_ours || die 21 "Tokei 的 rebase 恢复标记格式不对，已停止"
          [ "$(g symbolic-ref --quiet --short HEAD 2>/dev/null || true)" = "main" ] \
            || die 21 "有遗留的 rebase 恢复标记，但当前分支不是 main，已停止"
          /bin/rm -f "$rebase_marker"
        fi
        for pending in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_START; do
          [ ! -e "$(g rev-parse --git-path "$pending")" ] \
            || die 21 "同步仓库里有未完成的 ${pending}，已停止，仓库未改动"
        done
        [ ! -d "$(g rev-parse --git-path sequencer)" ] \
          || die 21 "同步仓库里有未完成的 Git sequencer 操作，已停止，仓库未改动"
        conflicts=$(g ls-files -u) || die 21 "检查不了同步仓库的冲突状态"
        [ -z "$conflicts" ] || die 21 "同步仓库有未解决的冲突，已停止，仓库未改动"

        # ---- 3. 分支与远端 ------------------------------------------------------
        branch=$(g symbolic-ref --quiet --short HEAD 2>/dev/null) \
          || die 22 "同步仓库不在任何分支上（detached HEAD），已停止"
        [ "$branch" = "main" ] || die 22 "同步仓库必须在 main 分支上，现在是 ${branch}"
        g remote get-url origin >/dev/null 2>&1 || die 20 "同步仓库没有 origin 远端"
        g fetch origin main || die 25 "拉取 origin/main 失败"
        g show-ref --verify --quiet refs/remotes/origin/main || die 25 "远端没有 main 分支"

        # ---- 4. 工作区：除本机快照外不许有任何改动 -------------------------------
        must_be_clean() {
          local what="$1" found
          shift
          found=$(g status --porcelain=v1 --untracked-files=all -- . "$@" "$not_finder_junk") \
            || die 23 "检查不了${what}的工作区状态"
          [ -z "$found" ] || die 23 "${what}，同步仓库里有本机快照以外的改动，已停止"
        }
        touched_peers=$(g diff --name-only HEAD -- "$top_level_json" "$not_own_file") \
          || die 23 "检查不了其他设备的快照"
        [ -z "$touched_peers" ] \
          || die 23 "其他设备的快照有未提交的改动，已停止，没有覆盖：$(printf '%s' "$touched_peers" | /usr/bin/tr '\n' ' ')"
        must_be_clean "同步前" "$not_own_file"

        # ---- 5. 待推送历史审计 --------------------------------------------------
        # base..tip 的每个提交：只能有一个父提交，必须改了本机快照，不能改任何别的文件。
        audit_range() {
          local base="$1" tip="$2" commit parents mine others
          g rev-list --reverse "${base}..${tip}" > "$audit_list" || die 23 "读不到本地待推送的提交"
          while IFS= read -r commit; do
            [ -n "$commit" ] || continue
            parents=$(g rev-list --parents -n 1 "$commit" | /usr/bin/awk '{ print NF - 1 }') \
              || die 23 "检查不了本地提交 ${commit}"
            [ "$parents" -eq 1 ] || die 23 "本地待推送历史里有 merge 或根提交，已停止"
            mine=$(g diff-tree --no-commit-id --name-only -r "$commit" -- "$own_file") \
              || die 23 "检查不了本地提交 ${commit} 改的本机快照"
            [ -n "$mine" ] || die 23 "本地待推送的提交没有改本机快照，已停止"
            others=$(g diff-tree --no-commit-id --name-only -r "$commit" -- . "$not_own_file") \
              || die 23 "检查不了本地提交 ${commit} 改的文件"
            [ -z "$others" ] || die 23 "本地待推送的提交改了其他设备的数据，已停止"
          done < "$audit_list"
          /bin/rm -f "$audit_list"
          [ "$(g rev-parse HEAD 2>/dev/null || true)" = "$tip" ] || die 23 "审计期间 HEAD 变了，已停止"
        }
        remote_tip=$(g rev-parse origin/main) || die 23 "读不到远端 main 的提交"
        local_tip=$(g rev-parse HEAD) || die 23 "读不到本地 HEAD"
        audit_range "$remote_tip" "$local_tip"

        # ---- 6. 生成并提交本机快照 ----------------------------------------------
        \#(snapshotLine) || die 24 "生成本机快照失败"

        own_count=$(g ls-files --cached --others --exclude-standard -- "$own_file" \
          | /usr/bin/awk 'NF { n++ } END { print n + 0 }')
        [ "$own_count" -eq 1 ] || die 24 "本机快照不存在，或有大小写不同的同名文件"
        must_be_clean "生成快照后" "$not_own_file"

        g add -- "$own_file" || die 26 "暂存本机快照失败"
        if ! g diff --cached --quiet -- "$own_file"; then
          g commit --no-gpg-sign --only -m "tokei sync $device" -- "$own_file" \
            || die 26 "提交本机快照失败"
        fi
        must_be_clean "提交后"

        # ---- 7. 变基到远端最新 --------------------------------------------------
        write_rebase_marker() {
          local scratch="$rebase_marker.tmp.$$"
          umask 077
          {
            printf 'tokei-sync-rebase-v2\n'
            printf 'refs/heads/main\n'
            printf '%s\n' "$1"
            printf 'origin/main\n'
            printf '%s\n' "$2"
            printf 'pid=%s\n' "$$"
            /bin/date -u '+started_at=%Y-%m-%dT%H:%M:%SZ'
          } > "$scratch" || die 28 "写不了 rebase 恢复标记"
          /bin/mv -f "$scratch" "$rebase_marker" || die 28 "保存不了 rebase 恢复标记"
        }
        catch_up() {
          g merge-base --is-ancestor origin/main HEAD && return 0
          local before onto
          before=$(g rev-parse HEAD) || die 27 "读不到 rebase 前的提交"
          onto=$(g rev-parse origin/main) || die 27 "读不到 rebase 目标提交"
          write_rebase_marker "$before" "$onto"
          if g rebase --merge origin/main; then
            /bin/rm -f "$rebase_marker"
            return 0
          fi
          if [ -d "$git_dir/rebase-merge" ] || [ -d "$git_dir/rebase-apply" ]; then
            die 27 "rebase 没有完成，现场已保留，不会自动放弃，请人工检查同步仓库"
          fi
          /bin/rm -f "$rebase_marker"
          die 27 "本机快照没法安全地 rebase 到 origin/main"
        }

        # ---- 8. 推送：只推审计过的提交号，远端被抢先时最多重试三次 ---------------
        round=1
        while [ "$round" -le 3 ]; do
          catch_up
          remote_tip=$(g rev-parse origin/main) || die 23 "读不到远端 main 的提交"
          audited=$(g rev-parse HEAD) || die 23 "读不到待审计的提交"
          audit_range "$remote_tip" "$audited"
          [ "$(g symbolic-ref --quiet --short HEAD 2>/dev/null || true)" = "main" ] \
            || die 23 "审计后分支变了，已停止"
          must_be_clean "推送前"
          [ "$(g rev-parse HEAD 2>/dev/null || true)" = "$audited" ] || die 23 "审计后 HEAD 变了，已停止"

          if g push origin "${audited}:refs/heads/main"; then
            [ "$(g rev-parse HEAD 2>/dev/null || true)" = "$audited" ] \
              || die 23 "推送期间 HEAD 变了，请检查是否有别的 Git 操作"
            printf '多设备同步完成\n'
            exit 0
          fi

          g fetch origin main || die 25 "推送失败后重新拉取 origin/main 也失败了"
          [ "$(g rev-parse HEAD 2>/dev/null || true)" = "$audited" ] \
            || die 23 "重试前 HEAD 变了，已停止"
          if g merge-base --is-ancestor "$audited" origin/main; then
            printf '远端已经包含本机的同步提交\n'
            exit 0
          fi
          g merge-base --is-ancestor origin/main "$audited" \
            && die 29 "远端没有别的设备更新，推送却失败了，请检查认证或分支权限"
          [ "$round" -lt 3 ] || die 29 "远端一直在被其他设备更新，三次重试都没推上去"
          /bin/sleep "$round"
          round=$((round + 1))
          printf '其他设备同时在同步，正在重试 %s/3\n' "$round"
        done
        die 29 "推送失败"
        """#
    }

    // MARK: 监督进程（Python）

    /// 参数：锁文件、超时秒数、要跑的命令。拿不到锁退出 75；超时或收到 TERM/INT 时
    /// 结束整个进程组（先 TERM，3 秒后 KILL），退出 30。锁随文件描述符传给事务，事务活着锁就在。
    /// 第一句先把当前目录（`-c` 自动放在 sys.path 最前面）拿掉：当前目录是同步仓库，别的设备推上来的
    /// signal.py、subprocess.py 会盖掉标准库被执行。
    static let supervisorProgram = #"""
    import sys
    sys.path[:] = [p for p in sys.path if p not in ("", ".")]
    import errno, fcntl, os, signal, subprocess, time

    lock_file, limit, command = sys.argv[1], float(sys.argv[2]), sys.argv[3:]
    lock_fd = os.open(lock_file, os.O_WRONLY | os.O_CREAT, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        if exc.errno in (errno.EAGAIN, errno.EACCES):
            sys.stderr.write("Tokei sync busy: another transaction holds the repository lock\n")
            sys.exit(75)
        raise

    child = None

    def group_alive():
        try:
            os.killpg(child.pid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        return True

    def wait_group_gone(seconds):
        until = time.monotonic() + seconds
        while group_alive() and time.monotonic() < until:
            child.poll()
            time.sleep(0.05)

    def end_group():
        # 组长可能已经退出，组里还剩忽略 TERM 的孙进程：按进程组收拾，而不是只看组长。
        if child is None:
            return
        for sig in (signal.SIGTERM, signal.SIGKILL):
            if not group_alive():
                break
            try:
                os.killpg(child.pid, sig)
            except ProcessLookupError:
                break
            wait_group_gone(3)
        if child.poll() is None:
            try:
                child.wait(timeout=1)
            except subprocess.TimeoutExpired:
                pass

    def on_signal(signum, _frame):
        sys.stderr.write("Tokei sync error: supervisor received signal %d\n" % signum)
        end_group()
        sys.exit(30)

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)
    child = subprocess.Popen(command, start_new_session=True, pass_fds=(lock_fd,))
    try:
        sys.exit(child.wait(timeout=limit))
    except subprocess.TimeoutExpired:
        sys.stderr.write("Tokei sync error: transaction timed out after %d seconds\n" % int(limit))
        end_group()
        sys.exit(30)
    """#
}
