"""Run seeded mixed batches for the requested duration, draining between batches."""
from collections import Counter
import fcntl
import json
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile
import time

kinds = {
    'compile': {'host:compile': 'exclusive'},
    'test': {'host:test': 'shared'},
    'parallel-test': {'host:parallel-test': 'exclusive', 'host:test': 'shared'},
    'performance-test': {'host:compile': 'exclusive', 'host:test': 'exclusive'}
}

def worker(kind, duration):
    # Independent shadow locks detect incompatible simultaneous child lifetimes.
    leases = json.loads(os.environ['AGENTLEASE_LEASE_DESCRIPTORS'])['leases']
    assert {item['resource']: item['mode'] for item in leases} == kinds[kind]
    files = []
    for item in leases:
        assert os.path.samestat(os.fstat(item['descriptor']), os.stat(item['path']))
        shadow = open(Path(os.environ['AGENTLEASE_HOME'], item['resource']), 'a')
        mode = fcntl.LOCK_SH if item['mode'] == 'shared' else fcntl.LOCK_EX
        fcntl.flock(shadow, mode | fcntl.LOCK_NB)
        files.append(shadow)
    time.sleep(float(duration))
    for file in files:
        file.close()

def stress(binary, duration):
    random.seed(713)
    end = time.monotonic() + float(duration)
    counts = Counter()
    promotions = Counter()
    longest = 0
    with tempfile.TemporaryDirectory() as home:
        env = dict(os.environ, AGENTLEASE_HOME=home)
        while time.monotonic() < end:
            start = time.monotonic()
            children = {}
            commands = []
            try:
                for _ in range(20):
                    kind = random.choice(list(kinds))
                    timeout = random.choice([None, None, None, '0', '.15'])
                    options = ['--wait-seconds', timeout] if timeout else []
                    p = subprocess.Popen([binary, 'exec', '--kind', kind, '--priority',
                                          random.choice(['normal', 'high']), *options, '--',
                                          sys.executable, __file__, 'worker', kind,
                                          str(random.uniform(.02, .10))], env=env, stderr=subprocess.PIPE)
                    children[p] = timeout
                time.sleep(random.uniform(.05, .25))
                report = subprocess.run([binary, 'queue', '--json'], env=env, capture_output=True,
                                        timeout=3, check=True)
                entries = json.loads(report.stdout)['entries']
                ids = [row['id'] for row in entries]
                assert len(ids) == len(set(ids))
                for target in random.sample(ids, min(3, len(ids))):
                    commands.append(subprocess.Popen([binary, 'promote', target], env=env, stderr=subprocess.PIPE))
                # Race publication, promotion and a killed job or command.
                victims = random.sample(list(children), 3)
                for p in victims:
                    p.kill()
                interrupted = None
                if commands and random.random() < .25:
                    time.sleep(random.uniform(0, .04))
                    interrupted = random.choice(commands)
                    interrupted.kill()
                for command in commands:
                    code = command.wait(timeout=4)
                    # A queued acquisition may finish before the CLI reaches it.
                    assert code in (0, 1) or (command is interrupted and code == -9), command.stderr.read()
                    promotions[code] += 1
                for p, timeout in children.items():
                    code = p.wait(timeout=max(0, 15 - (time.monotonic() - start)))
                    assert code == 0 or (timeout and code == 75) or (p in victims and code == -9), p.stderr.read()
                    counts[code] += 1
            finally:
                for p in [*children, *commands]:
                    p.kill()
                    p.wait()
            longest = max(longest, time.monotonic() - start)
            for path in Path(home, 'locks').glob('*'):
                with path.open('r+') as file:
                    fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            cleanup = subprocess.run([binary, 'cleanup', '--execute', '--older-than-days', '0', '--json'],
                                     env=env, capture_output=True)
            assert cleanup.returncode == 0, (cleanup.stdout, cleanup.stderr)
            for subdir in ['waits', 'locks', 'runs']:
                assert not list(Path(home, subdir).glob('*')), subdir
    print('work', dict(counts), 'promotions', dict(promotions), 'longest batch', longest)

if sys.argv[1] == 'worker':
    worker(*sys.argv[2:])
else:
    stress(*sys.argv[1:])
