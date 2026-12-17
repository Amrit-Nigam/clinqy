"""Opt-in Mac test using the running Clinqy app and a disposable Brave profile.

Run python3 tests/live-browser-smoke.py /Applications/Clinqy.app with Brave closed.
Uses normal task receipts and any configured Telegram mirroring. No model request.
"""
import argparse
import http.server
import json
from pathlib import Path
import queue
import re
import subprocess
import tempfile
import threading
import time
import uuid

BRAVE = Path('/Applications/Brave Browser.app/Contents/MacOS/Brave Browser')
PAGE = b"""<!doctype html><meta charset="utf-8"><title>Solar Lab</title>
<label>Project title <input id="project" autocomplete="off"></label>
<button id="preview">Preview result</button>
<p id="summary">No preview yet</p>
<script>
let count = 0;
document.querySelector('#preview').onclick = () => {
  const text = "Solar Lab result " + document.querySelector('#project').value + " count " + (++count);
  document.querySelector('#summary').textContent = text;
  fetch('/receipt', {method: 'POST', body: text});
};
</script>"""


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def exercise(exe, route, receipts):
    def call(op, **params):
        proc = subprocess.run([exe, 'control', op, json.dumps(params)], capture_output=True, timeout=35)
        require(proc.stdout, 'No reply to ' + op)
        result = json.loads(proc.stdout)
        if result.get('isError'):
            raise RuntimeError(result['content'][0]['text'][:240])
        return result.get('structuredContent', {})

    def act(view, field, kind, **args):
        require(route in view['screen'], 'Lost the disposable tab')
        ids = re.findall(r'^(w\d+) (?:text|button): ' + re.escape(field) + r'\b', view['screen'], re.M)
        require(len(ids) == 1, 'Expected one ' + field)
        result = call('act', session=session, observation=view['observation'],
                      action={'do': kind, 'id': ids[0], **args})
        require(result['delivery'] == 'delivered', kind + ' failed')

    task = 'In Solar Lab type Helios into Project title and click Preview result once. Verify the result.'
    first = call('observe', app='com.brave.Browser', tab=route, task=task)
    session = first['session']
    try:
        act(first, 'Project title', 'type', text='Helios')
        current = call('observe', session=session)
        require('Helios' in current['screen'] and receipts.empty(), 'Incorrect field value or early click')
        act(current, 'Preview result', 'click')
        expected = 'Solar Lab result Helios count 1'
        require(receipts.get(timeout=5) == expected, 'Server received an unexpected result')
        final = call('observe', session=session)
        require(route in final['screen'] and expected in final['screen'], 'Result missing from target page')
        confirmed = call('verify', session=session, observation=final['observation'], action={'text': expected})
        require(confirmed['status'] == 'confirmed' and receipts.empty(), 'Verification failed or duplicate click')
        call('release', session=session, complete=True)
        session = None
        print('PASS bundled extension, pinned tab, typing, one click and independent result verification')
    finally:
        if session:
            call('release', session=session, complete=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    contents = parser.parse_args().app.resolve() / 'Contents'
    exe = contents / 'MacOS' / 'Clinqy'
    extension = contents / 'Resources' / 'extension'
    require(BRAVE.exists() and (extension / 'manifest.json').exists(), 'Brave and bundled extension required')
    require(subprocess.run(['pgrep', '-x', 'Brave Browser'], stdout=subprocess.DEVNULL).returncode == 1,
            'Use an idle Mac with Brave closed')
    subprocess.run([exe, '--check-desktop'], check=True)
    route = '/solar-lab-' + uuid.uuid4().hex
    loaded, receipts = threading.Event(), queue.Queue()

    class Fixture(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            if self.path != route:
                return self.send_error(404)
            self.send_response(200)
            self.send_header('Content-Type', 'text/html')
            self.end_headers()
            self.wfile.write(PAGE)
            loaded.set()

        def do_POST(self):
            if self.path != '/receipt':
                return self.send_error(404)
            length = int(self.headers.get('Content-Length', '0'))
            if not 0 < length < 200:
                return self.send_error(400)
            receipts.put(self.rfile.read(length).decode())
            self.send_response(204)
            self.end_headers()

    with tempfile.TemporaryDirectory(prefix='clinqy-web-') as profile, \
            http.server.ThreadingHTTPServer(('127.0.0.1', 0), Fixture) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        child = subprocess.Popen([BRAVE, '--user-data-dir=' + profile, '--no-first-run',
                                  '--no-default-browser-check', '--disable-background-networking',
                                  '--load-extension=' + str(extension), f'http://127.0.0.1:{server.server_port}{route}'],
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            require(loaded.wait(20), 'Local fixture did not load')
            time.sleep(3)  # Allow the extension worker to register with the running app.
            exercise(exe, route, receipts)
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=15)
            server.shutdown()


if __name__ == '__main__':
    main()
