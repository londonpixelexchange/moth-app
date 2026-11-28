#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Check external-process CPU units against Python's process CPU clock."""
import ctypes
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class Metrics(ctypes.Structure):
    _fields_ = [(name, ctypes.c_uint64) for name in (
        'cpu_ns', 'physical_bytes', 'resident_bytes', 'peak_physical_bytes',
        'interrupt_wakeups', 'package_idle_wakeups', 'energy_nj')]
    _fields_ += [('process_start_seconds', ctypes.c_double), ('energy_supported', ctypes.c_int)]


@unittest.skipUnless(sys.platform == 'darwin', 'macOS process metrics')
class ProcessMetricsTests(unittest.TestCase):
    def test_external_cpu_matches_independent_process_clock(self):
        with tempfile.TemporaryDirectory(prefix='moth-metrics-test-') as folder:
            library = Path(folder) / 'metrics.dylib'
            subprocess.run(['/usr/bin/clang', '-O2', '-dynamiclib',
                            str(ROOT / 'Moth/Native/MothBenchmark.c'), '-o', str(library)], check=True)
            lib = ctypes.CDLL(str(library))
            lib.moth_benchmark_metrics.argtypes = [ctypes.c_int, ctypes.POINTER(Metrics)]
            child = subprocess.Popen([sys.executable, '-u', '-c', '''
import sys,time
print('ready',flush=True)
sys.stdin.readline()
start=time.process_time_ns()
while time.process_time_ns()-start < 150_000_000: pass
print(time.process_time_ns()-start,flush=True)
sys.stdin.readline()
'''], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            try:
                self.assertEqual(child.stdout.readline().strip(), 'ready')
                before = Metrics()
                self.assertEqual(lib.moth_benchmark_metrics(child.pid, ctypes.byref(before)), 0)
                child.stdin.write('go\n'); child.stdin.flush()
                independent = int(child.stdout.readline())
                after = Metrics()
                self.assertEqual(lib.moth_benchmark_metrics(child.pid, ctypes.byref(after)), 0)
                measured = after.cpu_ns - before.cpu_ns
                self.assertAlmostEqual(measured / independent, 1.0, delta=0.15)
            finally:
                child.stdin.close()
                child.wait(timeout=5)
                child.stdout.close()


if __name__ == '__main__':
    unittest.main()
