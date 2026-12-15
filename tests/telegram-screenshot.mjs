// Run the production extension worker with a mocked browser API; never attach to a real browser.
import vm from 'node:vm';
import fs from 'node:fs';
import assert from 'node:assert/strict';
const calls = [];
const event = { addListener() {} };
const storage = { async get() { return { opened: [10], map10: {frameTokens: {0:{}, 7:{}}} }; }, async set() {}, async remove() {} };
const chrome = {
  scripting: {async executeScript(request) {
    if (request.func.name === 'visibility') {
      const {tabId,frameIds} = request.target;
      const frame = frameIds[0];
      context.window = {
        __clinqyActivity: {setCaptureHidden: hidden => calls.push(['activity',tabId,frame,hidden])},
        __clinqy: {setAnnotationCaptureHidden: hidden => calls.push(['annotation',tabId,frame,hidden])}
      };
      request.func(...request.args);
    }
    return [];
  }},
  storage: { session: storage, local: storage },
  runtime: { onStartup: event, onInstalled: event },
  alarms: { create() {}, onAlarm: event },
  tabs: { async get(id) { return { id, windowId: 5, url: 'http://localhost/demo' }; },
          async query() { return [{ id: 99, windowId: 5 }]; }, onRemoved: event },
  windows: { async get() { return { focused: false }; } },
  debugger: { onDetach: event, onEvent: event, async attach(target) { calls.push(['attach', target]); },
              async sendCommand(target, method, params) { calls.push([method, target, params]); if (method === 'Page.getLayoutMetrics') return {cssVisualViewport:{pageX:0,pageY:0,clientWidth:1437,clientHeight:817,scale:1}}; return { data: 'PNG-DATA' }; } }
};
class WebSocket { constructor() { this.readyState = 0; } }
const context = vm.createContext({ chrome, WebSocket, navigator: {}, setTimeout, clearTimeout, setInterval() {}, console });
vm.runInContext(fs.readFileSync(new URL('../extension/bridge.js', import.meta.url), 'utf8'), context);
const result = await context.handle({ cmd: 'captureTask', tabId: 10 });
assert.equal(result.image, 'PNG-DATA');
assert.equal(result.tabId, 10);
assert.equal(result.viewport.w,1437);
assert.equal(result.viewport.h,817);
assert(!calls.some(c=>c[0]==='Emulation.setDeviceMetricsOverride'));
assert.equal(calls.find(c=>c[0]==='Page.captureScreenshot')[2].clip,undefined,'capture uses the natural viewport without a synthetic clip');
assert.equal(calls.find(c => c[0] === 'Page.captureScreenshot')[2].captureBeyondViewport, false);
await assert.rejects(context.handle({ cmd: 'captureTask', tabId: 99 }), /wasn't opened by Clinqy/);
await assert.rejects(context.handle({ cmd: 'captureTask' }), /explicit tab/);
assert.equal(calls.filter(c => c[0] === 'attach').length, 1);
assert.equal(calls.filter(c => c[0] === 'Page.captureScreenshot').length, 1);
console.log('PASS background screenshot targets the task tab without activating a window');
console.log('PASS unrelated tabs and implicit foreground captures are rejected');

const overlays = hidden => [['activity',10,0,hidden],['annotation',10,0,hidden],['annotation',10,7,hidden]];
function checkCapture() {
  assert.deepEqual(calls.filter(c=>['activity','annotation','Page.captureScreenshot'].includes(c[0]))
    .map(c=>c[0]==='Page.captureScreenshot' ? ['shot'] : c), [...overlays(true), ['shot'], ...overlays(false)]);
}
checkCapture();
calls.length = 0;
chrome.debugger.sendCommand = async (target, method) => { if (method === 'Page.captureScreenshot') { calls.push([method]); throw Error('capture failed'); } return {}; };
await assert.rejects(context.handle({cmd:'captureTask',tabId:10}), /capture failed/);
checkCapture();
console.log('PASS task feedback is hidden during screenshot and restored after capture failure');
