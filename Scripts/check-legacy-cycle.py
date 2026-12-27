"""An old nested waiter holds a previously acquired lease absent from its record."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

old, new = map(Path, sys.argv[1:])

def helper(binary):
    return binary.with_name('agentlease-spike-helper')

with tempfile.TemporaryDirectory() as home:
    children = []
    root = Path(home)

    def start(binary, *args):
        p = subprocess.Popen([binary, 'exec', *args], env=dict(os.environ, AGENTLEASE_HOME=home),
                             stderr=subprocess.PIPE)
        children.append(p)
        return p

    def wait_for(predicate):
        deadline = time.monotonic() + 3
        while not predicate():
            assert time.monotonic() < deadline, 'cycle blocked'
            time.sleep(.01)

    def published(p):
        return any(json.loads(path.read_text())['coordinatorPID'] == p.pid
                   for path in (root / 'waits').glob('*.json'))

    try:
        # New holds b, then wants z. Old holds a, then wants b. High wants a and z.
        go = root / 'go'
        ready = root / 'ready'
        nested = start(new, '--resource', 'b', '--', helper(new), 'hold-lease-after-start',
                       home, go, ready, ready, 'z')
        wait_for(lambda: any(json.loads(p.read_text())['state'] == 'handoffPrepared'
                             for p in (root / 'runs').glob('*.json')))
        bridge = start(old, '--resource', 'a', '--', helper(old), 'hold-lease', home,
                       root / 'old-ready', root / 'old-ready', 'b')
        wait_for(lambda: published(bridge))
        high = start(new, '--priority', 'high', '--resource', 'a', '--resource', 'z', '--', '/usr/bin/true')
        wait_for(lambda: published(high))
        go.touch()
        wait_for(ready.exists)
        for child in children:
            assert child.wait(3) == 0, child.stderr.read()
    finally:
        for child in children:
            child.kill()
            child.wait()
print("Legacy nested bridge drained")
