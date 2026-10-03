import hashlib
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from test_codex_limits import USAGE as U


class QuotaIdentityBindingTests(unittest.TestCase):
    def test_grok_cache_checks_identity_before_ttl(self):
        identity = hashlib.sha256(b'synthetic-A').hexdigest()
        quota = {'pct': 42, 'source': 'live', '_identity': identity, 'stale': False}
        for token, expected in [('synthetic-A', True), ('synthetic-B', False), (None, False)]:
            with self.subTest(token=token), \
                 mock.patch.object(U, '_grok_live_quota_enabled', return_value=True), \
                 mock.patch.object(U, '_grok_auth_state', return_value=(token, False)) as auth, \
                 mock.patch.object(U, '_cached_grok_quota', return_value=quota), \
                 mock.patch('urllib.request.urlopen', side_effect=OSError('synthetic offline')) as request:
                result = U.fetch_grok_live_quota()
                self.assertEqual(result is not None, expected)
                auth.assert_called_once()
                if expected or token is None: request.assert_not_called()

    def test_unidentified_legacy_cache_is_rejected(self):
        with mock.patch.object(U, '_grok_live_quota_enabled', return_value=True), \
             mock.patch.object(U, '_grok_auth_state', return_value=('synthetic-B', False)), \
             mock.patch.object(U, '_cached_grok_quota', return_value={'pct': 42, 'source': 'live'}), \
             mock.patch('urllib.request.urlopen', side_effect=OSError('synthetic offline')):
            self.assertIsNone(U.fetch_grok_live_quota())

    def test_unbound_fallback_never_carries_an_alert_identity(self):
        old = {'pct': 42, 'source': 'live', '_identity': 'synthetic-A', 'stale': False}
        with mock.patch.object(U, '_grok_live_quota_enabled', return_value=True), \
             mock.patch.object(U, 'fetch_grok_live_quota', return_value=None), \
             mock.patch.object(U, '_scan_grok_billing_from_log', return_value=None), \
             mock.patch.object(U, '_cached_grok_quota', return_value=old):
            result = U.scan_grok_quota()
        self.assertNotIn('_identity', result)
        self.assertTrue(result['stale'])
        self.assertEqual(old['_identity'], 'synthetic-A')

    def test_sync_snapshot_strips_local_identity_markers(self):
        source = {'quota_identity': {'claude': 'synthetic-A'}, 'claude': {'ranges': {}}, 'codex': {}}
        result = U._sync_safe_usage_payload(source)
        self.assertNotIn('quota_identity', result)
        self.assertIn('quota_identity', source)
