import Foundation

// 下载、核对完安装包之后的交接：App 把包放进一次性的私有目录，写好换包脚本，启动它后自己退出；
// 脚本等 App 退干净再换包，任何一步不对都把旧版放回去重新打开。

/// 一次更新专用的私有目录（只有当前用户能进，名字每次唯一）和里面各文件的位置。
public struct UpdateWorkspace: Equatable, Sendable {
    public let identifier: String
    public let rootURL: URL

    public var dmgURL: URL { rootURL.appendingPathComponent("Tokei.dmg") }
    public var mountURL: URL { rootURL.appendingPathComponent("mount", isDirectory: true) }
    public var scriptURL: URL { rootURL.appendingPathComponent("install.sh") }

    /// 换包期间旧版的去处：放在 App 旁边，名字带这次更新的编号，免得和别的更新撞上。
    public func backupURL(for appURL: URL) -> URL {
        appURL.deletingLastPathComponent()
            .appendingPathComponent(appURL.lastPathComponent + ".tokei-backup-" + identifier)
    }

    /// 交给 /bin/bash 的参数：脚本本身，再按脚本约定的顺序给安装包、挂载点、App、工作目录、备份位置。
    public func scriptArguments(replacing appURL: URL) -> [String] {
        [scriptURL, dmgURL, mountURL, appURL, rootURL, backupURL(for: appURL)].map(\.path)
    }
}

public enum UpdateInstaller {
    /// 在 `baseDirectory` 下新建 `tokei-update-<编号>`，权限 0700。目录已存在就报错，
    /// 不复用别人可能预先放好的目录。
    public static func createWorkspace(
        in baseDirectory: URL = FileManager.default.temporaryDirectory,
        fileManager: FileManager = .default
    ) throws -> UpdateWorkspace {
        let identifier = UUID().uuidString.lowercased()
        let root = baseDirectory.appendingPathComponent("tokei-update-" + identifier, isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        return UpdateWorkspace(identifier: identifier, rootURL: root)
    }

    /// 把换包脚本写进工作目录，只有当前用户能读写执行。
    public static func writeScript(into workspace: UpdateWorkspace, fileManager: FileManager = .default) throws {
        try Data(script.utf8).write(to: workspace.scriptURL, options: .withoutOverwriting)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: workspace.scriptURL.path)
    }

    /// 换包脚本。参数顺序见 `UpdateWorkspace.scriptArguments`。
    /// 挂载（只读）→ 识别新版（TokenGlass.app 或旧名 Tokei.app）并核对 → 旧版挪去备份 → 拷入新版 → 再核对 → 卸载 → 打开新版 → 删备份、删工作目录。
    /// 若挂载点里是 TokenGlass.app 且当前正在替换 Tokei.app，则装到同目录的 TokenGlass.app（失败时还原旧 Tokei.app）。
    /// 打开新版之前任何一步失败都回滚；打开之后不再回滚（删备份失败也不动新版）。
    /// 「核对」= 不是替身链接，包名 com.tokei.app、可执行文件（TokenGlass 或 Tokei）存在且可执行，签名完整（--deep --strict）。
    public static let script = #"""
    #!/bin/bash
    set -u
    [ "$#" -eq 5 ] || exit 2
    dmg=$1
    mnt=$2
    app=$3
    work=$4
    backup=$5
    attached=no
    swapped=no
    dest_app="$app"

    looks_like_app() {
        local bundle=$1
        local plist="$1/Contents/Info.plist"
        local value exec_name
        [ -d "$bundle" ] && [ ! -L "$bundle" ] && [ -f "$plist" ] || return 1
        value=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null) || return 1
        [ "$value" = "com.tokei.app" ] || return 1
        exec_name=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist" 2>/dev/null) || return 1
        case "$exec_name" in
            TokenGlass|Tokei) ;;
            *) return 1 ;;
        esac
        [ -f "$bundle/Contents/MacOS/$exec_name" ] && [ -x "$bundle/Contents/MacOS/$exec_name" ] || return 1
        /usr/bin/codesign --verify --deep --strict "$bundle" >/dev/null 2>&1
    }

    # 先正常卸载，不行等一秒强制卸载；两次都不行返回失败。
    detach_image() {
        [ "$attached" = yes ] || return 0
        if ! /usr/bin/hdiutil detach "$mnt" -quiet >/dev/null 2>&1; then
            /bin/sleep 1
            /usr/bin/hdiutil detach "$mnt" -quiet -force >/dev/null 2>&1 || return 1
        fi
        attached=no
    }

    # 失败收场：旧版已挪走就放回原处，卸载、删工作目录，再把旧版打开。
    give_up() {
        # 半装的新版先挪进工作目录（随后一起删），挪不动才直接删；旧版挪回原处失败时备份原样留着，不丢。
        if [ "$swapped" = yes ] && [ -d "$backup" ]; then
            if [ -e "$dest_app" ] || [ -L "$dest_app" ]; then
                /bin/mv "$dest_app" "$work/half-installed.app" >/dev/null 2>&1 || /bin/rm -rf "$dest_app"
            fi
            /bin/mv "$backup" "$app" >/dev/null 2>&1 || true
            swapped=no
        fi
        detach_image || true
        /bin/rm -rf "$work"
        /usr/bin/open -n "$app" >/dev/null 2>&1 || true
        exit 1
    }
    trap give_up HUP INT TERM

    # 等旧版 App 退干净。
    /bin/sleep 1
    [ -f "$dmg" ] && [ -d "$app" ] || give_up
    /bin/mkdir -p "$mnt" || give_up
    /usr/bin/hdiutil attach "$dmg" -nobrowse -readonly -quiet -mountpoint "$mnt" || give_up
    attached=yes

    if [ -e "$mnt/TokenGlass.app" ] || [ -L "$mnt/TokenGlass.app" ]; then
        src_app="$mnt/TokenGlass.app"
        if [ "$(/usr/bin/basename "$app")" = "Tokei.app" ]; then
            dest_app="$(/usr/bin/dirname "$app")/TokenGlass.app"
        fi
    elif [ -e "$mnt/Tokei.app" ] || [ -L "$mnt/Tokei.app" ]; then
        src_app="$mnt/Tokei.app"
        dest_app="$app"
    else
        give_up
    fi
    looks_like_app "$src_app" || give_up

    if [ "$dest_app" != "$app" ] && { [ -e "$dest_app" ] || [ -L "$dest_app" ]; }; then
        give_up
    fi

    if [ -e "$backup" ]; then /bin/rm -rf "$backup" || give_up; fi
    /bin/mv "$app" "$backup" || give_up
    swapped=yes
    /bin/cp -R "$src_app" "$dest_app" || give_up
    /usr/bin/xattr -cr "$dest_app" >/dev/null 2>&1 || true
    looks_like_app "$dest_app" || give_up
    detach_image || give_up

    /usr/bin/open -n "$dest_app" >/dev/null 2>&1 || give_up
    # 新版已经跑起来了：从这里起不再回滚。备份删不干净只是留点垃圾，不能为此删掉新版、换回半截旧版。
    swapped=no
    /bin/rm -rf "$backup" >/dev/null 2>&1 || true
    /bin/rm -rf "$work"
    exit 0
    """#
}
