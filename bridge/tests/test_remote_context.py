import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from test_remote import reply, result, sessions, user

BUDGET = 96 << 10


def steps(prefix, count, lines=80, at='2026-10-01T10:05:00Z'):
    """`count` Bash calls with their results; 80 lines of output fill a result's 4,000 characters."""
    entries = []
    for n in range(count):
        call = f'toolu_{prefix}_{n}'
        entries += [reply(f'{prefix}c{n}', tools=[(call, 'Bash', {'command': f'npm test -- --shard {n}'})], at=at),
                    result(f'{prefix}r{n}', call, '\n'.join(f'{prefix} {n} line {k} ' + 'x' * 60 for k in range(lines)), at=at)]
    return entries


class ContextPageTests(unittest.TestCase):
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

    def page(self, sid, **options):
        return sessions.page(self.root, sid, **{'limit': 50, 'max_bytes': BUDGET, **options})

    def long_turn(self):
        thinking = {'type': 'assistant', 'uuid': 'think', 'timestamp': '2026-10-01T10:04:00Z',
                    'message': {'id': 'm-think', 'content': [{'type': 'thinking', 'thinking': 'Which shard fails?', 'signature': 's'}]}}
        self.write('s', [user('u0', 'Fix the flaky build'), reply('a0', 'Fixed: the cache key was wrong.'),
                         user('u1', 'Now make the whole suite pass', at='2026-10-01T10:03:00Z'), reply('b0', 'Running every shard.'),
                         thinking, *steps('p', 160), reply('b1', 'Half the shards pass.'), *steps('q', 160)])

    def test_a_long_turns_newest_page_brings_the_last_two_prompts_and_the_replies_between(self):
        self.long_turn()
        plain = self.page('s')
        self.assertNotIn('context', plain)
        self.assertEqual({m['role'] for m in plain['messages']}, {'tools'}, 'the newest page of a long turn is all steps')

        page = self.page('s', context=2)
        context, messages = page['context'], page['messages']
        self.assertEqual([(m['uuid'], m['role']) for m in context],
                         [('u0', 'user'), ('a0', 'assistant'), ('u1', 'user'), ('b0', 'assistant'), ('b1', 'assistant')])
        self.assertLess(context[-1]['seq'], messages[0]['seq'])
        self.assertEqual(page['before'], f"{page['generation']}.{messages[0]['seq']}.{page['after'].split('.')[2]}",
                         'before still points before the page rows')
        self.assertLessEqual(len(json.dumps(context + messages)), BUDGET + 2048)
        self.assertEqual(messages[-1]['seq'], page['count'] - 1)
        self.assertEqual([m['seq'] for m in messages], list(range(messages[0]['seq'], page['count'])))

        earlier = self.page('s', before=page['before'], context=2)
        self.assertNotIn('context', earlier, 'only the newest page has context')
        self.assertEqual(earlier['messages'][-1]['seq'], messages[0]['seq'] - 1, 'the left-out rows page in as before')

    def test_one_prompt_reaches_back_only_to_the_last(self):
        self.long_turn()
        page = self.page('s', context=1)
        self.assertEqual([m['uuid'] for m in page['context']], ['u1', 'b0', 'b1'])

    def test_a_page_that_holds_its_prompts_has_empty_context(self):
        self.write('s', [user('u0', 'Hi'), reply('a0', 'Hello'), user('u1', 'Bye'), reply('a1', 'Goodbye')])
        page = self.page('s', context=2)
        self.assertEqual(page['context'], [])
        self.assertEqual(page['messages'], self.page('s')['messages'])

    def test_a_conversation_with_one_prompt_reaches_its_start(self):
        self.write('s', [user('u0', 'Make the suite pass'), reply('b0', 'Running every shard.'), *steps('p', 200)])
        page = self.page('s', context=2)
        self.assertEqual([m['uuid'] for m in page['context']], ['u0', 'b0'])
        self.assertEqual(page['context'][0]['seq'], 0)

    def test_the_pages_oldest_rows_make_way_and_its_replies_join_the_context(self):
        self.write('s', [user('u0', 'First ' + 'a' * 3000), reply('a0', 'One'), user('u1', 'Second'), *steps('p', 40, lines=3),
                         reply('b1', 'Still going ' + 'z' * 1500), *steps('q', 16, lines=3)])
        budget = 12 << 10
        plain = self.page('s', max_bytes=budget)
        self.assertGreater([m['role'] for m in plain['messages']].count('tools'), 1)
        self.assertIn('b1', [m['uuid'] for m in plain['messages']])
        page = self.page('s', max_bytes=budget, context=2)
        self.assertEqual([m['uuid'] for m in page['context']], ['u0', 'a0', 'u1', 'b1'])
        self.assertEqual({m['role'] for m in page['messages']}, {'tools'})
        self.assertGreater(page['messages'][0]['seq'], plain['messages'][0]['seq'])
        self.assertLessEqual(len(json.dumps(page['context'] + page['messages'])), budget + 2048)

    def test_a_tight_budget_keeps_a_row_and_the_newest_context(self):
        self.write('s', [user('u0', 'First ' + 'a' * 5000), reply('a0', 'One ' + 'b' * 5000), user('u1', 'Second'), *steps('p', 20)])
        page = self.page('s', max_bytes=6 << 10, context=2)
        self.assertEqual(len(page['messages']), 1)
        self.assertEqual([m['uuid'] for m in page['context']], ['u1'])

    def test_context_is_asked_only_of_the_newest_page(self):
        self.long_turn()
        newest = self.page('s')
        self.assertNotIn('context', self.page('s', after=newest['after'], context=2))
        self.assertNotIn('context', self.page('s', around='u1', context=2))
        self.assertNotIn('context', self.page('s', context=0))
        self.assertEqual([m['uuid'] for m in self.page('s', context=99)['context'] if m['role'] == 'user'], ['u0', 'u1'],
                         'as many as it has, up to CONTEXT_PROMPTS')


if __name__ == '__main__':
    unittest.main()
