"""Keep submitting short readers while a writer drains existing work."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

for performance in [False, True]:
    with tempfile.TemporaryDirectory() as home:
        env = dict(os.environ, AGENTLEASE_HOME=home)
        children = []

        def start(options, script):
            p = subprocess.Popen([Path(sys.argv[1]).absolute(), 'exec', *options, '--', '/bin/sh', '-c', script],
                                 cwd=home, env=env, stderr=subprocess.DEVNULL)
            children.append(p)
            return p

        def until(predicate):
            deadline = time.monotonic() + 4
            while not predicate():
                assert time.monotonic() < deadline
                time.sleep(.005)

        try:
            active = start(['--kind', 'test'], 'touch reading; while [ ! -f release ]; do sleep .02; done')
            until(Path(home, 'reading').exists)
            if performance:
                start(['--kind', 'compile'], 'touch compiling; while [ ! -f release ]; do sleep .02; done')
                until(Path(home, 'compiling').exists)
            writer = start(['--kind', 'performance-test'] if performance else ['--resource', 'host:test'],
                           'echo writer >> order; sleep .1')
            until(lambda: any(json.loads(p.read_text())['coordinatorPID'] == writer.pid
                              for p in Path(home, 'waits').glob('*.json')))
            for i in range(32):
                start(['--kind', 'test'], 'echo reader >> order; sleep .1')
                if i == 6:
                    Path(home, 'release').touch()
                time.sleep(.025)
            assert writer.poll() == 0
            assert all(child.wait(timeout=4) == 0 for child in children)
            assert Path(home, 'order').read_text().splitlines() == ['writer'] + ['reader'] * 32
        finally:
            for child in children:
                child.kill()
                child.wait()
print('Both streams drained')
