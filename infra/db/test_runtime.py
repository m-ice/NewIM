from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from runtime import Commands, Database, Failure


class ReadinessTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.commands = Commands(Path(directory.name) / 'commands')
        self.database = Database(self.commands, None, None)

    def test_retries_both_timed_out_probes_and_waits_for_final_server(self):
        timeout = subprocess.TimeoutExpired('docker exec', 5)
        initializing = subprocess.CompletedProcess([], 0, b'bash\n', b'')
        postgres = subprocess.CompletedProcess([], 0, b'postgres\n', b'')
        ready = subprocess.CompletedProcess([], 0, b'', b'')
        with patch('runtime.subprocess.run', side_effect=[timeout, initializing, postgres, timeout, postgres, ready]), \
                patch('runtime.time.sleep'):
            self.database.ready()

        self.assertEqual([(entry['label'], entry['exit_code']) for entry in self.commands.records], [
            ('final-server-process', 124),
            ('final-server-process', 0),
            ('final-server-process', 0),
            ('database-readiness', 124),
            ('final-server-process', 0),
            ('database-readiness', 0),
        ])

    def test_retries_share_one_deadline(self):
        elapsed = 0.0
        timeouts = []

        def advance(delay):
            nonlocal elapsed
            elapsed += delay

        def slow_probe(argv, *, timeout, **options):
            timeouts.append(timeout)
            advance(timeout)
            raise subprocess.TimeoutExpired(argv, timeout)

        with patch('runtime.subprocess.run', side_effect=slow_probe), \
                patch('runtime.time.monotonic', side_effect=lambda: elapsed), \
                patch('runtime.time.sleep', side_effect=advance):
            with self.assertRaisesRegex(Failure, '^database readiness deadline exceeded$'):
                self.database.ready()

        self.assertAlmostEqual(elapsed, 60)
        self.assertEqual(timeouts[0], 5)
        self.assertGreater(timeouts[-1], 0)
        self.assertLess(timeouts[-1], 5)
        self.assertTrue(all(entry['exit_code'] == 124 for entry in self.commands.records))

    def test_rejects_ready_result_at_deadline(self):
        elapsed = 0

        def probe(argv, **options):
            nonlocal elapsed
            if argv[3] == 'cat':
                return subprocess.CompletedProcess(argv, 0, b'postgres\n', b'')
            elapsed = 60
            return subprocess.CompletedProcess(argv, 0, b'', b'')

        with patch('runtime.subprocess.run', side_effect=probe), \
                patch('runtime.time.monotonic', side_effect=lambda: elapsed), \
                patch('runtime.time.sleep'):
            with self.assertRaisesRegex(Failure, '^database readiness deadline exceeded$'):
                self.database.ready()
