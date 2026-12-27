"""Measure aggregate CPU of 20 settled waiters, excluding startup and shutdown (Darwin)."""
import ctypes
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

usage = ctypes.CDLL('/usr/lib/libproc.dylib').proc_pid_rusage

def cpu(process):
    # rusage_info_v0 begins with a 16-byte UUID then user and system nanoseconds.
    info = (ctypes.c_uint64 * 64)()
    if usage(process.pid, 0, ctypes.byref(info)) or process.poll() is not None:
        raise RuntimeError("waiter exited or unavailable")
    return info[2] + info[3]

with tempfile.TemporaryDirectory() as home:
    children = []
    try:
        for i in range(21):
            p = subprocess.Popen([sys.argv[1], 'exec', '--resource', 'bench', '--',
                                  '/bin/sleep', '120'], stderr=subprocess.DEVNULL,
                                 env=dict(os.environ, AGENTLEASE_HOME=home))
            children.append(p)
            if i == 0:
                time.sleep(.5)
        time.sleep(2)
        assert len(list(Path(home, 'waits').glob('*.json'))) == 20
        start = time.monotonic()
        initial = sum(map(cpu, children[1:]))
        time.sleep(float(sys.argv[2]))
        seconds = (sum(map(cpu, children[1:])) - initial) / 1e9
        elapsed = time.monotonic() - start
        print(f'{seconds:.5f} CPU seconds in {elapsed:.3f}s = {100*seconds/elapsed:.3f}% of one core')
    finally:
        for p in reversed(children):
            p.kill()
            p.wait()
