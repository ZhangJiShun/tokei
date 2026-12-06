import unittest
from _swift_harness import run_swift_check, SWIFT_TESTS_DIR
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / 'Tokei' / 'Sources' / 'Tokei'

class LazyOverviewDetailTests(unittest.TestCase):
    def test_overview_detail_is_lazy(self):
        overview = (SRC / 'OverviewComponents.swift').read_text()
        panel = (SRC / 'PanelView.swift').read_text()
        self.assertIn('var detail: () -> AnyView', overview)
        self.assertIn('item.detail()', overview)
        self.assertNotIn('detail: AnyView(card.content', panel)
        self.assertIn('fullCards.value.first', panel)
        self.assertNotIn('content.id(self.cardContentIdentity(for: card))) })', panel)

    def test_closed_layers_unmount_and_disclosure_can_unmount(self):
        disclosure = (SRC / 'Disclosure.swift').read_text()
        self.assertIn('unmountWhenClosed', disclosure)
        self.assertIn('AnimationCompletionObserver', disclosure)
        for name in ('ReminderCenterView.swift', 'ResetAnnouncementView.swift', 'BrightnessPopover.swift'):
            text = (SRC / name).read_text()
            self.assertIn('PopoverMount', text, name)
            self.assertIn('if mount.mounted || open', text, name)
            self.assertIn('if mount.shouldFinish(token, open: open)', text, name)

    def test_mount_state_machine(self):
        source = (SRC / 'Disclosure.swift').read_text()
        logic = source[source.index('struct PopoverMount {'):source.index('struct AnimationCompletionObserver:')]
        check = SWIFT_TESTS_DIR / 'PopoverMountCheck.swift'
        self.assertIn(logic, check.read_text())
        result = run_swift_check([check])
        self.assertIn('popover mount checks passed', result.stdout)

    def test_cards_are_reused_for_tint_and_overview(self):
        panel = (SRC / 'PanelView.swift').read_text()
        self.assertIn('cachedToolCards(for: u)', panel)
        self.assertNotIn('dialTools(for: u, cards: toolCards(for: u))', panel)
        self.assertIn('let cards = cachedToolCards(for: u)', panel)

if __name__ == '__main__':
    unittest.main()
