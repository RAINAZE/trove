'use strict';

// Storage and retry state live in one worker instance. Network calls run outside the write queue.
function createOfflineQueue({ activeLibraryId, checkConnection, sendCapture, normalizeTagsList, bgT }) {
  const QUEUE_STORAGE_KEY = 'offlineQueue';
  const QUEUE_FAILED_STORAGE_KEY = 'offlineQueueFailed';
  const QUEUE_WARNING_STORAGE_KEY = 'offlineQueueWarning';
  const QUEUE_ALARM_NAME = 'trove-queue-retry';
  const MAX_QUEUE_ITEMS = 50;
  const MAX_QUEUE_STORAGE_BYTES = 4 * 1024 * 1024;
  const MAX_FAILED_QUEUE_ITEMS = 20;
  const MAX_FAILED_QUEUE_BYTES = 1536 * 1024;
  const utf8 = new TextEncoder();

  let flushingQueue = false;

  class BoundedStorageQueue {
    constructor(opts) {
      this.key = opts.key;
      this.maxItems = opts.maxItems;
      this.maxBytes = opts.maxBytes;
    }

    async load() {
      const st = await chrome.storage.local.get({ [this.key]: [] });
      return Array.isArray(st[this.key]) ? st[this.key] : [];
    }

    fits(list) {
      if (list.length > this.maxItems) return false;
      const json = JSON.stringify(list);
      // Each UTF-16 code unit needs one to three bytes. Only encode near the limit.
      if (json.length > this.maxBytes) return false;
      return json.length * 3 <= this.maxBytes || utf8.encode(json).byteLength <= this.maxBytes;
    }

    async save(list) {
      await saveChanges({ [this.key]: list, [QUEUE_WARNING_STORAGE_KEY]: '' });
    }
  }

  async function syncQueueAlarm(pending) {
    try {
      if (!chrome.alarms) return;
      if (pending.some(function (item) { return !item.manual; })) {
        const existing = await chrome.alarms.get(QUEUE_ALARM_NAME);
        if (!existing) await chrome.alarms.create(QUEUE_ALARM_NAME, { periodInMinutes: 1 });
      } else {
        await chrome.alarms.clear(QUEUE_ALARM_NAME);
      }
    } catch (e) {}
  }

  const pendingQueue = new BoundedStorageQueue({
    key: QUEUE_STORAGE_KEY,
    maxItems: MAX_QUEUE_ITEMS,
    maxBytes: MAX_QUEUE_STORAGE_BYTES
  });

  const failedQueue = new BoundedStorageQueue({
    key: QUEUE_FAILED_STORAGE_KEY,
    maxItems: MAX_FAILED_QUEUE_ITEMS,
    maxBytes: MAX_FAILED_QUEUE_BYTES
  });

  // Read both queues in the same storage snapshot when an attempt can move between them.
  async function loadState() {
    const stored = await chrome.storage.local.get({
      [QUEUE_STORAGE_KEY]: [], [QUEUE_FAILED_STORAGE_KEY]: [], [QUEUE_WARNING_STORAGE_KEY]: '', enabled: true
    });
    return {
      pending: Array.isArray(stored[QUEUE_STORAGE_KEY]) ? stored[QUEUE_STORAGE_KEY] : [],
      failed: Array.isArray(stored[QUEUE_FAILED_STORAGE_KEY]) ? stored[QUEUE_FAILED_STORAGE_KEY] : [],
      warning: String(stored[QUEUE_WARNING_STORAGE_KEY] || ''),
      enabled: stored.enabled !== false
    };
  }

  async function saveChanges(changes) {
    await chrome.storage.local.set(changes);
    if (changes[QUEUE_STORAGE_KEY]) await syncQueueAlarm(changes[QUEUE_STORAGE_KEY]);
  }

  // Serialize storage edits, but keep incoming captures responsive while the network is slow.
  let queueWrite = Promise.resolve();
  function editQueue(fn) {
    const next = queueWrite.then(fn);
    queueWrite = next.catch(function () {});
    return next;
  }

  function queueFullMessage() {
    return bgT('queueNoSpace', 'Queue full. No captures were removed. Retry or remove an item to make space.');
  }

  function newQueueEntry(kind, payload, title, libraryId) {
    const fallback = kind === 'upload' ? bgT('queueDefaultUploadTitle', 'Local image/archive')
      : (kind === 'asset' ? bgT('queueDefaultAssetTitle', 'Web asset') : bgT('queueDefaultWebTitle', 'Web capture'));
    return {
      id: Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10),
      libraryId: libraryId, kind: kind, payload: payload, title: String(title || fallback).slice(0, 80),
      createdAt: Date.now(), attempts: 0, lastError: ''
    };
  }

  async function enqueue(kind, payload, title) {
    const libraryId = activeLibraryId() || (await chrome.storage.local.get({ lastCollectLibraryId: '' })).lastCollectLibraryId;
    const items = kind === 'collect' && Array.isArray(payload.items) && payload.items.length > 1
      ? payload.items.map(function (it) {
        return newQueueEntry(kind, Object.assign({}, payload, { items: [it] }), it.title || it.url || title, libraryId);
      }) : [newQueueEntry(kind, payload, title, libraryId)];
    return editQueue(async function () {
      const q = await pendingQueue.load();
      const merged = q.concat(items);
      if (!pendingQueue.fits(merged)) {
        const reason = pendingQueue.fits(items) ? queueFullMessage()
          : bgT('queueTooLarge', 'File is too large for the offline queue (launch Trove and try again)');
        await saveChanges({ [QUEUE_WARNING_STORAGE_KEY]: reason });
        return { queued: false, reason: reason, length: q.length };
      }
      await pendingQueue.save(merged);
      return { queued: true, length: merged.length, id: items[0].id, ids: items.map(function (x) { return x.id; }) };
    });
  }

  async function changeQueueItem(msg) {
    return editQueue(async function () {
      if (flushingQueue) return { ok: false, busy: true, error: bgT('queueBusy', 'Sync in progress') };
      for (const queue of [pendingQueue, failedQueue]) {
        const list = await queue.load();
        const index = list.findIndex(function (item) { return item.id === msg.id; });
        if (index < 0) continue;
        const entry = list[index];
        if (msg.action === 'remove') {
          list.splice(index, 1);
        } else if (msg.action === 'edit' && entry.payload) {
          const payload = Object.assign({}, entry.payload);
          if (typeof msg.folderId === 'string') {
            payload.folderId = msg.folderId || null;
            entry.libraryId = activeLibraryId() || entry.libraryId;
          }
          if (Array.isArray(msg.tags)) payload.tags = normalizeTagsList(msg.tags).map(function (t) { return t.name; });
          const title = String(msg.title || '').trim().slice(0, 80);
          if (title) {
            entry.title = title;
            if (entry.kind === 'collect' && payload.items.length === 1) {
              payload.items = [Object.assign({}, payload.items[0], { title: title })];
            } else if (entry.kind !== 'collect') payload.title = title;
          }
          entry.payload = payload;
        } else {
          return { ok: false, error: bgT('queueUnavailable', 'Capture unavailable. Capture it again.') };
        }
        if (!queue.fits(list) && msg.action !== 'remove') return { ok: false, error: queueFullMessage() };
        await queue.save(list);
        return { ok: true };
      }
      return { ok: false, error: bgT('queueUnavailable', 'Capture unavailable. Capture it again.') };
    });
  }

  async function persistAttempt(item, result) {
    return editQueue(async function () {
      const { pending, failed } = await loadState();
      const list = pending.some(function (x) { return x.id === item.id; }) ? pending : failed;
      const index = list.findIndex(function (x) { return x.id === item.id; });
      if (index < 0) return;
      const changes = { [QUEUE_STORAGE_KEY]: pending, [QUEUE_FAILED_STORAGE_KEY]: failed };
      // A committed capture must leave both retry paths even if refreshing the library failed.
      if (result.ok || result.committed) {
        list.splice(index, 1);
        if (result.committed) changes[QUEUE_WARNING_STORAGE_KEY] = result.error.slice(0, 280);
      } else {
        const transient = result.status === 0 || result.status === 401 || result.status === 429 || result.status >= 500;
        const error = String(result.error || (result.data && result.data.message) || ('HTTP ' + result.status)).slice(0, 280);
        const update = Object.assign({}, item, {
          attempts: (item.attempts || 0) + 1, status: result.status || 0,
          lastError: error, error: error, failedAt: Date.now(), manual: !transient
        });
        if (list === pending && !transient && failedQueue.fits(failed.concat(update))) {
          list.splice(index, 1);
          failed.push(update);
        } else if ((list === pending ? pendingQueue : failedQueue).fits(list.map(function (v, i) { return i === index ? update : v; }))) {
          list[index] = update;
        } else {
          // Retain the original payload even if the extra diagnostic would exceed the budget.
          if (list === pending) list[index].manual = true;
          changes[QUEUE_WARNING_STORAGE_KEY] = queueFullMessage();
        }
      }
      await saveChanges(changes);
    });
  }

  async function flush(opts = {}) {
    if (flushingQueue) return { ok: true, busy: true };
    flushingQueue = true;
    try {
      await queueWrite;
      const { pending, failed } = await loadState();
      const jobs = opts.id ? pending.concat(failed).filter(function (it) { return it.id === opts.id && it.payload; })
        : (opts.retryFailed ? failed.filter(function (it) { return it.payload; })
          : pending.filter(function (it) { return !it.manual; }));
      if (opts.id && !jobs.length) return { ok: false, error: bgT('queueUnavailable', 'Capture unavailable. Capture it again.') };
      if (jobs.length && !opts.alreadyProbed) {
        const p = await checkConnection();
        if (!p || !p.alive) return { ok: false, sent: 0, remaining: pending.length, totalFailed: failed.length,
          error: (p && p.error) || bgT('errTroveNotRunning', 'Trove is not running') };
      }
      let sent = 0;
      const errors = [];
      for (const item of jobs) {
        let r;
        if (item.libraryId && item.libraryId !== activeLibraryId()) {
          r = { ok: false, status: 409, error: bgT('queueOtherLibrary', 'Library changed. Choose a new destination or reopen the original library.') };
        } else {
          r = await sendCapture(item.kind, item.payload);
        }
        await persistAttempt(item, r);
        if (r.ok) sent++;
        else {
          errors.push({ id: item.id, title: item.title, status: r.status, error: r.error, committed: !!r.committed });
          if (r.status === 0 || r.status === 401) break;
        }
      }
      const state = await loadState();
      return { ok: !opts.id || sent === 1, sent: sent, remaining: state.pending.length, totalFailed: state.failed.length,
        committed: !!(opts.id && errors[0] && errors[0].committed),
        failed: errors.length, failedItems: errors, error: errors.length ? errors[0].error : undefined };
    } finally {
      flushingQueue = false;
    }
  }

  function publicItem(item) {
    return {
      id: item.id, kind: item.kind, title: item.title,
      folderId: item.payload && item.payload.folderId || '',
      tags: item.payload && item.payload.tags || [],
      manual: !!item.manual, canRetry: !!item.payload
    };
  }

  async function snapshot() {
    const { pending, failed, warning } = await loadState();
    return {
      ok: true, warning, count: pending.length, failedCount: failed.length,
      items: pending.map(item => ({
        ...publicItem(item), createdAt: item.createdAt, attempts: item.attempts || 0, lastError: item.lastError || ''
      })),
      failedItems: failed.map(item => ({
        ...publicItem(item), status: item.status || 0, error: item.error || '',
        failedAt: item.failedAt || 0, retryable: !!item.payload
      }))
    };
  }

  function clear() {
    return editQueue(async function () {
      if (flushingQueue) return { ok: false, busy: true };
      await saveChanges({ [QUEUE_STORAGE_KEY]: [], [QUEUE_FAILED_STORAGE_KEY]: [], [QUEUE_WARNING_STORAGE_KEY]: '' });
      return { ok: true, count: 0, failedCount: 0 };
    });
  }

  async function badgeState() {
    const { enabled, pending, failed } = await loadState();
    return { enabled, count: pending.length, failedCount: failed.length };
  }

  function affectsBadge(changes) {
    return changes[QUEUE_STORAGE_KEY] || changes[QUEUE_FAILED_STORAGE_KEY];
  }

  async function rememberLibrary(libraryId) {
    if (libraryId) await chrome.storage.local.set({ lastCollectLibraryId: libraryId });
  }

  function start() {
    if (chrome.alarms && chrome.alarms.onAlarm) {
      chrome.alarms.onAlarm.addListener(function (alarm) {
        if (alarm && alarm.name === QUEUE_ALARM_NAME) flush().catch(function () {});
      });
    }
    editQueue(() => pendingQueue.load().then(syncQueueAlarm));
  }

  return { start, rememberLibrary, enqueue, changeQueueItem, flush, snapshot, clear, badgeState, affectsBadge };
}
