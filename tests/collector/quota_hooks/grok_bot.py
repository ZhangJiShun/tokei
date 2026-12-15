"""Grok Bot 样本与 Cursor 共用同一份替换（两者在同一轮里一起跑），见 quota_hooks/cursor.py。"""

from .cursor import patch_new, patch_old  # noqa: F401
