"""Opt-in live test. Uses the running Mac app and its usual receipts/Telegram mirroring.

Run python3 tests/live-native-smoke.py /path/to/Clinqy.app after opening that exact build.
Use --timings for local CLI round trips. These include process startup and exclude model calls.
"""
import argparse
import json
import pathlib
import plistlib
import re
import subprocess
import tempfile
import time
import uuid


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def exercise(exe, root, timings=False):
    def call(op, **params):
        start = time.perf_counter()
        raw = subprocess.run([exe, 'control', op, json.dumps(params)],
                             capture_output=True, timeout=35)
        require(bool(raw.stdout), 'No reply to ' + op)
        reply = json.loads(raw.stdout)
        if timings:
            elapsed = (time.perf_counter() - start) * 1000
            action = params.get('action', {}).get('do', op)
            result = 'rejected' if reply.get('isError') else 'returned'
            print(f'{action} {result} in {elapsed:.0f} ms')
        return reply

    def checked(op, **params):
        value = call(op, **params)
        if value.get('isError'):
            raise RuntimeError(value.get('structuredContent', {}).get('summary') or op + ' rejected')
        return value.get('structuredContent', {})

    def element(screen, role, name):
        matches = re.findall(r'^(e\d+) ' + role + ': ' + re.escape(name) + r'\b', screen, re.M)
        require(len(matches) == 1, 'Expected one ' + name)
        return matches[0]

    identifier = 'local.clinqy.fixture.run' + uuid.uuid4().hex
    contents = root / 'Clinqy Lab.app' / 'Contents'
    binary = contents / 'MacOS' / 'Clinqy Lab'
    binary.parent.mkdir(parents=True)
    (contents / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': identifier, 'CFBundleName': 'Clinqy Lab',
        'CFBundleExecutable': binary.name, 'CFBundlePackageType': 'APPL',
    }))
    subprocess.run(['swiftc', pathlib.Path(__file__).with_name('NativeLab.swift'), '-o', binary], check=True)
    subprocess.run(['open', '-g', contents.parent, '--args', root], check=True)
    ready = root / 'ready'
    session = None
    try:
        for _ in range(100):
            if ready.exists():
                break
            time.sleep(0.1)
        require(ready.exists(), 'Fixture did not start')
        first = checked('observe', app=identifier,
                        task='In the disposable Clinqy Lab, type Solar Lab in Project title and click Preview result once.')
        session = first['session']
        field = element(first['screen'], 'TextField', 'Project title')
        result = checked('act', session=session, observation=first['observation'],
                         action={'do': 'type', 'id': field, 'text': 'Solar Lab'})
        require(result.get('delivery') == 'delivered', 'Typing was not delivered')
        stale = call('act', session=session, observation=first['observation'],
                     action={'do': 'click', 'id': element(first['screen'], 'Button', 'Preview result')})
        require(stale.get('isError') and 'consumed' in stale['content'][0]['text'], 'Stale click was accepted')
        current = checked('observe', session=session)
        require('Window: Clinqy Lab' in current['screen'], 'Lost the window title during refresh')
        require('Solar Lab' in current['screen'] and not (root / 'result').exists(), 'Unexpected fixture state')
        checked('act', session=session, observation=current['observation'],
                action={'do': 'click', 'id': element(current['screen'], 'Button', 'Preview result')})
        final = checked('observe', session=session)
        expected = 'Result Solar Lab 1'
        status = checked('verify', session=session, observation=final['observation'], action={'text': expected})
        require(status['status'] == 'confirmed' and (root / 'result').read_text() == expected,
                'Visible result or independent click count did not match')
        checked('release', session=session, complete=True)
        session = None
        print('PASS: native typing, stale token refusal, exactly one click, visible and independent verification')
    finally:
        (root / 'stop').touch()
        if session:
            call('release', session=session, complete=False)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=pathlib.Path)
    parser.add_argument('--timings', action='store_true', help='Show local round-trip times')
    options = parser.parse_args()
    app = options.app.resolve()
    command = app / 'Contents' / 'MacOS' / 'Clinqy'
    subprocess.run([command, '--check-desktop'], check=True)
    with tempfile.TemporaryDirectory(prefix='clinqy-native-') as directory:
        exercise(command, pathlib.Path(directory), options.timings)
