import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { test } from 'node:test';
import vm from 'node:vm';

const read = path => readFileSync('extension/' + path, 'utf8');
const manifest = JSON.parse(read('manifest.json'));

test('extension scripts and localized UI resources', () => {
  for (const file of readdirSync('extension', { recursive: true })) {
    if (file.endsWith('.js')) new vm.Script(read(file), { filename: file });
  }
  const en = JSON.parse(read('_locales/en/messages.json'));
  const zh = JSON.parse(read('_locales/zh_CN/messages.json'));
  assert.deepEqual(Object.keys(zh).sort(), Object.keys(en).sort());
  const keys = [
    ...read('manifest.json').matchAll(/__MSG_(\w+?)__/g),
    ...read(manifest.action.default_popup).matchAll(/data-i18n(?:-\w+)?="(\w+)"/g),
  ];
  for (const [, key] of keys) {
    assert.ok(en[key]?.message && zh[key]?.message, key);
  }
});

function startWorker(fetch, storage = {}, alarms) {
  const noop = () => {};
  const event = { addListener: noop };
  let handle;
  const chrome = {
    runtime: { getManifest: () => manifest, onInstalled: event, onMessage: { addListener(fn) { handle = fn; } } },
    storage: { onChanged: event, local: {
      async get(defaults) { return structuredClone({ ...defaults, ...storage }); },
      async set(data) { Object.assign(storage, structuredClone(data)); },
    } },
    contextMenus: { onClicked: event },
    action: { setBadgeText: noop, setBadgeBackgroundColor: noop, setTitle: noop },
  };
  const scope = {
    chrome: { ...chrome, alarms }, fetch, AbortController, URL, TextEncoder, setTimeout, clearTimeout,
    importScripts(...files) {
      for (const file of files) vm.runInNewContext(read(file), scope, { filename: file });
    },
  };
  scope.importScripts(manifest.background.service_worker);
  return msg => new Promise(resolve => assert.equal(handle(msg, {}, resolve), true));
}

test('collector builds canonical asset links shared with Raycast and the native app', async () => {
  const samples = JSON.parse(readFileSync(new URL('./fixtures/canonical-uri.json', import.meta.url), 'utf8'));
  let sample;
  const send = startWorker(async () => Response.json({ status: 'success', data: sample }));
  for (sample of samples) {
    const result = await send({ type: 'collect', items: [{ url: 'https://example.invalid/image.png' }] });
    assert.equal(result.ok, true);
    assert.equal(result.canonicalUri ?? '', sample.uri, sample.id);
  }
});

test('extension pairs with a simulated collector and submits a tagged item', async () => {
  const requests = new Map();
  const responses = {
    '/api/health': { engine: 'trove-native', version: manifest.version },
    '/api/pair/request': { requested: true },
    '/api/pair/exchange': { token: 'simulated-pairing' },
    '/api/collect': { count: 1 },
  };
  async function fetch(url, init) {
    const path = new URL(url).pathname;
    requests.set(path, init);
    return Response.json({ status: 'success', data: responses[path] });
  }
  const send = startWorker(fetch);
  assert.equal((await send({ type: 'pairRequest' })).requested, true);
  assert.equal((await send({ type: 'pairExchange', pin: '123456' })).paired, true);
  assert.deepEqual(JSON.parse(requests.get('/api/pair/exchange').body), { pin: '123456' });
  const payload = { items: [{ url: 'https://example.invalid/image.png' }], folderId: 'inbox', tags: ['test'] };
  assert.equal((await send({ type: 'collect', ...payload })).ok, true);
  const collect = requests.get('/api/collect');
  assert.equal(collect.method, 'POST');
  assert.equal(collect.headers['X-Trove-Token'], 'simulated-pairing');
  assert.deepEqual(JSON.parse(collect.body), payload);
});

