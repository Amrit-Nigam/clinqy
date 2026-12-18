import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';
import vm from 'node:vm';

const source = name => fs.readFileSync(new URL(`../extension/${name}.js`, import.meta.url), 'utf8');
const event = { addListener() {} };
const calls = [];
let tabIsActive = true;
const worker = vm.createContext({
  chrome: {
    runtime: { onStartup: event, onInstalled: event }, alarms: { create() {}, onAlarm: event },
    tabs: { onRemoved: event, get: async () => ({ id: 4, windowId: 2, active: tabIsActive, url: 'https://fixture.test' }) },
    windows: { get: async () => ({ focused: true }) },
    debugger: { onDetach: event, onEvent: event },
    storage: { session: { get: async () => ({}) } },
    scripting: { executeScript: async ({ target, args }) => { calls.push([target.frameIds[0], args[0]]); } },
  },
  calls, crypto: { randomUUID: () => 'batch' }, navigator: {}, WebSocket: class {}, URL, console, setTimeout, clearTimeout, setInterval() {},
});
vm.runInContext(source('bridge'), worker);
vm.runInContext(`
  maps.set(4, { items: { 3: [0, 1], 4: [7, 2], 9: [7, 8] }, documentID: 'top', snapshotID: 'observation',
    frameTokens: { 0: { documentID: 'top', snapshotID: 's1' }, 7: { documentID: 'frame', snapshotID: 's2' } } });
  frameChainStable = async () => true;
  call = async (_tab, frame, command, args) => {
    calls.push([frame, command, args?.[0]]);
    if (frame === 7 && command === 'drawAnnotations' && failChild) throw Error('frame navigated');
    return { shown: args?.[1]?.length || 0 };
  };
  var failChild = false;
`, worker);
const tab = { id: 4, windowId: 2, active: true };
const marks = [{ index: 3, shape: 'ring', label: 'Target' }, { index: 4, endIndex: 9, shape: 'arrow' }];
assert.equal((await worker.drawAnnotations(tab, marks)).shown, 2);
assert.deepEqual(calls.splice(0).map(([frame, command]) => [frame, command]), [[0, 'checkAnnotations'], [7, 'checkAnnotations'], [0, 'drawAnnotations'], [7, 'drawAnnotations']]);
await assert.rejects(worker.drawAnnotations(tab, [{ index: 3, endIndex: 4, shape: 'line' }]), /same browser frame/);
await assert.rejects(worker.drawAnnotations(tab, [{ index: 3, shape: 'square' }]), /invalid annotation/);
await assert.rejects(worker.drawAnnotations(tab, [{ index: 0, shape: 'ring' }]), /isn't on the page/);
await assert.rejects(worker.drawAnnotations({ ...tab, active: false }, marks), /into view/);
await assert.rejects(worker.handle({ cmd: 'annotate', tabId: 4, documentID: 'old', snapshotID: 'observation', marks }), /stale browser observation/);
await assert.rejects(worker.handle({ cmd: 'annotate', tabId: 4, workOnly: true, documentID: 'top', snapshotID: 'observation', marks }), /does not belong/);
assert.equal(calls.length, 0);
tabIsActive = false;
await assert.rejects(worker.drawAnnotations(tab, marks), /moved out of view/);
assert(calls.splice(0).every(([, command]) => command === 'checkAnnotations'));
tabIsActive = true;
worker.failChild = true;
await assert.rejects(worker.drawAnnotations(tab, marks), /frame navigated/);
assert.deepEqual(calls.splice(0).filter(entry => entry[1] === 'dropAnnotations'), [[0, 'dropAnnotations'], [7, 'dropAnnotations']]);
console.log('PASS annotation batches are scoped to observed targets, route into the right frames and roll back interrupted display');

if (process.argv.includes('--live')) {
  const chrome = process.env.CLINQY_TEST_CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
  const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'clinqy-annotation-fixture-'));
  try {
    const fixture = path.join(temporary, 'fixture.html');
    fs.writeFileSync(fixture, `<!doctype html><title>Clinqy annotation fixture</title>
      <style>body{height:1200px}.pane{overflow:auto;height:145px;width:310px;border:1px solid}button{width:100px;height:28px}</style>
      <dialog id="dialog"><div class="pane" id="outer"><div style="padding:15px 0 500px">
        <div class="pane" id="inner" style="height:105px;width:260px"><div style="padding:45px 10px 400px">
          <button id="first">Primary</button><button id="second">Secondary</button>
        </div></div></div></div></dialog><output id="result"></output>
      <script>
        const shadows = new WeakMap(), attach = Element.prototype.attachShadow;
        Element.prototype.attachShadow = function (init) { const root = attach.call(this, init); shadows.set(this, root); return root; };
      </script><script>${source('page')}</script><script>
        const pause = () => new Promise(resolve => setTimeout(resolve, 160));
        const check = (result, label) => { if (!result) throw Error(label); };
        (async () => {
          const input = document.createElement('input');
          document.body.append(input);
          input.value = 'A short note';
          input.focus();
          input.setSelectionRange(2, 7);
          check(window.__clinqy.selection() === 'short', 'only selected control text');
          input.autocomplete = 'one-time-code';
          check(window.__clinqy.selection() === '', 'ignore one-time codes');
          input.autocomplete = 'off';
          input.type = 'password';
          input.select();
          check(window.__clinqy.selection() === '', 'ignore passwords');
          input.remove();
          dialog.showModal(); first.focus();
          const page = window.__clinqy, observed = page.snapshot();
          const target = text => observed.elements.find(item => item.text === text).i;
          const marks = [{index: target('Primary'), shape: 'highlight', label: 'Start'},
            {index: target('Secondary'), shape: 'highlight', label: 'Then'},
            {index: target('Primary'), endIndex: target('Secondary'), shape: 'arrow'},
            {index: target('Secondary'), shape: 'line'}, {index: target('Primary'), shape: 'ring'}];
          check((await page.invoke('drawAnnotations', ['fixture', marks], observed)).shown === 5, 'five presented shapes');
          const host = document.querySelector('[data-clinqy-overlay]'), canvas = shadows.get(host).querySelector('canvas');
          const ctx = canvas.getContext('2d'), middle = button => {
            const rect = button.getBoundingClientRect(); return [rect.left + 14, rect.top + 12];
          };
          const alpha = (x, y) => ctx.getImageData(x, y, 1, 1).data[3];
          const initial = middle(first);
          check(document.activeElement === first && getComputedStyle(host).pointerEvents === 'none', 'focus and pointer transparency');
          check(host.getBoundingClientRect().width === innerWidth, 'overlay spans dialog viewport');
          check(alpha(...initial) > 0 && alpha(...middle(second)) > 0, 'both marks painted');
          page.setAnnotationCaptureHidden(true);
          check(getComputedStyle(host).visibility === 'hidden', 'hidden only for capture');
          page.setAnnotationCaptureHidden(false);
          inner.scrollTop = 36; outer.scrollTop = 7; await pause();
          const updated = middle(first);
          check(updated[1] <= initial[1] - 40 && alpha(...updated) > 0 && !alpha(...initial), 'both ancestor scroll offsets followed');
          inner.scrollTop = 200; await pause();
          check(!ctx.getImageData(0, 0, canvas.width, canvas.height).data.some((value, i) => i % 4 === 3 && value > 0), 'scrolled-out marks stop painting');
          inner.scrollTop = 0; outer.scrollTop = 0; await pause();
          check(alpha(...middle(first)) > 0, 'same connected target can return into view');
          first.textContent = 'Recycled'; await pause();
          check(!alpha(...middle(first)) && alpha(...middle(second)) > 0, 'repurposed node loses its own and connecting marks');
          location.hash = 'new-route'; await pause();
          check(!host.isConnected, 'navigation clears annotations');
          result.textContent = 'PASS live annotations';
        })().catch(error => { result.textContent = 'FAIL ' + error.stack; });
      </script>`);
    const launched = spawnSync(chrome, [
      '--headless', '--disable-background-networking', '--no-first-run', '--no-default-browser-check',
      `--user-data-dir=${path.join(temporary, 'profile')}`, '--force-device-scale-factor=1', '--window-size=850,620',
      '--virtual-time-budget=4000', '--dump-dom', pathToFileURL(fixture).href,
    ], { encoding: 'utf8', timeout: 25000 });
    assert.ifError(launched.error);
    assert.equal(launched.status, 0, launched.stderr || `isolated Chrome exited with ${launched.signal || launched.status}`);
    assert.match(launched.stdout.match(/<output id="result">[^<]*<\/output>/)?.[0] || launched.stdout, /<output id="result">PASS live annotations<\/output>/);
    console.log('PASS live headless Chrome: connected labeled shapes track nested dialog scrolling, clip offscreen, hide during capture and reject recycled nodes');
  } finally {
    fs.rmSync(temporary, { recursive: true, force: true });
  }
}
