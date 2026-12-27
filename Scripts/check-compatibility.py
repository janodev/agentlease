"""Supply a 06ba688 binary and the candidate. Exercise both directions in private roots."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

old, new = sys.argv[1:]

def until(predicate):
    end = time.monotonic() + 4
    while time.monotonic() < end:
        if predicate():
            return
        time.sleep(.01)
    raise AssertionError('condition never became true')

for first, second in [(old, new), (new, old)]:
    with tempfile.TemporaryDirectory() as home:
        env = dict(os.environ, AGENTLEASE_HOME=home)
        waits = Path(home, 'waits')
        marker = Path(home, 'ready')
        children = []

        def start(binary, *args, command=('/usr/bin/true',)):
            p = subprocess.Popen([binary, 'exec', *args, '--', *command], env=env, stderr=subprocess.PIPE)
            children.append(p)
            return p

        def probe(binary, resource, expected):
            p = start(binary, '--wait-seconds', '0', '--resource', resource)
            assert p.wait(3) == expected, p.stderr.read()

        try:
            owner = start(first, '--resource', 'a', command=('/bin/sh', '-c', 'touch "$1"; exec sleep 60', 'sh', marker))
            until(marker.exists)
            probe(second, 'a', 75)
            # Old status decodes new metadata, and new status decodes old metadata.
            status = json.loads(subprocess.check_output([second, 'status', '--json'], env=env))
            assert status['entries'][0]['lastOwner']['resourceName'] == 'a'
            waiter = start(second, '--resource', 'a', '--resource', 'z',
                           *(['--priority', 'high'] if second == new else []))
            until(lambda: list(waits.glob('*.json')))
            record = next(waits.glob('*.json'))
            data = json.loads(record.read_text())
            assert data['schemaVersion'] == 1 and data['coordinatorPID'] == waiter.pid
            assert ('priority' in data) == (second == new)
            # Legacy waiters have no rank. Old arrivals ignore even a live high reservation.
            probe(first, 'z', 0)
            probe(new, 'z', 75 if second == new else 0)
            assert record.exists()
            subprocess.run([first, 'cleanup', '--execute', '--json'], env=env, check=True, stdout=subprocess.DEVNULL)
            assert record.exists()
            owner.kill()
            owner.wait()
            assert waiter.wait(3) == 0
            assert not list(waits.iterdir())
            Path(home, 'policy.json').write_text('{"compile":{"exclusive":["a"],"priority":"high"}}')
            assert start(old, '--kind', 'compile').wait(3) == 64
            assert start(new, '--kind', 'compile').wait(3) == 0
        finally:
            for p in children:
                p.kill()
                p.wait()
print("Both directions passed")
