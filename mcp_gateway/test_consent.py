import asyncio
import re
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from consent import Consent


def nonce(page):
    return re.search(r'name="nonce" value="([A-Za-z0-9_-]+)"', page).group(1)


class ConsentTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.flow = Consent()
        self.pending = SimpleNamespace(label="Claude", control=True)
        self.rows = AsyncMock(return_value=[
            {"computer": "local", "name": "This Mac", "access": "control"},
            {"computer": "box", "name": 'Lab <script> "&"', "access": "read"},
            {"computer": "old", "name": "Hidden", "access": "off"},
        ])
        self.code = self.flow.pair_code()
        self.first = self.flow.begin(self.pending)
        self.login = {"nonce": nonce(self.first), "code": self.code}

    async def test_consent_is_explicit_scoped_and_one_time(self):
        self.assertIn("Connect Claude", self.first)
        self.assertIn("scripts/sidea-cloud pair", self.first)
        self.assertNotIn(self.code, self.first)
        self.assertNotIn("This Mac", self.first)
        screen = await self.flow.submit(self.login, self.rows)
        self.assertNotIn(self.code, screen)
        self.assertNotIn("<script>", screen)
        self.assertIn("Lab &lt;script&gt;", screen)
        self.assertNotIn("Hidden", screen)
        self.assertEqual(screen.count('value="off" selected'), 2)
        self.assertEqual(screen.count('value="control"'), 1)
        self.assertNotEqual(nonce(screen), nonce(self.first))
        form = {"nonce": nonce(screen), "decision": "allow", "access0": "control", "access1": "read"}
        self.assertEqual(await self.flow.submit(form, self.rows), (self.pending, {"local": True, "box": False}))
        with self.assertRaises(ValueError):
            await self.flow.submit(form, self.rows)

    async def test_no_access_expansion(self):
        screen = await self.flow.submit(self.login, self.rows)
        form = {"nonce": nonce(screen), "decision": "allow"}
        for change in ({}, {"access0": "read", "access1": "control"}, {"access7": "read"}, {"access0": "other"},
                       {"computer": "local"}, {"access1": "read", "decision": ""}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                await self.flow.submit({**form, **change}, self.rows)
        self.assertEqual(await self.flow.submit({**form, "access0": "read"}, self.rows), (self.pending, {"local": False}))

    async def test_read_scope_and_pending_are_bound_to_nonce(self):
        other = SimpleNamespace(label="ChatGPT", control=False)
        page = self.flow.begin(other)
        choices = await self.flow.submit({"nonce": nonce(page), "code": self.code}, self.rows)
        self.assertIn("Share with ChatGPT?", choices)
        self.assertNotIn('value="control"', choices)
        form = {"nonce": nonce(choices), "decision": "allow"}
        with self.assertRaises(ValueError):
            await self.flow.submit({**form, "access0": "control"}, self.rows)
        pending, granted = await self.flow.submit({**form, "access1": "read"}, self.rows)
        self.assertIs(pending, other)
        self.assertEqual(granted, {"box": False})

    async def test_wrong_code_or_nonce_never_lists_hosts(self):
        replacement = self.flow.pair_code()
        for form in (self.login, {"nonce": "wrong", "code": replacement}, {"nonce": nonce(self.first), "decision": "allow", "access0": "read"}):
            with self.assertRaises(ValueError):
                await self.flow.submit(form, self.rows)
        for _ in range(5):
            with self.assertRaises(ValueError):
                await self.flow.submit({**self.login, "code": "invalid"}, self.rows)
        with self.assertRaises(ValueError):
            await self.flow.submit({**self.login, "code": replacement}, self.rows)
        self.rows.assert_not_awaited()

    async def test_code_and_both_browser_steps_expire(self):
        with patch("consent.time", SimpleNamespace(monotonic=lambda: 100)):
            code = self.flow.pair_code()
        with patch("consent.time", SimpleNamespace(monotonic=lambda: 401)):
            page = self.flow.begin(self.pending)
            with self.assertRaises(ValueError):
                await self.flow.submit({"nonce": nonce(page), "code": code}, self.rows)
            valid = self.flow.pair_code()
            choices = await self.flow.submit({"nonce": nonce(page), "code": valid}, self.rows)
            unauthenticated = self.flow.begin(self.pending)
        with patch("consent.time", SimpleNamespace(monotonic=lambda: 702)):
            with self.assertRaises(ValueError):
                await self.flow.submit({"nonce": nonce(choices), "decision": "allow", "access0": "read"}, self.rows)
            with self.assertRaises(ValueError):
                await self.flow.submit({"nonce": nonce(unauthenticated), "code": self.flow.pair_code()}, self.rows)

    async def test_consumes_code_and_login_before_app_io(self):
        started, release = asyncio.Event(), asyncio.Event()

        async def slow():
            started.set()
            await release.wait()
            return self.rows.return_value

        first = asyncio.create_task(self.flow.submit(self.login, slow))
        await asyncio.wait_for(started.wait(), timeout=3)
        try:
            for page in (self.first, self.flow.begin(self.pending)):
                with self.assertRaises(ValueError):
                    await self.flow.submit({"nonce": nonce(page), "code": self.code}, self.rows)
            self.rows.assert_not_awaited()
        finally:
            release.set()
            await first

    async def test_cancel_at_either_step_is_final(self):
        cancel = {"nonce": nonce(self.first), "decision": "deny"}
        self.assertEqual(await self.flow.submit(cancel, self.rows), (self.pending, None))
        self.rows.assert_not_awaited()
        with self.assertRaises(ValueError):
            await self.flow.submit(self.login, self.rows)
        screen = await self.flow.submit({"nonce": nonce(self.flow.begin(self.pending)), "code": self.code}, self.rows)
        cancel = {"nonce": nonce(screen), "decision": "deny", "access0": "control"}
        self.assertEqual(await self.flow.submit(cancel, self.rows), (self.pending, None))
        with self.assertRaises(ValueError):
            await self.flow.submit({**cancel, "decision": "allow"}, self.rows)

    async def test_unverified_visits_cannot_evict_the_consent_screen(self):
        choices = await self.flow.submit(self.login, self.rows)
        old = self.flow.begin(self.pending)
        for _ in range(150):
            self.flow.begin(self.pending)
        with self.assertRaises(ValueError):
            await self.flow.submit({"decision": "deny", "nonce": nonce(old)}, self.rows)
        self.assertEqual(await self.flow.submit({"decision": "deny", "nonce": nonce(choices)}, self.rows), (self.pending, None))
