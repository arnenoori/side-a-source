import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location('perf_summary', Path(__file__).resolve().parents[1] / 'perf-summary.py')
perf = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(perf)


def line(message, **more):
    return {'eventMessage': message, 'timestamp': '2026-11-25 10:00:00.000000-0800', **more}


class PerfSummaryTests(unittest.TestCase):
    def test_log_reader_filters_test_processes_unless_requested(self):
        entries = [line('slow: bridge live 1500 ms', processImagePath='/Applications/SideA.app/Contents/MacOS/SideA'),
                   line('slow: bridge live 9000 ms', processImagePath='/build/swiftpm-testing-helper'),
                   line('slow: bridge live 8000 ms'), line('slow: bridge live 7000 ms', processImagePath='/bin/SideA-helper')]
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'log.ndjson'
            path.write_text('\n'.join(json.dumps(entry) for entry in entries) + '\nnot json\n[]\n')
            self.assertEqual(list(perf.read(24, path)), entries[:1])
            self.assertEqual(list(perf.read(24, path, all_processes=True)), entries)
            with patch('sys.argv', ['perf-summary.py', '--input', str(path), '--all-processes']), patch('builtins.print') as output:
                perf.main()
            self.assertTrue(any('9000ms' in str(call) for call in output.call_args_list))

    def test_start_steps_are_counted_every_time_not_only_when_slow(self):
        times, stalls = perf.gather([
            line('took: start launcher 412 ms'), line('took: start launcher 2630 ms'), line('took: start listed 3100 ms'),
            line('slow: bridge live 1500 ms'), line('took: bridge live 9 ms'), line('took: start 12 ms'),
        ])
        self.assertEqual(times[('start', 'launcher')], [412.0, 2630.0])
        self.assertEqual(times[('start', 'listed')], [3100.0])
        # Only steps of a start are read from "took:" lines; a bridge call is known from its signposts and slow lines.
        self.assertEqual(times[('bridge', 'live')], [1500.0])
        self.assertNotIn(('start', ''), times)
        self.assertEqual(stalls, [])
        table = perf.table(times, 'start', 10)
        self.assertIn('launcher', table)
        self.assertLess(table.index('listed'), table.index('launcher'))

    def test_a_log_without_starts_says_so(self):
        times, _ = perf.gather([line('slow: route v1/state 1200 ms')])
        self.assertEqual(perf.table(times, 'start', 10), 'No start calls in the log.\n')
        self.assertIn('v1/state', perf.table(times, 'route', 10))

    def test_signposts_still_time_bridge_calls(self):
        begin = {'signpostType': 'begin', 'signpostName': 'bridge', 'signpostID': 7}
        end = {'signpostType': 'end', 'signpostName': 'bridge', 'signpostID': 7}
        times, _ = perf.gather([
            {**line('live'), **begin},
            {**line('live'), **end, 'timestamp': '2026-11-25 10:00:00.250000-0800'},
        ])
        self.assertEqual([round(value) for value in times[('bridge', 'live')]], [250])


if __name__ == '__main__':
    unittest.main()
