"""采集器读写的位置：用户状态目录、价格文件、增量缓存目录，以及日志目录的遍历。"""

import os
import stat as _stat
import sys


def home():
    return os.path.expanduser("~")


def user_dir():
    """Tokei 的状态目录（~/.tokei），价格文件和缓存都在这里。"""
    return os.environ.get("TOKEI_HOME") or os.path.join(home(), ".tokei")


def cache_dir():
    """新采集器自己的增量缓存目录，与旧脚本的缓存分开。"""
    return os.environ.get("TOKEI_COLLECTOR_CACHE_DIR") or os.path.join(user_dir(), "collector-cache")


def bundle_dir():
    """采集器所在目录：打包成 .pyz 时是包文件所在目录，源码运行时是仓库根目录。"""
    archive = sys.argv[0] if sys.argv and sys.argv[0].endswith(".pyz") else None
    if archive:
        return os.path.dirname(os.path.abspath(archive))
    return os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def price_file(name):
    """价格文件先找用户目录（可被一键更新改写），没有就用随采集器带的那份。"""
    user = os.path.join(user_dir(), name)
    if os.path.isfile(user):
        return user
    bundled = os.path.join(bundle_dir(), name)
    return bundled if os.path.isfile(bundled) else user


def expand(path):
    if not path:
        return None
    value = os.fspath(path).strip()
    return os.path.abspath(os.path.expandvars(os.path.expanduser(value))) if value else None


def candidates(env_name, *defaults):
    """环境变量（可多个，按系统分隔符）在前、默认位置在后，按真实路径去重。"""
    values = []
    configured = os.environ.get(env_name, "")
    if configured:
        values.extend(configured.split(os.pathsep))
    values.extend(defaults)
    result, seen = [], set()
    for value in values:
        path = expand(value)
        if not path:
            continue
        key = os.path.normcase(os.path.realpath(path))
        if key not in seen:
            seen.add(key)
            result.append(path)
    return result


def existing_dirs(dirs):
    """存在的目录，换成真实路径并去重。"""
    result, seen = [], set()
    for path in dirs:
        if not os.path.isdir(path):
            continue
        real = os.path.realpath(path)
        key = os.path.normcase(real)
        if key not in seen:
            seen.add(key)
            result.append(real)
    return result


def walk_files(roots, accept):
    """[(路径, stat)]：递归找名字被 accept 接受的普通文件。

    跳过 . 开头的文件和目录；软链接跟随，同一目录、同一文件（设备号+inode）只出现一次。
    每层按名字排序、深度优先；同一根目录下的结果再按完整路径排序——去重的先后靠这个顺序。
    """
    found = []
    seen_dirs, seen_files = set(), set()
    for root in roots:
        try:
            st = os.stat(root)
        except OSError:
            continue
        if not _stat.S_ISDIR(st.st_mode) or (st.st_dev, st.st_ino) in seen_dirs:
            continue
        in_root = []
        pending = [(root, (st.st_dev, st.st_ino))]
        while pending:
            current, key = pending.pop()
            if key in seen_dirs:
                continue
            seen_dirs.add(key)
            subdirs = []
            try:
                with os.scandir(current) as entries:
                    ordered = sorted(entries, key=lambda e: e.name)
            except OSError:
                continue
            for entry in ordered:
                if entry.name.startswith("."):
                    continue
                try:
                    if entry.is_dir(follow_symlinks=True):
                        sub = entry.stat(follow_symlinks=True)
                        if (sub.st_dev, sub.st_ino) not in seen_dirs:
                            subdirs.append((entry.path, (sub.st_dev, sub.st_ino)))
                    elif accept(entry.name):
                        file_stat = entry.stat(follow_symlinks=True)
                        if _stat.S_ISREG(file_stat.st_mode):
                            in_root.append((entry.path, file_stat))
                except OSError:
                    continue
            pending.extend(reversed(subdirs))
        in_root.sort(key=lambda item: item[0])
        for path, file_stat in in_root:
            ident = (file_stat.st_dev, file_stat.st_ino)
            if ident not in seen_files:
                seen_files.add(ident)
                found.append((path, file_stat))
    return found