test('queue keeps every older capture, separates offline batches and retries one edited item', async () => {
  const storage = {};
  let mode = 'offline';
  const submitted = [];
  async function fetch(url, init) {
    if (mode === 'offline') throw new Error('offline');
    if (new URL(url).pathname === '/api/health') {
      return Response.json({ status: 'success', data: { engine: 'trove-native', version: manifest.version } });
    }
    submitted.push(JSON.parse(init.body));
    if (mode === 'reject') return Response.json({ message: 'folder missing' }, { status: 400 });
    return Response.json({ status: 'success', data: { id: 'mock-1' } });
  }
  const send = startWorker(fetch, storage);
  const item = i => ({ url: 'https://example.invalid/' + i + '.png', title: 'photo-' + i });
  const batch = await send({ type: 'collect', items: [item(0), item(1)] });
  assert.equal(batch.queued, true);
  const [first, second] = batch.queueIds;
  assert.notEqual(first, second);
  await Promise.all([2, 3].map(i => send({ type: 'collect', items: [item(i)] })));
  assert.equal(storage.offlineQueue.length, 4);
  const over = await send({ type: 'collect', items: Array.from({ length: 47 }, (_, i) => item(i + 4)) });
  assert.equal(over.queued, false);
  assert.equal(storage.offlineQueue[0].id, first);
  assert.equal(storage.offlineQueue.length, 4);
  mode = 'reject';
  assert.equal((await send({ type: 'retryQueueItem', id: second })).ok, false);
  assert.equal(storage.offlineQueueFailed[0].id, second);
  assert.equal(storage.offlineQueue.length, 3);
  const edit = await send({ type: 'changeQueueItem', id: second, action: 'edit',
    title: 'Edited', tags: ['client', 'client'], folderId: 'other' });
  assert.equal(edit.ok, true);
  mode = 'ok';
  assert.equal((await send({ type: 'retryQueueItem', id: second })).ok, true);
  assert.equal(submitted.length, 2);
  assert.deepEqual(submitted[1], { items: [{ ...item(1), title: 'Edited' }], folderId: 'other', tags: ['client'] });
  assert.equal(storage.offlineQueueFailed.length, 0);
  assert.equal(storage.offlineQueue[0].id, first);
  storage.offlineQueueFailed = Array.from({ length: 20 }, (_, i) => ({ id: 'f' + i, payload: { title: 'keep me' } }));
  mode = 'reject';
  await send({ type: 'retryQueueItem', id: first });
  assert.equal(storage.offlineQueueFailed[0].id, 'f0');
  assert.equal(storage.offlineQueue[0].manual, true);
  assert.equal(storage.offlineQueue[0].payload.items[0].title, 'photo-0');
  assert.equal((await send({ type: 'changeQueueItem', id: first, action: 'remove' })).ok, true);
  assert.equal(storage.offlineQueue.length, 2);
});

function health(libraryId) {
  return Response.json({ status: 'success', data: {
    engine: 'trove-native', version: manifest.version, library: { libraryId },
  } });
}

const capture = { type: 'collect', items: [{ url: 'https://example.invalid/image.png' }] };

test('queued items stay with the original library until the destination is explicitly changed', async () => {
  const storage = { lastCollectLibraryId: 'A' };
  let online = false;
  const sent = [];
  const send = startWorker(async (url, init) => {
    if (!online) throw new Error('offline');
    if (new URL(url).pathname === '/api/health') return health('B');
    sent.push(JSON.parse(init.body));
    return Response.json({ status: 'success', data: { id: 'saved' } });
  }, storage);
  const [id] = (await send(capture)).queueIds;
  online = true;
  const attempt = await send({ type: 'retryQueueItem', id });
  assert.equal(attempt.failedItems[0].status, 409);
  assert.equal(sent.length, 0);
  await send({ type: 'changeQueueItem', id, action: 'edit', title: 'Keep in A' });
  assert.equal(storage.offlineQueueFailed[0].libraryId, 'A');
  await send({ type: 'changeQueueItem', id, action: 'edit', folderId: 'in-B' });
  assert.equal(storage.offlineQueueFailed[0].libraryId, 'B');
  assert.equal((await send({ type: 'retryQueueItem', id })).ok, true);
  assert.equal(sent[0].folderId, 'in-B');
});

