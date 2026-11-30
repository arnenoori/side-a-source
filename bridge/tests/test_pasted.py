import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parents[1]))
SPEC = importlib.util.spec_from_file_location('sessions', Path(__file__).parents[1] / 'sessions.py')
sessions = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sessions)

# Shapes Claude Code 2.1.289 to 2.1.332 write, with made-up words. A reply of several lines Side A types is one paste.
REPLY = 'Ship the pelican fix\n\n- keep the beak\n- drop the hat'


def wrapped(text, tag='d05e'):
    return f'<pasted_content id="{tag}">\n{text}\n</pasted_content id="{tag}">'


def user(uuid, content, at):
    return {'type': 'user', 'uuid': uuid, 'timestamp': at, 'cwd': '/code/app', 'gitBranch': 'main', 'message': {'role': 'user', 'content': content}}


def queued(uuid, prompt, at):
    return {'type': 'attachment', 'uuid': uuid, 'timestamp': at, 'attachment': {'type': 'queued_command', 'prompt': prompt, 'commandMode': 'prompt'}}


def reply(uuid, text, at):
    return {'type': 'assistant', 'uuid': uuid, 'timestamp': at, 'message': {'id': 'm-' + uuid, 'model': 'claude-opus-5-5',
                                                                           'content': [{'type': 'text', 'text': text}]}}


class UnwrapTests(unittest.TestCase):
    """The same cases as SideASessionKitTests/PastedContentTests, which the Swift PastedContent passes."""

    def test_a_reply_pasted_whole_shows_as_it_was_sent(self):
        self.assertEqual(sessions.unwrap_pastes(wrapped(REPLY)), REPLY)

    def test_typed_text_around_several_pastes_stays_and_each_paste_is_unwrapped(self):
        logged = 'Look at these\n\n\n\n' + wrapped('error: one\nerror: two', '6f64') + '\n\n\nAlso this ->\n\n' + wrapped('warning: three', '6f64') + '\n'
        self.assertEqual(sessions.unwrap_pastes(logged), 'Look at these\n\n\n\nerror: one\nerror: two\n\n\nAlso this ->\n\nwarning: three\n')
        six = '\n\n--\n\n'.join(wrapped(f'case {n}', '7ea6') for n in range(1, 7))
        self.assertEqual(sessions.unwrap_pastes(six), '\n\n--\n\n'.join(f'case {n}' for n in range(1, 7)))

    def test_a_tag_mentioned_in_a_sentence_stays_as_written(self):
        for text in ['It shows up wrapped as `<pasted_content id="d05e"> … </pasted_content id="d05e">` in the bubble.',
                     'Strip <pasted_content id="d05e">\nonly when it is a line of its own',
                     '<pasted_content id="d05e">\nhello',
                     '<pasted_content id="d05e">\nhello\n</pasted_content id="aaaa">',
                     '<pasted_content id="">\nhello\n</pasted_content id="">',
                     '<pasted_content id="d0 5e">\nhello\n</pasted_content id="d0 5e">']:
            self.assertEqual(sessions.unwrap_pastes(text), text)

    def test_tags_inside_a_paste_are_what_was_pasted(self):
        quoted = '```\n' + wrapped('hello') + '\n```'
        self.assertEqual(sessions.unwrap_pastes(wrapped(quoted, '6f64')), quoted)
        own = wrapped('before', '6f64')
        self.assertEqual(sessions.unwrap_pastes(wrapped(own, '6f64')), own)

    def test_a_cut_message_loses_the_opening_tag_of_the_paste_it_cut_through(self):
        self.assertEqual(sessions.unwrap_pastes('Fix this:\n<pasted_content id="fccb">\nline one\nline tw', truncated=True), 'Fix this:\nline one\nline tw')
        self.assertEqual(sessions.unwrap_pastes('<pasted_content id="fccb">\nline one\n</pasted_con', truncated=True), 'line one')
        self.assertEqual(sessions.unwrap_pastes('<pasted_content id="fccb">\nline one'), '<pasted_content id="fccb">\nline one')

    def test_the_prompt_is_what_was_pasted_and_claudes_own_notes_still_drop(self):
        self.assertEqual(sessions.prompt_text(wrapped(REPLY)), REPLY)
        self.assertEqual(sessions.prompt_text('[Image #1] \n\n' + wrapped(REPLY)), '[Image #1] \n\n' + REPLY)
        # A paste that starts like one of Claude Code's notes is still the user's: only the logged text says it's a note.
        self.assertEqual(sessions.prompt_text(wrapped('<system-reminder>\nfrom a log\n</system-reminder>')), '<system-reminder>\nfrom a log\n</system-reminder>')
        self.assertEqual(sessions.prompt_text('<system-reminder>\nnot typed\n</system-reminder>'), '')

    def test_a_remote_row_that_still_reads_as_a_paste_goes_as_logged(self):
        # A phone from before the Mac unwrapped shows the text as it comes, and a later one unwraps it once more, so this
        # one goes as Claude Code logged it: unwrapped once, by either, it is what was pasted.
        nested = wrapped(wrapped('hello'), '6f64')
        self.assertEqual(sessions.prompt_text(nested), wrapped('hello'))
        self.assertEqual(sessions.prompt_text(nested, remote=True), nested)
        self.assertEqual(sessions.prompt_text(wrapped(REPLY), remote=True), REPLY)


class PastedIndexTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name) / 'home'
        self.root = Path(self.temp.name) / 'SideA'
        self.project = self.home / '.claude/projects/-code-app'
        self.project.mkdir(parents=True)
        home = patch.object(Path, 'home', return_value=self.home)
        home.start()
        self.addCleanup(home.stop)

    def write(self, sid, entries):
        with open(self.project / f'{sid}.jsonl', 'w') as stream:
            for entry in entries:
                stream.write(json.dumps(entry, separators=(',', ':')) + '\n')

    def transcript(self):
        self.write('s', [user('u0', wrapped(REPLY), '2026-11-20T10:00:00Z'), reply('a0', 'Fixing the pelican.', '2026-11-20T10:00:05Z'),
                         queued('q1', wrapped('Also\nthe wings'), '2026-11-20T10:00:09Z'),
                         user('u1', [{'type': 'text', 'text': 'And this:\n\n' + wrapped('beak.png\nhat.png')}], '2026-11-20T10:00:20Z')])

    def test_titles_search_and_every_transcript_row_show_what_was_pasted(self):
        self.transcript()
        sessions.index(self.root)
        listed = sessions.recent(self.root)['sessions'][0]
        self.assertEqual((listed['title'], listed['first_prompt']), (' '.join(REPLY.split()), ' '.join(REPLY.split())))
        self.assertEqual([s['id'] for s in sessions.search(self.root, 'keep the beak')['sessions']], ['s'])
        self.assertEqual(sessions.search(self.root, 'pasted_content')['sessions'], [])
        users = [m for m in sessions.page(self.root, 's')['messages'] if m['role'] == 'user']
        self.assertEqual([m['text'] for m in users], [REPLY, 'Also\nthe wings', 'And this:\n\nbeak.png\nhat.png'])
        page = sessions.page(self.root, 's')
        self.assertEqual(sessions.message(self.root, 's', users[0]['seq'], page['generation'])['text'], REPLY)
        self.assertEqual(next(m['text'] for m in sessions.show(self.root, 's')['messages'] if m['role'] == 'user'), REPLY)

    def test_an_index_from_before_the_unwrap_loses_the_tags_without_leaving_the_list(self):
        self.transcript()
        sessions.index(self.root)
        sessions.page(self.root, 's')
        # As a version 7 bridge left it: the prompts, first prompt, prompt title and transcript rows as Claude Code logged them.
        db = sessions.connect(self.root)
        logged = {'u0': wrapped(REPLY), 'q1': wrapped('Also\nthe wings'), 'u1': 'And this:\n\n' + wrapped('beak.png\nhat.png')}
        for uuid, text in logged.items():
            db.execute("UPDATE msgs SET text=? WHERE uuid=? AND role='user'", (text, uuid))
        db.execute("UPDATE sessions SET first_prompt=?, title=? WHERE id='s'", (' '.join(logged['u0'].split())[:300], ' '.join(logged['u0'].split())[:200]))
        sessions.delete_rows(db, 's', 'title')
        sessions.add_rows(db, [(' '.join(logged['u0'].split())[:200], 's', '', 'title', None)])
        for seq, data in db.execute("SELECT seq, data FROM views WHERE session='s' AND role='user'").fetchall():
            row = json.loads(data)
            row['text'] = logged[row['uuid']]
            db.execute("UPDATE views SET data=? WHERE session='s' AND seq=?", (json.dumps(row), seq))
        db.execute('PRAGMA user_version=7')
        db.commit()
        db.close()
        self.assertIn('pasted_content', sessions.recent(self.root)['sessions'][0]['first_prompt'])
        # Until the index pass upgrades it, a phone still gets rows it can unwrap once.
        self.assertEqual(next(m['text'] for m in sessions.page(self.root, 's')['messages'] if m['role'] == 'user'), wrapped(REPLY))

        sessions.index(self.root)
        db = sessions.connect(self.root)
        self.assertEqual(db.execute('PRAGMA user_version').fetchone()[0], sessions.VERSION)
        self.assertEqual(db.execute("SELECT count(*) FROM msgs WHERE instr(text, 'pasted_content') > 0").fetchone()[0], 0)
        db.close()
        listed = sessions.recent(self.root)['sessions'][0]
        self.assertEqual((listed['title'], listed['first_prompt'], listed['prompts']), (' '.join(REPLY.split()), ' '.join(REPLY.split()), 2))
        self.assertEqual([s['id'] for s in sessions.search(self.root, 'Ship the pelican')['sessions']], ['s'])
        self.assertEqual([m['text'] for m in sessions.page(self.root, 's')['messages'] if m['role'] == 'user'],
                         [REPLY, 'Also\nthe wings', 'And this:\n\nbeak.png\nhat.png'])

    def test_an_older_index_upgrades_through_the_same_step(self):
        self.transcript()
        sessions.index(self.root)
        db = sessions.connect(self.root)
        db.execute("UPDATE msgs SET text=? WHERE uuid='u0' AND role='user'", (wrapped(REPLY),))
        db.execute('PRAGMA user_version=5')
        db.commit()
        db.close()
        sessions.index(self.root)
        db = sessions.connect(self.root)
        self.assertEqual(db.execute('PRAGMA user_version').fetchone()[0], sessions.VERSION)
        self.assertEqual(db.execute("SELECT text FROM msgs WHERE uuid='u0' AND role='user'").fetchone()[0], REPLY)
        db.close()


if __name__ == '__main__':
    unittest.main()
