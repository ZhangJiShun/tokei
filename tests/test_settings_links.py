"""设置页入口的护栏（2026-11-26 设置与入口梳理）。

1. 界面文字里不许再出现已经改名或拆掉的设置分组：照着提示去找会找不到。
2. 「去设置」深链（`openSettings(.aiTools, row: "ai-<id>")`、`settingsRow: "ai-<id>"`、
   账号页的 `onOpenSettings("ai-<id>")`）指向的工具，必须在 AI 工具页的工具清单里，
   否则跳过去展开不了任何一行。
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"

# 改版前的分组名 → 现在在哪。提示文字要写现在的名字（最好直接给「去设置」按钮）。
RETIRED = {
    "Provider 额度": "AI 工具（各工具那一行）",
    "隐私与额度": "AI 工具 / 隐私与网络",
    "显示卡片": "AI 工具里的「显示在总览」",
    "工具管理": "AI 工具",
    "额度查询与授权": "AI 工具（各工具那一行）",
    "版本与更新": "设置目录底部的「系统」卡",
    "维护": "数据与维护",
}


def l_literals():
    for path in sorted(SRC.glob("*.swift")):
        src = path.read_text(encoding="utf-8")
        for m in re.finditer(r'\bL\(\s*"((?:[^"\\]|\\.)*)"', src):
            yield path.name, m.group(1)


class SettingsLinkTests(unittest.TestCase):
    def test_interface_text_never_names_a_retired_settings_group(self):
        bad = [f"{name}: {text}  → 改成「{RETIRED[old]}」"
               for name, text in l_literals()
               for old in RETIRED if f"「{old}」" in text]
        self.assertEqual(bad, [], "提示里写了已经不存在的设置分组：\n" + "\n".join(bad))

    def test_every_deep_link_points_at_a_listed_ai_tool(self):
        settings = (SRC / "PanelView+Settings.swift").read_text(encoding="utf-8")
        block = settings[settings.index("var settingsCardSwitches: [SettingsCardSwitch] {"):]
        block = block[:block.index("\n    }\n")]
        tool_ids = set(re.findall(r'\(\s*"([\w-]+)"\s*,', block))
        self.assertIn("claude", tool_ids)
        targets = set()
        for path in sorted(SRC.glob("*.swift")):
            src = path.read_text(encoding="utf-8")
            targets |= {(path.name, t) for t in re.findall(r'(?:row|settingsRow):\s*"ai-([\w-]+)"', src)}
            targets |= {(path.name, t) for t in re.findall(r'onOpenSettings\("ai-([\w-]+)"\)', src)}
        self.assertTrue(targets, "没找到任何深链，正则可能过时了")
        bad = sorted(f"{name}: ai-{t}" for name, t in targets if t not in tool_ids)
        self.assertEqual(bad, [], "深链指向 AI 工具页里没有的工具：\n" + "\n".join(bad))

    def test_every_network_preference_is_registered_in_privacy_ui(self):
        prefs_text = (ROOT / "Tokei" / "Sources" / "TokeiCore" / "AppPreferences.swift").read_text(encoding="utf-8")
        net_start = prefs_text.index("// Network & provider quota lookups")
        net_end = prefs_text.index("// Quota alerts", net_start)
        net_section = prefs_text[net_start:net_end]
        pref_keys = re.findall(r"public\s+static\s+let\s+(\w+)\s*=\s*PrefKey\(", net_section)
        self.assertTrue(pref_keys, "未从 AppPreferences.swift 提取到联网偏好键")

        settings = (SRC / "PanelView+Settings.swift").read_text(encoding="utf-8")
        items_start = settings.index("var privacyNetworkItems: [PrivacyNetworkItem]")
        page_start = settings.index("var settingsPrivacyPage: some View", items_start)
        items_block = settings[items_start:page_start]
        page_block = settings[page_start:page_start + 3500]

        reset_map = {
            "codexResetAnnouncementsEnabled": "showsResetAnnouncements(.codex)",
            "antigravityResetAnnouncementsEnabled": "showsResetAnnouncements(.antigravity)",
            "claudeResetAnnouncementsEnabled": "showsResetAnnouncements(.claude)",
            "grokBotResetAnnouncementsEnabled": "showsResetAnnouncements(.grokBot)",
        }

        missing = []
        for key in pref_keys:
            if key in reset_map:
                if reset_map[key] not in items_block:
                    missing.append(f"{key} -> {reset_map[key]}")
            elif key == "autoPricingEnabled":
                if key not in page_block:
                    missing.append(f"{key} (settingsPrivacyPage)")
            elif key not in items_block:
                missing.append(f"{key} (privacyNetworkItems)")

        self.assertIn("openCodeGoQuotaEnabled", items_block)
        self.assertEqual(
            missing,
            [],
            "新增或现有的联网偏好键未登记到「隐私与网络」界面：\n" + "\n".join(missing),
        )

    def test_every_privacy_network_item_tool_matches_settings_row(self):
        settings = (SRC / "PanelView+Settings.swift").read_text(encoding="utf-8")
        switch_block = settings[settings.index("var settingsCardSwitches: [SettingsCardSwitch] {"):]
        switch_block = switch_block[:switch_block.index("\n    }\n")]
        tool_ids = set(re.findall(r'\(\s*"([\w-]+)"\s*,', switch_block))

        items_start = settings.index("var privacyNetworkItems: [PrivacyNetworkItem]")
        page_start = settings.index("var settingsPrivacyPage: some View", items_start)
        items_block = settings[items_start:page_start]
        item_tools = set(re.findall(r'\.init\(\s*tool:\s*"([\w-]+)"', items_block))
        self.assertTrue(item_tools, "未从 privacyNetworkItems 提取到 tool ID")

        orphans = sorted(t for t in item_tools if t != "tokei-news" and t not in tool_ids)
        self.assertEqual(
            orphans,
            [],
            "privacyNetworkItems 中存在在 settingsCardSwitches 找不到对应行（无法深链跳转）的工具：\n"
            + "\n".join(orphans),
        )


if __name__ == "__main__":
    unittest.main()
