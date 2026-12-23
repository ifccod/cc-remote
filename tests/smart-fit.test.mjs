import assert from 'node:assert/strict';
import test from 'node:test';
import { canSmartFit, createSmartFit } from '../web/display-mode.js';

const flush = () => new Promise((resolve) => setImmediate(resolve));
const virtual = ({ width, height, hiDPI }) => ({
  id: 'virtual', isVirtual: true, width, height,
  pixelWidth: width * (hiDPI ? 2 : 1), pixelHeight: height * (hiDPI ? 2 : 1),
});

function setup(t) {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const rect = { width: 2000, height: 1014 };
  const physical = { id: 'desk', width: 1800, height: 1169, pixelWidth: 3600, pixelHeight: 2338 };
  const state = {
    host: { platform: 'macos', displays: [physical] }, display: physical,
    session: { pc: { connectionState: 'connected' } }, rect, requests: [], errors: [],
    respond: (target) => virtual(target),
  };
  const globals = {
    window: Object.assign(new EventTarget(), { innerWidth: 1600, innerHeight: 900, devicePixelRatio: 1 }),
    document: new EventTarget(),
    ResizeObserver: class {
      constructor(callback) { state.resize = callback; }
      observe() {}
      disconnect() { state.resize = null; }
    },
    async fetch(path, { method, body, signal }) {
      const target = JSON.parse(body);
      state.requests.push({ path, method, target, signal });
      const result = await state.respond(target);
      return { ok: true, text: async () => JSON.stringify(result) };
    },
  };
  for (const [key, value] of Object.entries(globals)) {
    const previous = Object.getOwnPropertyDescriptor(globalThis, key);
    globalThis[key] = value;
    t.after(() => previous ? Object.defineProperty(globalThis, key, previous) : delete globalThis[key]);
  }
  state.fit = createSmartFit({
    stage: { getBoundingClientRect: () => rect }, getHost: () => state.host,
    getDisplay: () => state.display, getCurrent: () => state.session,
    onDisplay: (d) => { state.display = d; }, onError: (error) => state.errors.push(error),
  });
  t.after(() => state.fit.stop());
  return state;
}

test('智能适配只在主动选择后创建 Mac 虚拟屏，合并窗口和全屏事件，保持 Retina', async (t) => {
  const s = setup(t);
  assert.equal(canSmartFit({ platform: 'windows' }), false);
  assert.equal(canSmartFit({ platform: 'linux' }), false);
  assert.equal(canSmartFit({ ...s.host, virtualDisplays: false }), false);
  assert.equal(canSmartFit({ ...s.host, displayModes: false }), false);
  window.dispatchEvent(new Event('resize'));
  t.mock.timers.tick(1000);
  assert.equal(s.requests.length, 0);
  await s.fit.start();
  assert.equal(s.requests[0].path, '/api/displays');
  assert.deepEqual(s.requests[0].target, { width: 2000, height: 1014, hiDPI: true });
  s.resize();
  t.mock.timers.tick(400);
  assert.equal(s.requests.length, 1);
  s.rect.width = 2100;
  window.dispatchEvent(new Event('resize'));
  t.mock.timers.tick(300);
  Object.assign(s.rect, { width: 5120, height: 2880 });
  document.dispatchEvent(new Event('fullscreenchange'));
  t.mock.timers.tick(300);
  assert.equal(s.requests.length, 1);
  t.mock.timers.tick(100);
  await flush();
  assert.deepEqual(s.requests[1].target, { width: 4096, height: 2304, hiDPI: true });
  Object.assign(s.rect, { width: 800, height: 400 });
  document.dispatchEvent(new Event('fullscreenchange'));
  t.mock.timers.tick(400);
  await flush();
  assert.deepEqual(s.requests[2].target, { width: 1600, height: 800, hiDPI: true });
  assert.ok(s.requests.slice(1).every((r) => r.path === '/api/displays/virtual/mode' && r.method === 'POST'));
  assert.deepEqual(s.errors, []);
});

test('复用已匹配的 1× 虚拟屏，慢请求不并发，停止后丢弃旧响应', async (t) => {
  const s = setup(t);
  const existing = virtual({ ...s.rect, hiDPI: false });
  s.host.displays.push(existing);
  await s.fit.start();
  assert.equal(s.display, existing);
  assert.equal(s.requests.length, 0);
  let finish;
  s.respond = (target) => new Promise((resolve) => { finish = () => resolve(virtual(target)); });
  for (const width of [1900, 1800, 1700]) {
    s.rect.width = width;
    s.resize();
    t.mock.timers.tick(400);
  }
  assert.equal(s.requests.length, 1);
  finish();
  await flush();
  t.mock.timers.tick(400);
  assert.equal(s.requests.length, 2);
  assert.deepEqual(s.requests[1].target, { ...s.rect, hiDPI: false });
  s.resize();
  s.fit.stop();
  assert.equal(s.requests[1].signal.aborted, true);
  assert.equal(s.resize, null);
  finish();
  await flush();
  window.dispatchEvent(new Event('resize'));
  t.mock.timers.tick(1000);
  assert.equal(s.requests.length, 2);
  assert.equal(s.display.width, 1900);
  assert.deepEqual(s.errors, []);
});

test('失败后停止并可重试，不接受物理屏响应，后台和断线时不写入', async (t) => {
  const s = setup(t);
  s.respond = () => { throw new Error('offline'); };
  await s.fit.start();
  assert.equal(s.fit.active, false);
  assert.equal(s.errors[0].message, 'offline');
  s.respond = () => s.display;
  await s.fit.start();
  assert.equal(s.fit.active, false);
  assert.equal(s.errors.length, 2);
  s.respond = virtual;
  s.rect.width = 0;
  await s.fit.start();
  assert.deepEqual(s.requests[2].target, { width: 1600, height: 900, hiDPI: true });
  document.hidden = true;
  s.rect.width = 1900;
  s.resize();
  t.mock.timers.tick(400);
  document.hidden = false;
  s.session = null;
  document.dispatchEvent(new Event('visibilitychange'));
  t.mock.timers.tick(400);
  assert.equal(s.requests.length, 3);
});