test('a committed capture with a failed refresh is never queued, retried, or sent via fallback', async () => {
  const storage = {};
  let mode = 'committed';
  const received = [];
  const failure = {
    status: 'error', code: 'committed_refresh_failed', committed: true, refreshFailed: true,
    message: 'Saved. Refresh the library.',
  };
  async function fetch(url) {
    if (mode === 'offline') throw new Error('offline');
    const path = new URL(url).pathname;
    if (path === '/api/health') return health('A');
    received.push(path);
    if (mode === 'reject') return Response.json({ message: 'folder missing' }, { status: 400 });
    return Response.json(failure, { status: 500 });
  }
  const send = startWorker(fetch, storage);
  for (const message of [capture, { type: 'uploadVideoFrame', dataBase64: 'AA==', pageUrl: 'https://example.invalid/' },
    { type: 'collectAsset', kind: 'web_bookmark', title: 'Test' }]) {
    const response = await send(message);
    assert.equal(response.ok, false);
    assert.equal(response.committed, true);
    assert.equal(response.refreshFailed, true);
    assert.equal(response.error, failure.message);
  }
  assert.deepEqual(received, ['/api/collect', '/api/collect/upload', '/api/collect/asset']);
  assert.equal((await send({ type: 'getQueue' })).count, 0);
  mode = 'offline';
  const [pendingId, failedId] = (await send({ ...capture, items: [...capture.items, ...capture.items] })).queueIds;
  mode = 'reject';
  await send({ type: 'retryQueueItem', id: failedId });
  assert.equal(storage.offlineQueueFailed[0].id, failedId);
  mode = 'committed';
  assert.equal((await send({ type: 'retryQueueItem', id: pendingId })).committed, true);
  assert.equal((await send({ type: 'flushQueue', retryFailed: true })).failedItems[0].committed, true);
  assert.equal(received.length, 6);
  const restarted = startWorker(fetch, storage);
  const state = await restarted({ type: 'getQueue' });
  assert.equal(state.warning, failure.message);
  assert.equal(state.count + state.failedCount, 0);
  await restarted({ type: 'flushQueue' });
  await restarted({ type: 'flushQueue', retryFailed: true });
  await restarted({ type: 'retryQueueItem', id: failedId });
  assert.equal(received.length, 6);
});

test('queue limits count UTF-8 bytes and retain older captures', async () => {
  const storage = {};
  const send = startWorker(async () => { throw new Error('offline'); }, storage);
  const [id] = (await send(capture)).queueIds;
  const oversized = await send({ type: 'collect', items: [{ ...capture.items[0], title: '图'.repeat(1500000) }] });
  assert.equal(oversized.queued, false);
  assert.equal(oversized.status, 413);
  assert.deepEqual(storage.offlineQueue.map(item => item.id), [id]);
});

test('an in-flight resend allows new captures without losing them or overlapping another flush', async () => {
  const storage = {};
  let online = false;
  let finish;
  let signal;
  const sending = new Promise(resolve => { signal = resolve; });
  const response = new Promise(resolve => { finish = resolve; });
  let attempts = 0;
  const send = startWorker(async url => {
    if (!online) throw new Error('offline');
    if (new URL(url).pathname === '/api/health') return health('A');
    attempts++;
    signal();
    return response;
  }, storage);
  const [first] = (await send(capture)).queueIds;
  online = true;
  const flushing = send({ type: 'flushQueue' });
  await sending;
  assert.equal((await send({ type: 'flushQueue' })).busy, true);
  assert.equal((await send({ type: 'clearQueue' })).busy, true);
  assert.equal((await send({ type: 'changeQueueItem', action: 'remove', id: first })).busy, true);
  online = false;
  const [second] = (await send(capture)).queueIds;
  finish(Response.json({ status: 'success', data: { id: 'saved' } }));
  assert.equal((await flushing).sent, 1);
  assert.equal(attempts, 1);
  assert.deepEqual(storage.offlineQueue.map(item => item.id), [second]);
});

test('a queued resend cannot switch target ports after checking the original library', async () => {
  const storage = { lastCollectLibraryId: 'A' };
  let availablePort = '';
  const posted = [];
  const alarms = new Map();
  const send = startWorker(async url => {
    const { port, pathname } = new URL(url);
    if (port !== availablePort) throw new Error('offline');
    if (pathname === '/api/health') return health(port === '8770' ? 'A' : 'B');
    posted.push(port);
    if (port === '8770') {
      availablePort = '8771';
      throw new Error('disconnected');
    }
    return Response.json({ status: 'success', data: { id: 'wrong library' } });
  }, storage, {
    get: async key => alarms.get(key),
    create: (key, options) => alarms.set(key, options),
    clear: async key => alarms.delete(key),
  });
  const [id] = (await send(capture)).queueIds;
  assert.equal(alarms.size, 1);
  availablePort = '8770';
  await send({ type: 'flushQueue' });
  assert.deepEqual(posted, ['8770']);
  assert.equal(storage.offlineQueue[0].id, id);
  assert.equal(storage.offlineQueue[0].libraryId, 'A');
  const again = await send({ type: 'retryQueueItem', id });
  assert.equal(again.failedItems[0].status, 409);
  assert.equal(alarms.size, 0);
  assert.deepEqual(posted, ['8770']);
});
