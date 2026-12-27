"""Race independent pause commands against a busy registry with a large policy."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

def until(predicate):
    end = time.monotonic() + 6
    while not predicate():
        assert time.monotonic() < end
        time.sleep(.02)

with tempfile.TemporaryDirectory() as home:
    root = Path(home)
    env = dict(os.environ, AGENTLEASE_HOME=home)
    policy = {f'suite{i}': {'shared': [f'resource:{i}:{j}' for j in range(25)]} for i in range(3)}
    (root / 'policy.json').write_text(json.dumps(policy))
    children = []

    def start(*args):
        p = subprocess.Popen([sys.argv[1], *args], env=env, stderr=subprocess.PIPE)
        children.append(p)
        return p

    def race():
        contenders = [start('pause') for _ in range(16)]
        until(lambda: sum(p.poll() is None for p in contenders) == 1)
        for p in contenders:
            if p.poll() is not None:
                assert p.returncode == 1 and b'already' in p.stderr.read()
        return next(p for p in contenders if p.poll() is None)

    try:
        holder = start('exec', '--kind', 'compile', '--', '/bin/sh', '-c',
                       'touch "$1"; exec sleep 60', 'sh', root / 'ready')
        until((root / 'ready').exists)
        pending = race()
        until(lambda: list((root / 'waits').glob('*.json')))
        assert start('exec', '--kind', 'suite2', '--wait-seconds', '0', '--', '/usr/bin/true').wait(3) == 75
        pending.kill()
        pending.wait()
        assert start('exec', '--kind', 'suite2', '--wait-seconds', '0', '--', '/usr/bin/true').wait(1) == 0
        holder.kill()
        holder.wait()
        paused = race()
        until(lambda: len(list((root / 'locks').glob('*.lock'))) == 78)
        assert start('exec', '--kind', 'suite1', '--wait-seconds', '0', '--', '/usr/bin/true').wait(3) == 75
        paused.send_signal(signal.SIGINT)
        assert paused.wait(3) == 0 and b'Mac is quiet' in paused.stderr.read()
        assert start('exec', '--kind', 'suite1', '--wait-seconds', '0', '--', '/usr/bin/true').wait(3) == 0
    finally:
        for p in children:
            p.kill()
            p.wait()
print('One winner in each race, all 78 policy names covered')
