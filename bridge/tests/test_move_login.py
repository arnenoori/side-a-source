import json
from pathlib import Path
import shutil
import sys
import tempfile
import time
import unittest
from unittest.mock import MagicMock, patch
import uuid

sys.path.insert(0, str(Path(__file__).parents[1]))
import move_login

common = move_login.common


def claude_login(who):
    return {'claudeAiOauth': {'accessToken': f'{who}-at', 'refreshToken': f'{who}-rt', 'expiresAt': 4102444800000}, 'mcpOAuth': {}}


class MoveLoginTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / 'runtime').mkdir()
        home = patch.object(Path, 'home', return_value=self.root / 'home')
        home.start()
        self.addCleanup(home.stop)
        self.work = dict(id=str(uuid.uuid4()), name='Work', email='work@example.com', ready=True, allowAuto=True)
        self.own = dict(id=str(uuid.uuid4()), name='Own', email='own@example.com', ready=True, allowAuto=True)
        self.codex = dict(id=str(uuid.uuid4()), name='Codex', email='codex@example.com', ready=True, allowAuto=True, provider='codex')
        (self.root / 'config.json').write_text(json.dumps({'accounts': [self.work, self.own, self.codex]}))
        self.keychain = {common.GLOBAL_SERVICE: claude_login('own'), common.profile_service(self.root, self.work['id']): claude_login('work'),
                         common.backup_service(self.work): claude_login('work')}
        reader = MagicMock(side_effect=lambda service: json.loads(json.dumps(self.keychain.get(service))))
        reader.cache_clear = lambda: None
        owner = lambda root, blob: '' if not (blob or {}).get('claudeAiOauth') else blob['claudeAiOauth']['accessToken'].split('-')[0] + '@example.com'

        # A fake `security`: never the real Keychain. Items in `stuck` won't delete; one that isn't there is its 44.
        self.stuck = {}

        def security(command, **_):
            if command[:2] == ['security', 'delete-generic-password']:
                service = command[command.index('-s') + 1]
                if service in self.stuck:
                    if self.stuck[service] == 'timeout':
                        raise move_login.subprocess.TimeoutExpired(command, 15)
                    return MagicMock(returncode=self.stuck[service], stdout='', stderr='')
                return MagicMock(returncode=0 if self.keychain.pop(service, None) is not None else 44, stdout='', stderr='')
            return MagicMock(returncode=0, stdout='', stderr='')
        for target, name, value in ((common, 'read_secret', reader), (common, 'token_email', owner),
                                    (common, 'write_secret', MagicMock(side_effect=self.keychain.__setitem__)),
                                    (move_login.subprocess, 'run', MagicMock(side_effect=security)),
                                    (common.subprocess, 'run', MagicMock(side_effect=security)),
                                    (move_login.codex_bridge, 'global_email', lambda: 'someone@example.com')):
            patcher = patch.object(target, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def ask(self, action, account, **more):
        return move_login.run({'root': str(self.root), 'action': action, 'account': account['id'], **more})

    def test_a_held_login_is_out_of_its_slot_and_comes_back_on_restore(self):
        slot = common.profile_service(self.root, self.work['id'])
        sent = self.ask('login-hold', self.work)
        self.assertEqual(sent['login'], claude_login('work'))
        self.assertEqual((sent['provider'], sent['email']), ('claude', 'work@example.com'))
        self.assertNotIn(slot, self.keychain)
        # The next repair would put a backup straight back into the empty slot.
        self.assertNotIn(common.backup_service(self.work), self.keychain)
        self.assertEqual(self.ask('login-restore', self.work), {'restored': True})
        self.assertEqual(self.keychain[slot], claude_login('work'))
        self.assertNotIn(move_login.held_service(self.work), self.keychain)
        self.assertEqual(self.ask('login-restore', self.work), {'restored': False})

    def trading(self):
        """A trade between the two accounts that finishes as the locks are waited for: Work's login is the computer's own then."""
        slot, real, left = common.profile_service(self.root, self.work['id']), common.selection_lock, [1]

        def lock(root, name='selection.lock'):
            if left:
                left.clear()
                self.keychain[slot], self.keychain[common.GLOBAL_SERVICE] = self.keychain[common.GLOBAL_SERVICE], self.keychain[slot]
                common.atomic_json(common.homes_path(self.root), {self.work['id']: 'mac', self.own['id']: self.work['id']})
            return real(root, name)
        return slot, patch.object(common, 'selection_lock', side_effect=lock)

    def test_a_trade_that_finishes_first_never_costs_the_other_account_its_login(self):
        """The slot was looked up before the locks, so the item deleted or written held the other account's login by then."""
        for action, more in (('login-hold', {}), ('login-remove', {}), ('login-receive', {'login': claude_login('work')})):
            with self.subTest(action):
                common.homes_path(self.root).unlink(missing_ok=True)
                self.keychain.update({common.GLOBAL_SERVICE: claude_login('own'), common.profile_service(self.root, self.work['id']): claude_login('work')})
                slot, trade = self.trading()
                with trade:
                    self.ask(action, self.work, **more)
                self.assertEqual((self.keychain.get(slot), self.keychain.get(common.GLOBAL_SERVICE)), (claude_login('own'), claude_login('work')))

    def test_a_trade_cut_short_is_finished_before_a_login_leaves(self):
        """Its journal still held a copy, which went back into a slot here once the login was on the other computer."""
        slot = common.profile_service(self.root, self.work['id'])
        spare = dict(id=str(uuid.uuid4()), name='Spare', email='spare@example.com', ready=True)
        (self.root / 'config.json').write_text(json.dumps({'accounts': [self.work, self.own, spare]}))
        other = common.profile_service(self.root, spare['id'])
        self.keychain.update({other: claude_login('spare'), common.SWAP_JOURNAL: {
            'slots': [self.work['id'], spare['id']], 'moves': {self.work['id']: spare['id'], spare['id']: self.work['id']},
            'logins': [{'claudeAiOauth': claude_login(who)['claudeAiOauth']} for who in ('work', 'spare')]}})
        self.assertEqual(self.ask('login-hold', self.work)['email'], 'work@example.com')
        self.assertNotIn(common.SWAP_JOURNAL, self.keychain)
        self.assertEqual((self.keychain.get(slot), self.keychain.get(other)), (claude_login('spare'), None))

    def test_a_trade_that_waits_holds_up_only_its_own_accounts(self):
        one, two = (dict(id=str(uuid.uuid4()), name=name, email=f'{name.lower()}@example.com', ready=True) for name in ('One', 'Two'))
        (self.root / 'config.json').write_text(json.dumps({'accounts': [self.work, self.own, one, two]}))
        self.keychain[common.SWAP_JOURNAL] = {'slots': [one['id'], two['id']], 'moves': {one['id']: two['id'], two['id']: one['id']},
                                              'logins': [claude_login('one'), claude_login('two')]}
        with patch.object(common, 'finish_swap', side_effect=common.Unconfirmed('later')):
            self.assertEqual(self.ask('login-hold', self.work)['email'], 'work@example.com')
            self.assertEqual(self.ask('login-restore', self.work), {'restored': True})
            self.assertIn('refused', self.ask('login-hold', one))

    def test_a_restore_after_a_hold_cut_short_keeps_the_login_renewed_since(self):
        slot = common.profile_service(self.root, self.work['id'])
        self.keychain[move_login.held_service(self.work)] = claude_login('work')
        renewed = claude_login('work')
        renewed['claudeAiOauth'].update(refreshToken='work-rt2', expiresAt=4102444900000)
        self.keychain[slot] = renewed
        with patch.object(common, 'token_email', return_value=self.work['email']):
            self.assertEqual(self.ask('login-restore', self.work), {'restored': True})
        self.assertEqual(self.keychain[slot], renewed)
        self.assertNotIn(move_login.held_service(self.work), self.keychain)

    def test_a_restore_keeps_the_held_login_until_it_knows_whose_the_one_in_place_is(self):
        slot, held = common.profile_service(self.root, self.work['id']), move_login.held_service(self.work)
        self.keychain[held] = claude_login('work')
        other = claude_login('own')
        other['claudeAiOauth']['expiresAt'] = 4102444900000
        self.keychain[slot] = other
        with patch.object(common, 'token_email', return_value=''):
            self.assertIn('refused', self.ask('login-restore', self.work))
        self.assertEqual(self.keychain[held], claude_login('work'))
        with patch.object(common, 'token_email', return_value='own@example.com'):
            self.assertEqual(self.ask('login-restore', self.work), {'restored': True})
        self.assertEqual(self.keychain[slot], claude_login('work'))

    def test_a_restore_outlasts_the_lock_a_killed_hold_left(self):
        slot = common.profile_service(self.root, self.work['id'])
        self.keychain[move_login.held_service(self.work)] = self.keychain.pop(slot)
        lock = common.profile_dir(self.root, self.work['id']) / '.oauth_refresh.lock'
        lock.mkdir(parents=True)
        clock = [time.time()]
        with patch.object(common.time, 'time', side_effect=lambda: clock[0]), patch.object(common.time, 'sleep', side_effect=lambda s: clock.__setitem__(0, clock[0] + s)):
            self.assertEqual(self.ask('login-restore', self.work), {'restored': True})
        self.assertEqual(self.keychain[slot], claude_login('work'))

    def test_a_keychain_that_wont_delete_keeps_the_login_here_and_sends_nothing(self):
        """The result of `security delete-generic-password` was ignored, so a Keychain that didn't answer left the login
        in its slot here while it went to the other computer: both renewed it, and one was signed out."""
        slot = common.profile_service(self.root, self.work['id'])
        for service in (slot, common.backup_service(self.work)):
            for failure in (36, 'timeout'):
                with self.subTest(service=service, failure=failure):
                    self.keychain[slot] = claude_login('work')
                    self.keychain[common.backup_service(self.work)] = claude_login('work')
                    self.stuck = {service: failure}
                    answer = self.ask('login-hold', self.work)
                    self.assertIn("stays on this computer", answer.get('refused', ''))
                    self.assertEqual(self.keychain[slot], claude_login('work'))
                    self.assertNotIn(move_login.held_service(self.work), self.keychain)
        self.stuck = {}
        del self.keychain[common.backup_service(self.work)]
        self.assertEqual(self.ask('login-hold', self.work)['login'], claude_login('work'), "a backup that isn't there is gone already")

    def test_a_rescued_backup_newer_than_the_slot_leaves_with_the_session(self):
        """A save that failed left the only unspent refresh token in the backup; forgetting it lost the login."""
        slot = common.profile_service(self.root, self.work['id'])
        newer = {'accessToken': 'work-at2', 'refreshToken': 'work-rt2', 'expiresAt': 4102444900000}
        self.keychain[common.backup_service(self.work)] = {'claudeAiOauth': newer, 'rescued': True}
        sent = self.ask('login-hold', self.work)['login']
        self.assertEqual(sent, {**claude_login('work'), 'claudeAiOauth': newer})
        self.assertEqual(self.keychain[move_login.held_service(self.work)], sent)
        self.assertNotIn(slot, self.keychain)
        self.assertNotIn(common.backup_service(self.work), self.keychain)
        self.assertEqual(self.ask('login-restore', self.work), {'restored': True})
        self.assertEqual(self.keychain[slot], sent)
        older = {'accessToken': 'work-at0', 'refreshToken': 'work-rt0', 'expiresAt': 4102444700000}
        self.keychain[common.backup_service(self.work)] = {'claudeAiOauth': older, 'rescued': True}
        self.assertEqual(self.ask('login-hold', self.work)['login'], sent)
        self.assertNotIn(common.backup_service(self.work), self.keychain)

    def test_removing_an_arrived_login_keeps_a_newer_rescued_backup(self):
        slot = common.profile_service(self.root, self.work['id'])
        newer = {'claudeAiOauth': {'accessToken': 'work-at2', 'refreshToken': 'work-rt2', 'expiresAt': 4102444900000}, 'rescued': True}
        self.keychain[common.backup_service(self.work)] = newer
        self.assertEqual(self.ask('login-remove', self.work), {'removed': True})
        self.assertNotIn(slot, self.keychain)
        self.assertEqual(self.keychain[common.backup_service(self.work)], newer)
        self.stuck = {common.backup_service(self.work): 36}
        self.keychain[slot] = claude_login('work')
        self.keychain[common.backup_service(self.work)] = claude_login('work')
        self.assertIn('refused', self.ask('login-remove', self.work))

    def test_a_released_login_is_nowhere_on_the_sender(self):
        self.ask('login-hold', self.work)
        self.ask('login-release', self.work)
        self.assertEqual(set(self.keychain), {common.GLOBAL_SERVICE})

    def test_the_computers_own_login_never_leaves(self):
        self.assertFalse(self.ask('login-can', self.own)['can'])
        self.assertIn('own Claude Code login', self.ask('login-hold', self.own)['refused'])
        self.assertEqual(self.keychain[common.GLOBAL_SERVICE], claude_login('own'))
        self.assertTrue(self.ask('login-can', self.work)['can'])

    def test_a_login_that_arrives_is_stored_in_the_accounts_slot_and_can_be_removed(self):
        other = Path(tempfile.mkdtemp())
        arrived = dict(id=str(uuid.uuid4()), name='Work', email='work@example.com', ready=False, allowAuto=True)
        (other / 'config.json').write_text(json.dumps({'accounts': [arrived]}))
        (other / 'runtime').mkdir()
        self.assertEqual(move_login.run({'root': str(other), 'action': 'login-receive', 'account': arrived['id'], 'login': claude_login('work')}),
                         {'stored': True})
        self.assertEqual(self.keychain[common.profile_service(other, arrived['id'])], claude_login('work'))
        self.assertTrue((other / 'profiles' / arrived['id']).is_dir())
        move_login.run({'root': str(other), 'action': 'login-remove', 'account': arrived['id']})
        self.assertNotIn(common.profile_service(other, arrived['id']), self.keychain)
        self.assertIn('refused', move_login.run({'root': str(other), 'action': 'login-receive', 'account': arrived['id'], 'login': {'tokens': {}}}))

    def arrival(self, owner):
        """A computer that has the account but not its login, receiving a login the profile endpoint says is `owner`'s."""
        other = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, other, ignore_errors=True)
        arrived = dict(id=str(uuid.uuid4()), name='Work', email='work@example.com', ready=False, allowAuto=True)
        (other / 'config.json').write_text(json.dumps({'accounts': [arrived]}))
        (other / 'runtime').mkdir()
        looked_up, elsewhere = [], common.token_email

        def lookup(root, blob):
            if blob != claude_login('arriving'):
                return elsewhere(root, blob)
            looked_up.append(blob)
            return owner
        with patch.object(common, 'token_email', lookup):
            answer = move_login.run({'root': str(other), 'action': 'login-receive', 'account': arrived['id'], 'login': claude_login('arriving')})
        return answer, common.profile_service(other, arrived['id']), looked_up

    def test_a_login_another_account_owns_is_refused_and_nothing_is_stored(self):
        answer, slot, looked_up = self.arrival('someone@example.com')
        self.assertEqual(answer, {'refused': 'That login belongs to another account.'})
        self.assertNotIn(slot, self.keychain)
        # Asked of the login itself, not of the name the sender gave it.
        self.assertEqual(looked_up, [claude_login('arriving')])

    def test_a_login_whose_owner_cannot_be_confirmed_is_not_stored(self):
        # The profile endpoint didn't answer (offline), or the access token has expired: no answer is no yes.
        answer, slot, _ = self.arrival('')
        self.assertIn("couldn't confirm", answer['refused'])
        self.assertNotIn(slot, self.keychain)

    def test_a_confirmed_login_is_stored(self):
        answer, slot, _ = self.arrival('work@example.com')
        self.assertEqual(answer, {'stored': True})
        self.assertEqual(self.keychain[slot], claude_login('arriving'))

    def test_a_codex_login_moves_as_its_file(self):
        claims = move_login.codex_bridge.base64.urlsafe_b64encode(json.dumps({'email': 'codex@example.com'}).encode()).decode().rstrip('=')
        login = {'tokens': {'id_token': f'h.{claims}.s', 'access_token': 'a', 'refresh_token': 'r', 'account_id': 'x'}}
        path = move_login.codex_file(self.root, self.codex)
        path.write_text(json.dumps(login))
        self.assertTrue(self.ask('login-can', self.codex)['can'])
        self.assertEqual(self.ask('login-hold', self.codex)['login'], login)
        self.assertFalse(path.exists())
        self.assertEqual(self.ask('login-restore', self.codex), {'restored': True})
        self.assertEqual(json.loads(path.read_text()), login)
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.ask('login-hold', self.codex)
        self.ask('login-release', self.codex)
        self.assertFalse(path.exists() or move_login.held_file(self.root, self.codex).exists())
        wrong = {'tokens': {'id_token': 'h.e30.s'}}
        self.assertIn('another account', self.ask('login-receive', self.codex, login=wrong)['refused'])
        self.assertEqual(self.ask('login-receive', self.codex, login=login), {'stored': True})

    def test_removing_a_login_never_deletes_the_computers_own(self):
        self.ask('login-remove', self.own)
        self.assertEqual(self.keychain[common.GLOBAL_SERVICE], claude_login('own'))

    def test_an_account_this_computer_does_not_have_is_refused(self):
        self.assertIn('refused', move_login.run({'root': str(self.root), 'action': 'login-hold', 'account': str(uuid.uuid4())}))


if __name__ == '__main__':
    unittest.main()
