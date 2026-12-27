"""Measure aggregate CPU of 20 settled waiters, excluding startup and shutdown (Darwin)."""
import argparse
import ctypes
import os
from pathlib import Path
import subprocess
import tempfile
import time

usage = ctypes.CDLL('/usr/lib/libproc.dylib').proc_pid_rusage


def cpu(process):
    # rusage_info_v0 begins with a 16-byte UUID then user and system nanoseconds.
    info = (ctypes.c_uint64 * 64)()
    if usage(process.pid, 0, ctypes.byref(info)) or process.poll() is not None:
        raise RuntimeError("waiter exited or unavailable")
    return info[2] + info[3]


def until(predicate):
    end = time.monotonic() + 2
    while not predicate():
        if time.monotonic() > end:
            raise RuntimeError("waiters did not settle")
        time.sleep(.01)


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("binary", type=Path)
parser.add_argument("seconds", type=float)
parser.add_argument("--slots", action="store_true", help="hold a separate slot in each waiter")
parser.add_argument("--cycle", action="store_true", help="also queue high work needing all 20 slots")
args = parser.parse_args()
nested = args.slots or args.cycle
if nested and args.seconds > 3:
    parser.error("use a sample of at most three seconds because the nested test helper times out after five")

with tempfile.TemporaryDirectory() as home:
    children = []
    root = Path(home)
    binary = args.binary.absolute()
    helper = binary.with_name('agentlease-spike-helper')

    def start(*command):
        child = subprocess.Popen([binary, 'exec', *command], stderr=subprocess.DEVNULL,
                                 env=dict(os.environ, AGENTLEASE_HOME=home))
        children.append(child)
        return child

    try:
        start('--resource', 'work', '--', '/bin/sh', '-c', 'touch "$1"; exec /bin/sleep 120',
              'sh', root / 'busy')
        until((root / 'busy').exists)
        waiters = []
        for i in range(20):
            if nested:
                p = start('--resource', f'slot:{i}', '--', helper, 'hold-lease', home,
                          root / f'ready{i}', root / 'release', 'work')
            else:
                p = start('--resource', 'work', '--', '/bin/sleep', '120')
            waiters.append(p)
        waits = root / 'waits'
        until(lambda: len(list(waits.glob('*.json'))) == 20)
        if args.cycle:
            slots = [arg for i in range(20) for arg in ('--resource', f'slot:{i}')]
            start('--priority', 'high', *slots, '--resource', 'work', '--', '/usr/bin/true')
            until(lambda: len(list(waits.glob('*.json'))) == 21)
        time.sleep(.55 if nested else 2)
        start_time = time.monotonic()
        initial = sum(map(cpu, waiters))
        time.sleep(args.seconds)
        seconds = (sum(map(cpu, waiters)) - initial) / 1e9
        elapsed = time.monotonic() - start_time
        assert all(child.poll() is None for child in children)
        print(f'{seconds:.5f} CPU seconds in {elapsed:.3f}s = {100*seconds/elapsed:.3f}% of one core')
    finally:
        for p in reversed(children):
            p.kill()
            p.wait()
