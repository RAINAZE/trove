/* Trove 采集 v5 —— background service worker（MV3）
 * 职责：
 *   1) 自动发现本机 Trove（端口 8770..=8779 全范围探测，与 trove-ingest 完全对齐；
 *      优先 Trove Native，兼容 Legacy Python / trove-server，并输出服务端版本兼容提示）。
 *   2) 6 位一次性 PIN 码一键配对（/api/pair/request & /api/pair/exchange）与旧手工 X-Trove-Token 兼容，严守 127.0.0.1 零 CORS。
 *   3) 代理全套采集接口：/api/folders、/api/tags、/api/collect、/api/collect/check、/api/collect/upload、/api/collect/asset、/api/v1/similar。
 *   4) 区域截图、可见区域截图、滚屏全页长截图、视频截帧、Reader Markdown、W3C Web Annotation 摘录、离线归档、色板与 Canonical URI 拷贝。
 *   5) 通过 offline-queue.js 管理离线重试与失败记录。
 *   6) 键盘快捷键（commands，保留 4 快捷键上限）、右键菜单与工具条徽标。
 */
'use strict';

importScripts('offline-queue.js');

const DEFAULT_CFG = { host: '127.0.0.1', port: 8770, token: '' };
const PORT_MIN = 8770;
const PORT_MAX = 8779;
const MAX_UPLOAD_BYTES = 16 * 1024 * 1024;
const MAX_FETCH_IMAGE_BYTES = 15 * 1024 * 1024;
const MAX_FETCH_FONT_BYTES = 350 * 1024;
const MAX_PREVIEW_BYTES = 4 * 1024 * 1024;
const RETINA_PNG_FALLBACK_B64_CHARS = Math.floor(2.4 * 1024 * 1024);
const LAST_CANONICAL_STORAGE_KEY = 'troveLastCanonicalUri';
const TAG_CACHE_TTL_MS = 30000;
const INTERNAL_PAGE_RE = /^(chrome|edge|arc|about|chrome-extension):/i;
const HEX_SHA_RE = /^[0-9a-f]{8,64}$/i;

let activePort = null;
let lastProbeInfo = null;
let tagsCache = { key: '', ts: 0, tags: [] };
let lastCaptureTabTs = 0;

function activeLibraryId() {
  const lib = lastProbeInfo && lastProbeInfo.library;
  if (!lib || typeof lib !== 'object') return '';
  return String(lib.libraryId || lib.library_id || lib.id || '').trim();
}

function buildCanonicalUri(libraryId, assetId, sha256) {
  const id = String(assetId || '').trim();
  if (!id) return '';
  const lib = String(libraryId || activeLibraryId() || '').trim();
  const rawSha = String(sha256 || '').trim().toLowerCase();
  const hex16 = HEX_SHA_RE.test(rawSha) ? rawSha.slice(0, 16) : '';
  if (lib) {
    const base = 'trove://a/' + encodeURIComponent(lib) + '/' + encodeURIComponent(id);
    return hex16 ? (base + '?sha256=' + hex16) : base;
  }
  const fb = 'trove://item/' + encodeURIComponent(id);
  return hex16 ? (fb + '?sha256=' + hex16) : fb;
}

function extractCanonicalInfoFromResponse(resp, fallbackTitle) {
  const root = (resp && resp.data && resp.data.data) || (resp && resp.data) || {};
  let uri = String(root.canonicalUri || root.canonical_uri || '').trim();
  let assetId = String(root.id || root.itemId || root.assetId || '').trim();
  if (!assetId && Array.isArray(root.ids) && root.ids.length > 0) {
    assetId = String(root.ids[0] || '').trim();
  }
  if (!assetId && Array.isArray(root.items) && root.items[0] && root.items[0].id) {
    assetId = String(root.items[0].id || '').trim();
  }
  const libId = String(root.libraryId || root.library_id || activeLibraryId() || '').trim();
  const sha = String(root.sha256 || root.contentSha256 || root.content_sha256 || '').trim();
  if (!uri && assetId) {
    uri = buildCanonicalUri(libId, assetId, sha);
  }
  if (!uri) return null;
  return {
    canonicalUri: uri,
    assetId: assetId,
    libraryId: libId,
    title: String(root.name || root.title || fallbackTitle || assetId).slice(0, 80),
    savedAt: Date.now()
  };
}

async function persistLastCanonicalUri(info) {
  if (!info || !info.canonicalUri) return;
  try {
    await chrome.storage.local.set({ [LAST_CANONICAL_STORAGE_KEY]: info });
  } catch (e) {}
}

function bgT(key, fallback, subs) {
  try {
    if (typeof chrome !== 'undefined' && chrome.i18n && typeof chrome.i18n.getMessage === 'function') {
      const arg = (subs !== undefined && subs !== null)
        ? (Array.isArray(subs) ? subs.map(String) : [String(subs)])
        : undefined;
      const m = arg !== undefined ? chrome.i18n.getMessage(key, arg) : chrome.i18n.getMessage(key);
      if (m) return m;
    }
  } catch (e) {}
  let out = fallback !== undefined ? String(fallback) : String(key || '');
  if (subs !== undefined && subs !== null) {
    const arr = Array.isArray(subs) ? subs : [subs];
    for (let i = 0; i < arr.length; i++) {
      out = out.replace('$' + (i + 1), String(arr[i]));
    }
  }
  return out;
}

function extVersion() {
  try {
    return (chrome.runtime.getManifest && chrome.runtime.getManifest().version) || '0.9.5';
  } catch (e) {
    return '0.9.5';
  }
}

function parseSemver(v) {
  const m = /(\d+)\.(\d+)(?:\.(\d+))?/.exec(String(v || ''));
  if (!m) return null;
  return [parseInt(m[1], 10) || 0, parseInt(m[2], 10) || 0, parseInt(m[3], 10) || 0];
}

function compareSemver(a, b) {
  const pa = parseSemver(a);
  const pb = parseSemver(b);
  if (!pa || !pb) return 0;
  for (let i = 0; i < 3; i++) {
    if (pa[i] !== pb[i]) return pa[i] > pb[i] ? 1 : -1;
  }
  return 0;
}

function hasCap(caps, names) {
  if (!caps) return null;
  if (Array.isArray(caps)) {
    for (let i = 0; i < names.length; i++) {
      if (caps.indexOf(names[i]) >= 0) return true;
    }
    return false;
  }
  if (typeof caps === 'object') {
    for (let i = 0; i < names.length; i++) {
      if (typeof caps[names[i]] === 'boolean') return caps[names[i]];
    }
  }
  return null;
}

function evaluateCompat(engine, serverVer, caps) {
  const ev = extVersion();
  const sv = String(serverVer || '').trim();
  const capUpload = hasCap(caps, ['collect_upload', 'upload', 'collectUpload']);
  const capCheck = hasCap(caps, ['collect_check', 'check', 'collectCheck']);
  const capTags = hasCap(caps, ['tags']);
  const capAsset = hasCap(caps, ['collect_asset', 'collectAsset', 'virtual_asset']);
  const hasV08 = engine === 'trove-native' && (
    capUpload === true || capCheck === true || (sv && compareSemver(sv, '0.8.0') >= 0)
  );
  const supportsUpload = capUpload !== null ? capUpload : hasV08;
  const supportsCheck = capCheck !== null ? capCheck : hasV08;
  const supportsTags = capTags !== null ? capTags : (hasV08 || engine === 'legacy');
  const supportsAsset = capAsset !== null ? capAsset : (engine === 'trove-native' && sv && compareSemver(sv, '0.8.5') >= 0);

  const base = {
    level: 'ok',
    extVersion: ev,
    serverVersion: sv,
    supportsUpload: supportsUpload,
    supportsCheck: supportsCheck,
    supportsTags: supportsTags,
    supportsAsset: !!supportsAsset,
    message: ''
  };
  if (engine === 'legacy') {
    return Object.assign(base, {
      level: 'info',
      serverVersion: sv || 'legacy',
      supportsUpload: false,
      supportsCheck: false,
      supportsTags: true,
      supportsAsset: false,
      message: bgT('compatLegacy', 'Legacy server: standard URL capture & tag autocomplete work; direct upload & duplicate check require Trove Native v0.8.0+')
    });
  }
  if (!sv) return base;
  if (compareSemver(sv, '0.8.0') < 0 && !supportsUpload) {
    return Object.assign(base, {
      level: 'info',
      supportsUpload: false,
      supportsCheck: false,
      supportsTags: false,
      supportsAsset: false,
      message: bgT('compatOldServer', 'Server v$1: standard URL capture works; upgrade to Trove v0.8.0+ for direct upload, duplicate check, and tag autocomplete', [sv])
    });
  }
  if (compareSemver(sv, ev) > 0 && parseSemver(sv)[0] > parseSemver(ev)[0]) {
    return Object.assign(base, {
      level: 'warn',
      message: bgT('compatNewerServer', 'Server (v$1) is newer than extension (v$2); update the extension for all features', [sv, ev])
    });
  }
  return base;
}

function cfg() {
  return chrome.storage.local.get(DEFAULT_CFG).then(function (c) {
    const host = String((c && c.host) || '127.0.0.1').trim() || '127.0.0.1';
    const p = parseInt(c && c.port, 10);
    const port = (p >= 1 && p <= 65535) ? p : PORT_MIN;
    const token = String((c && c.token) || '').trim();
    return { host: host, port: port, token: token };
  });
}

function candidatePorts(primaryPort) {
  const out = [];
  function push(p) {
    p = parseInt(p, 10);
    if (p >= 1 && p <= 65535 && out.indexOf(p) === -1) out.push(p);
  }
  push(primaryPort);
  for (let p = PORT_MIN; p <= PORT_MAX; p++) push(p);
  return out;
}

async function fetchJson(host, port, path, opts, token) {
  opts = opts || {};
  const ac = new AbortController();
  const timer = setTimeout(function () { ac.abort(); }, opts.timeout || 120000);
  try {
    const headers = {};
    let body;
    if (opts.rawBody != null) {
      if (opts.contentType) headers['Content-Type'] = opts.contentType;
      body = opts.rawBody;
    } else if (opts.body !== undefined) {
      headers['Content-Type'] = 'application/json; charset=utf-8';
      body = JSON.stringify(opts.body);
    }
    if (opts.extraHeaders) Object.assign(headers, opts.extraHeaders);
    if (token) headers['X-Trove-Token'] = token;
    const res = await fetch('http://' + host + ':' + port + path, {
      method: opts.method || 'GET',
      headers: Object.keys(headers).length ? headers : undefined,
      body: body,
      signal: ac.signal,
      cache: 'no-store'
    });
    const text = await res.text();
    let data = null;
    try { data = JSON.parse(text); } catch (e) { data = { raw: text }; }
    return { ok: res.ok, status: res.status, data: data };
  } catch (e) {
    return { ok: false, status: 0, error: String((e && e.message) || e) };
  } finally {
    clearTimeout(timer);
  }
}

function makeAuthProbeResult(host, port, version, compat) {
  const res = {
    alive: false,
    authRequired: true,
    reason: 'auth_required',
    engine: 'trove-native',
    host: host,
    port: port,
    compat: compat || evaluateCompat('trove-native', version || '', null),
    error: bgT('connAuthRequired', 'Pairing Token Required (X-Trove-Token)')
  };
  if (version !== undefined) res.version = version;
  return res;
}

function makeOfflineProbeResult(host, port, error) {
  return {
    alive: false,
    authRequired: false,
    reason: 'not_running',
    engine: null,
    host: host,
    port: port,
    error: error || bgT('errTroveNotRunning', 'Trove is not running')
  };
}

async function probeSinglePort(host, port, token) {
  // 1) Prefer Trove Native lightweight /api/health endpoint
  const h = await fetchJson(host, port, '/api/health', { timeout: 1800 }, token);
  if (h.ok && h.data && h.data.status === 'success' && h.data.data && h.data.data.engine === 'trove-native') {
    const d = h.data.data;
    const compat = evaluateCompat('trove-native', d.version || '', d.capabilities);
    if (d.tokenRequired && !d.authenticated) {
      return makeAuthProbeResult(host, port, d.version || '', compat);
    }
    return {
      alive: true,
      authRequired: false,
      reason: 'ok',
      engine: 'trove-native',
      host: host,
      port: port,
      version: d.version || '',
      compat: compat,
      library: d.library || { name: d.libraryName || '' }
    };
  }
  if (h.status === 401) return makeAuthProbeResult(host, port);
  if (h.status === 0) return makeOfflineProbeResult(host, port, h.error);

  // 2) Fallback: Legacy Python server.py / trove-server via /api/library
  const r = await fetchJson(host, port, '/api/library', { timeout: 2500 }, token);
  if (r.status === 401) return makeAuthProbeResult(host, port);
  if (r.ok && r.data && r.data.status === 'success') {
    const lib = r.data.data || {};
    const eng = lib.engine === 'trove-native' ? 'trove-native' : 'legacy';
    const ver = lib.version || '';
    return {
      alive: true,
      authRequired: false,
      reason: 'ok',
      engine: eng,
      host: host,
      port: port,
      version: ver,
      compat: evaluateCompat(eng, ver, lib.capabilities),
      library: lib
    };
  }
  return makeOfflineProbeResult(host, port, r.error || ('HTTP ' + r.status));
}

async function probe(opts) {
  opts = opts || {};
  const c = await cfg();
  const ports = candidatePorts(c.port);
  const results = await Promise.all(ports.map(function (p) {
    return probeSinglePort(c.host, p, c.token);
  }));

  const picked =
    results.find(function (x) { return x.alive && x.engine === 'trove-native'; }) ||
    results.find(function (x) { return x.authRequired; }) ||
    results.find(function (x) { return x.alive; }) ||
    null;

  if (picked) {
    activePort = picked.port;
    lastProbeInfo = picked;
    await offlineQueue.rememberLibrary(activeLibraryId());
    if (picked.alive && !opts.skipQueueFlush) {
      offlineQueue.flush({ alreadyProbed: true }).catch(function () {});
    }
    return picked;
  }

  activePort = null;
  lastProbeInfo = null;
  return Object.assign(
    makeOfflineProbeResult(c.host, c.port, (results[0] && results[0].error) || bgT('errTroveNotRunningScanned', 'Trove is not running (scanned 8770–8779)')),
    { scannedPorts: ports, compat: evaluateCompat(null, '', null) }
  );
}

async function api(path, opts, fixedPort) {
  const c = await cfg();
  let port = fixedPort || activePort || c.port;
  let r = await fetchJson(c.host, port, path, opts, c.token);
  if (!fixedPort && !r.ok && r.status === 0) {
    const p = await probe({ skipQueueFlush: true });
    if (p && p.alive && p.port && p.port !== port) {
      port = p.port;
      r = await fetchJson(c.host, port, path, opts, c.token);
    } else if (p && p.authRequired) {
      return {
        ok: false,
        status: 401,
        authRequired: true,
        error: bgT('errTokenNeedValid', 'A valid X-Trove-Token is required (configure it in the extension popup)')
      };
    }
  }
  if (r.status === 401) {
    r.authRequired = true;
    r.error = bgT('errTokenInvalid', 'Invalid or missing pairing token (enter X-Trove-Token in the extension popup)');
  }
  return r;
}

const offlineQueue = createOfflineQueue({
  activeLibraryId, normalizeTagsList, bgT,
  checkConnection: () => probe({ skipQueueFlush: true }),
  sendCapture(kind, payload) {
    const send = kind === 'upload' ? performUpload : kind === 'asset' ? performCollectAsset : performCollect;
    return send(payload, { skipQueue: true });
  }
});

function formatQueuedNotice(enq) {
  return bgT('queueAddedNotice', 'Local Trove is not running — queued offline ($1 pending)', [enq.length]);
}

// ---------------- 核心采集与上传实现 ----------------
function normalizeTagsList(raw) {
  let arr = [];
  if (Array.isArray(raw)) arr = raw;
  else if (raw && Array.isArray(raw.tags)) arr = raw.tags;
  else if (raw && raw.data && Array.isArray(raw.data.tags)) arr = raw.data.tags;
  else if (raw && Array.isArray(raw.data)) arr = raw.data;

  const out = [];
  const seen = Object.create(null);
  for (let i = 0; i < arr.length; i++) {
    const it = arr[i];
    let name = '';
    let count = 0;
    if (typeof it === 'string') {
      name = it.trim();
    } else if (it && typeof it === 'object') {
      name = String(it.name || it.tag || '').trim();
      count = parseInt(it.count || it.itemCount || 0, 10) || 0;
    }
    if (!name || seen[name]) continue;
    seen[name] = 1;
    out.push({ name: name, count: count });
  }
  out.sort(function (a, b) {
    if (b.count !== a.count) return b.count - a.count;
    return a.name.localeCompare(b.name);
  });
  return out;
}

function normalizeCheckResult(data) {
  const map = Object.create(null);
  const d = (data && data.data) || data || {};
  if (Array.isArray(d.existingUrls)) {
    for (let i = 0; i < d.existingUrls.length; i++) {
      const u = d.existingUrls[i];
      if (typeof u === 'string' && u) map[u] = { exists: true };
    }
  }
  if (Array.isArray(d.matches)) {
    for (let i = 0; i < d.matches.length; i++) {
      const m = d.matches[i];
      if (m && m.url && m.exists !== false) {
        map[m.url] = { exists: true, id: m.itemId || m.id || '', name: m.name || '' };
      }
    }
  }
  if (Array.isArray(d.existing)) {
    for (let i = 0; i < d.existing.length; i++) {
      const e = d.existing[i];
      if (typeof e === 'string') map[e] = { exists: true };
      else if (e && e.url) map[e.url] = { exists: true, id: e.id || e.itemId || '' };
    }
  } else if (d.existing && typeof d.existing === 'object') {
    const ks = Object.keys(d.existing);
    for (let i = 0; i < ks.length; i++) {
      const v = d.existing[ks[i]];
      if (v) map[ks[i]] = typeof v === 'object' ? { exists: true, id: v.id || v.itemId || '' } : { exists: true, id: typeof v === 'string' ? v : '' };
    }
  }
  if (Array.isArray(d.results)) {
    for (let i = 0; i < d.results.length; i++) {
      const r = d.results[i];
      if (r && r.url && (r.exists || r.duplicate || r.id)) {
        map[r.url] = { exists: true, id: r.id || r.itemId || '' };
      }
    }
  }
  if (d.urls && typeof d.urls === 'object' && !Array.isArray(d.urls)) {
    const ks = Object.keys(d.urls);
    for (let i = 0; i < ks.length; i++) {
      const v = d.urls[ks[i]];
      if (v) map[ks[i]] = typeof v === 'object' ? { exists: true, id: v.id || '' } : { exists: true };
    }
  }
  return map;
}

function stripDataUrlPrefix(b64) {
  return String(b64 || '').replace(/^data:[^,]+,/, '').trim();
}

function approxBase64Bytes(b64) {
  if (!b64) return 0;
  return Math.floor(stripDataUrlPrefix(b64).length * 0.75);
}

function bytesToBase64(bytes) {
  let bin = '';
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    bin += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
  }
  return btoa(bin);
}

function utf8ToBase64Bg(str) {
  return bytesToBase64(new TextEncoder().encode(String(str || '')));
}

function mergeTags(baseTags, extraTags) {
  const seen = Object.create(null);
  const out = [];
  const all = (baseTags || []).concat(extraTags || []);
  for (let i = 0; i < all.length; i++) {
    const t = String(all[i] || '').trim();
    if (t && !seen[t]) { seen[t] = 1; out.push(t); }
  }
  return out;
}

function parseTagString(str) {
  return String(str || '').split(/[,，]/).map(function (s) { return s.trim(); }).filter(Boolean);
}

function attachOptionalPreview(body, payload) {
  if (!payload || !payload.previewDataBase64) return;
  const cleanPrev = stripDataUrlPrefix(payload.previewDataBase64);
  if (cleanPrev && approxBase64Bytes(cleanPrev) <= MAX_PREVIEW_BYTES) {
    body.previewDataBase64 = cleanPrev;
  }
}

async function dispatchWithOfflineFallback(spec) {
  // A queue retry has already checked the destination. Re-probe only on the next attempt.
  const retryPort = spec.skipQueue ? activePort : null;
  const r = await api(spec.endpoint, {
    method: 'POST',
    body: spec.body,
    timeout: spec.timeout
  }, retryPort);
  if (r.data && r.data.code === 'committed_refresh_failed') {
    tagsCache.ts = 0;
    const error = r.data.message || bgT('captureRefreshFailed', 'Saved. Refresh Trove to see the capture. Do not submit it again.');
    return { ok: false, committed: true, refreshFailed: true, code: r.data.code, status: r.status, error };
  }
  if (spec.unsupportedError && (r.status === 404 || r.status === 405)) {
    return {
      ok: false,
      status: r.status,
      unsupported: true,
      error: spec.unsupportedError
    };
  }
  if (!r.ok && r.status === 0 && !r.authRequired && !spec.skipQueue) {
    const enq = await offlineQueue.enqueue(spec.kind, spec.body, spec.title);
    if (enq.queued) {
      return {
        ok: false,
        status: 0,
        queued: true,
        queueLength: enq.length,
        queueIds: enq.ids,
        error: formatQueuedNotice(enq)
      };
    }
    if (enq.reason) {
      return { ok: false, status: 413, queued: false, error: enq.reason };
    }
  }
  if (r.ok) {
    tagsCache.ts = 0; // Invalidate tag cache after import
    const canonicalInfo = extractCanonicalInfoFromResponse(r, spec.title);
    if (canonicalInfo) {
      r.canonicalUri = canonicalInfo.canonicalUri;
      r.assetId = canonicalInfo.assetId;
      persistLastCanonicalUri(canonicalInfo).catch(function () {});
    }
  }
  return r;
}

async function performCollect(payload, opts) {
  opts = opts || {};
  const body = {
    items: payload.items || [],
    folderId: payload.folderId || null,
    tags: payload.tags || []
  };
  const firstTitle = (body.items[0] && body.items[0].title) || bgT('collectImagesTitle', '$1 image(s)', [body.items.length]);
  return dispatchWithOfflineFallback({
    endpoint: '/api/collect',
    body: body,
    timeout: 600000,
    kind: 'collect',
    title: firstTitle,
    skipQueue: !!opts.skipQueue
  });
}

async function performUpload(payload, opts) {
  opts = opts || {};
  const cleanB64 = stripDataUrlPrefix(payload.dataBase64 || payload.data || '');
  if (!cleanB64) return { ok: false, status: 400, error: bgT('errUploadEmpty', 'Upload payload is empty') };
  if (approxBase64Bytes(cleanB64) > MAX_UPLOAD_BYTES) {
    return { ok: false, status: 413, error: bgT('errUploadTooLarge', 'Image exceeds the 16 MiB direct upload limit') };
  }
  const body = {
    dataBase64: cleanB64,
    filename: payload.filename || 'capture.png',
    mimeType: payload.mimeType || 'image/png',
    title: payload.title || 'capture',
    pageUrl: payload.pageUrl || '',
    sourceUrl: payload.sourceUrl || payload.url || '',
    folderId: payload.folderId || null,
    tags: payload.tags || [],
    annotation: payload.annotation || '',
    kind: payload.kind || 'upload'
  };
  attachOptionalPreview(body, payload);
  return dispatchWithOfflineFallback({
    endpoint: '/api/collect/upload',
    body: body,
    timeout: 120000,
    kind: 'upload',
    title: body.title || body.filename,
    unsupportedError: bgT('errUploadUnsupported', 'Local Trove does not support direct Blob/screenshot uploads (upgrade to Trove v0.8.0+)'),
    skipQueue: !!opts.skipQueue
  });
}

async function performCollectAsset(payload, opts) {
  opts = opts || {};
  const kind = String(payload.kind || payload.payloadKind || payload.payload_kind || 'web_bookmark').trim();
  const title = String(payload.title || payload.name || bgT('assetDefaultTitle', 'Web Asset')).trim().slice(0, 140);
  const bodyText = String(payload.bodyText !== undefined ? payload.bodyText : (payload.body_text || ''));
  const bodyJson = payload.bodyJson !== undefined ? payload.bodyJson : (payload.body_json || null);
  const previewText = String(payload.previewText !== undefined ? payload.previewText : (payload.preview_text || payload.annotation || '')).slice(0, 320);

  const body = {
    kind: kind,
    payload_kind: kind,
    name: title,
    title: title,
    domain: payload.domain || '',
    pageUrl: payload.pageUrl || payload.url || '',
    url: payload.url || payload.pageUrl || '',
    bodyText: bodyText,
    body_text: bodyText,
    bodyJson: bodyJson,
    body_json: bodyJson,
    previewText: previewText,
    preview_text: previewText,
    annotation: payload.annotation || '',
    codeLang: payload.codeLang || '',
    folderId: payload.folderId || null,
    tags: Array.isArray(payload.tags) ? payload.tags : []
  };
  attachOptionalPreview(body, payload);
  return dispatchWithOfflineFallback({
    endpoint: '/api/collect/asset',
    body: body,
    timeout: 60000,
    kind: 'asset',
    title: title,
    unsupportedError: bgT('errAssetUnsupported', 'Local Trove does not support /api/collect/asset yet'),
    skipQueue: !!opts.skipQueue
  });
}

function sanitizeFilename(title, ext) {
  const s = String(title || 'capture')
    .replace(/[\\/:*?"<>|\x00-\x1f]/g, '_')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 80);
  return (s || 'capture') + (ext || '.png');
}

function sendTabMessage(tabId, msg) {
  return new Promise(function (resolve, reject) {
    chrome.tabs.sendMessage(tabId, msg, function (resp) {
      const err = chrome.runtime.lastError;
      if (err) reject(new Error(err.message));
      else resolve(resp);
    });
  });
}

function toastInTab(tabId, text) {
  if (tabId == null) return;
  chrome.tabs.sendMessage(tabId, { type: 'trove:toast', text: text }, function () {
    void chrome.runtime.lastError;
  });
}

async function getActiveTab() {
  const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
  return (tabs && tabs[0]) || null;
}

function dataUrlImageFormat(dataUrl) {
  if (/^data:image\/jpe?g;/i.test(String(dataUrl || ''))) {
    return { mimeType: 'image/jpeg', ext: '.jpg' };
  }
  return { mimeType: 'image/png', ext: '.png' };
}

function captureVisibleTabWithFormat(windowId, opts) {
  return new Promise(function (resolve, reject) {
    chrome.tabs.captureVisibleTab(windowId == null ? null : windowId, opts, function (dataUrl) {
      const err = chrome.runtime.lastError;
      if (err) reject(new Error(err.message));
      else if (!dataUrl) reject(new Error(bgT('errCapturePageFailed', 'Unable to capture the current page')));
      else resolve(dataUrl);
    });
  });
}

function sleepBg(ms) {
  return new Promise(function (resolve) { setTimeout(resolve, ms); });
}

async function captureVisibleTabThrottled(windowId, opts) {
  const maxPerSec = (chrome.tabs && typeof chrome.tabs.MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND === 'number' &&
    chrome.tabs.MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND > 0)
    ? chrome.tabs.MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND
    : 2;
  const minIntervalMs = Math.ceil(1000 / maxPerSec) + 45;
  for (let attempt = 0; attempt < 3; attempt++) {
    const elapsed = Date.now() - lastCaptureTabTs;
    if (elapsed < minIntervalMs) {
      await sleepBg(minIntervalMs - elapsed);
    }
    try {
      const url = await captureVisibleTabWithFormat(windowId, opts);
      lastCaptureTabTs = Date.now();
      return url;
    } catch (e) {
      const msg = String((e && e.message) || e);
      if (attempt < 2 && /MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND|quota/i.test(msg)) {
        lastCaptureTabTs = Date.now();
        await sleepBg(minIntervalMs + 150 * (attempt + 1));
        continue;
      }
      throw e;
    }
  }
  throw new Error(bgT('errCapturePageFailed', 'Unable to capture the current page'));
}

async function reencodeDataUrlToJpeg(dataUrl, quality) {
  if (typeof OffscreenCanvas === 'undefined' || typeof createImageBitmap === 'undefined') {
    return '';
  }
  const resp = await fetch(dataUrl);
  const blob = await resp.blob();
  const bitmap = await createImageBitmap(blob);
  try {
    const cv = new OffscreenCanvas(bitmap.width, bitmap.height);
    const ctx = cv.getContext('2d');
    if (!ctx) return '';
    ctx.drawImage(bitmap, 0, 0);
    const outBlob = await cv.convertToBlob({ type: 'image/jpeg', quality: quality });
    const buf = await outBlob.arrayBuffer();
    return 'data:image/jpeg;base64,' + bytesToBase64(new Uint8Array(buf));
  } finally {
    if (typeof bitmap.close === 'function') bitmap.close();
  }
}

async function captureVisibleTabPng(windowId) {
  const pngUrl = await captureVisibleTabWithFormat(windowId, { format: 'png' });
  const pngB64Len = stripDataUrlPrefix(pngUrl).length;
  if (pngB64Len > RETINA_PNG_FALLBACK_B64_CHARS) {
    let jpgUrl = '';
    try { jpgUrl = await reencodeDataUrlToJpeg(pngUrl, 0.88); } catch (e) { jpgUrl = ''; }
    if (!jpgUrl) {
      try { jpgUrl = await captureVisibleTabWithFormat(windowId, { format: 'jpeg', quality: 88 }); } catch (e) { jpgUrl = ''; }
    }
    if (jpgUrl) {
      const jpgB64Len = stripDataUrlPrefix(jpgUrl).length;
      if (jpgB64Len > Math.floor(4.5 * 1024 * 1024)) {
        try {
          const smaller = await reencodeDataUrlToJpeg(pngUrl, 0.78);
          if (smaller && stripDataUrlPrefix(smaller).length < jpgB64Len) jpgUrl = smaller;
        } catch (e) {}
      }
      if (stripDataUrlPrefix(jpgUrl).length < pngB64Len) return jpgUrl;
    }
  }
  return pngUrl;
}

async function handleCaptureVisible(msg, explicitTab) {
  const st = await chrome.storage.local.get({ enabled: true, folderId: null, tags: '' });
  if (st.enabled === false) return { ok: false, error: bgT('errCollectorDisabled', 'Collector is turned off') };
  const tab = explicitTab || await getActiveTab();
  if (!tab || tab.id == null) return { ok: false, error: bgT('errNoActiveTab', 'Active tab not found') };
  if (INTERNAL_PAGE_RE.test(tab.url || '')) {
    return { ok: false, error: bgT('errInternalPageCapture', 'Screenshots are not supported on built-in browser pages') };
  }
  let dataUrl;
  try {
    dataUrl = await captureVisibleTabPng(tab.windowId);
  } catch (e) {
    return { ok: false, error: bgT('errCaptureFailed', 'Screenshot failed: $1', [String((e && e.message) || e)]) };
  }
  const title = (msg && msg.title) || (bgT('screenshotTitlePrefix', 'Screenshot_') + (tab.title || bgT('defaultPageName', 'Page')));
  const folderId = (msg && msg.folderId !== undefined) ? msg.folderId : (st.folderId || null);
  const tags = (msg && Array.isArray(msg.tags)) ? msg.tags : mergeTags(parseTagString(st.tags), [bgT('tagScreenshot', 'screenshot')]);
  const fmt = dataUrlImageFormat(dataUrl);
  const res = await performUpload({
    dataBase64: dataUrl,
    filename: sanitizeFilename(title, fmt.ext),
    mimeType: fmt.mimeType,
    title: title,
    pageUrl: tab.url || '',
    sourceUrl: tab.url || '',
    folderId: folderId,
    tags: tags,
    kind: 'screenshot'
  });
  if (res && res.ok) toastInTab(tab.id, bgT('toastVisibleCaptured', 'Saved visible area screenshot to Trove'));
  else if (res && res.queued) toastInTab(tab.id, res.error);
  else if (res && res.error) toastInTab(tab.id, bgT('toastScreenshotSaveFailed', 'Failed to save screenshot: $1', [res.error]));
  return res;
}

async function handleCollectBookmark(msg, explicitTab) {
  const st = await chrome.storage.local.get({ enabled: true, folderId: null, tags: '' });
  if (st.enabled === false) return { ok: false, error: bgT('errCollectorDisabled', 'Collector is turned off') };
  const tab = explicitTab || await getActiveTab();
  if (!tab || tab.id == null) return { ok: false, error: bgT('errNoActiveTab', 'Active tab not found') };
  if (!/^https?:/i.test(tab.url || '')) {
    return { ok: false, error: bgT('errBookmarkHttpOnly', 'Only http/https pages can be bookmarked') };
  }

  let meta = { title: tab.title || tab.url, url: tab.url, description: '', ogImage: '' };
  try {
    const m = await sendTabMessage(tab.id, { type: 'trove:page-meta' });
    if (m && m.ok) {
      meta.title = m.title || meta.title;
      meta.url = m.url || meta.url;
      meta.description = m.description || '';
      meta.ogImage = m.ogImage || '';
    }
  } catch (e) {}

  const folderId = (msg && msg.folderId !== undefined) ? msg.folderId : (st.folderId || null);
  const baseTags = (msg && Array.isArray(msg.tags)) ? msg.tags : parseTagString(st.tags);
  const tags = mergeTags(baseTags, [bgT('tagBookmark', 'bookmark')]);

  let dataUrl = '';
  try { dataUrl = await captureVisibleTabPng(tab.windowId); } catch (e) { dataUrl = ''; }

  const assetRes = await performCollectAsset({
    kind: 'web_bookmark',
    domain: 'web_archive',
    name: meta.title,
    title: meta.title,
    url: meta.url,
    pageUrl: meta.url,
    bodyText: meta.url,
    bodyJson: {
      url: meta.url,
      title: meta.title,
      description: meta.description,
      ogImage: meta.ogImage
    },
    previewText: meta.description || meta.url,
    previewDataBase64: dataUrl,
    folderId: folderId,
    tags: tags
  });
  if (assetRes && (assetRes.ok || assetRes.queued)) {
    toastInTab(tab.id, assetRes.ok ? bgT('toastBookmarkSaved', 'Saved bookmark: $1', [meta.title.slice(0, 32)]) : assetRes.error);
    return assetRes;
  }

  // Automatic 404/405 fallback to legacy POST /api/collect/upload (and then og:image /api/collect)
  if (assetRes && assetRes.unsupported && dataUrl) {
    const bmFmt = dataUrlImageFormat(dataUrl);
    const up = await performUpload({
      dataBase64: dataUrl,
      filename: sanitizeFilename(meta.title, bmFmt.ext),
      mimeType: bmFmt.mimeType,
      title: meta.title,
      pageUrl: meta.url,
      sourceUrl: meta.url,
      folderId: folderId,
      tags: tags,
      annotation: meta.description,
      kind: 'bookmark'
    });
    if (up && (up.ok || up.queued)) {
      toastInTab(tab.id, up.ok ? bgT('toastBookmarkCompatSaved', 'Saved bookmark (compatibility mode): $1', [meta.title.slice(0, 32)]) : up.error);
      if (up.ok) up.downgraded = true;
      return up;
    }
    if (up && up.unsupported && meta.ogImage && /^https?:/i.test(meta.ogImage)) {
      const fb = await performCollect({
        items: [{ url: meta.ogImage, title: meta.title, pageUrl: meta.url, type: 'image' }],
        folderId: folderId,
        tags: tags
      });
      if (fb && fb.ok) {
        toastInTab(tab.id, bgT('toastBookmarkCoverSaved', 'Saved bookmark via cover image: $1', [meta.title.slice(0, 28)]));
        fb.downgraded = true;
      }
      return fb;
    }
    if (up && up.error) toastInTab(tab.id, bgT('toastBookmarkFailed', 'Failed to save bookmark: $1', [up.error]));
    return up;
  }

  if (assetRes && assetRes.unsupported && meta.ogImage && /^https?:/i.test(meta.ogImage)) {
    const r = await performCollect({
      items: [{ url: meta.ogImage, title: meta.title, pageUrl: meta.url, type: 'image' }],
      folderId: folderId,
      tags: tags
    });
    if (r && r.ok) toastInTab(tab.id, bgT('toastBookmarkSaved', 'Saved bookmark: $1', [meta.title.slice(0, 32)]));
    return r;
  }
  if (assetRes && assetRes.error) toastInTab(tab.id, bgT('toastBookmarkFailed', 'Failed to save bookmark: $1', [assetRes.error]));
  return assetRes || { ok: false, error: bgT('errBookmarkFailed', 'Failed to save bookmark') };
}

async function handleCollectSelection(info, tab, forcedKind) {
  const st = await chrome.storage.local.get({ enabled: true, folderId: null, tags: '' });
  if (st.enabled === false) return { ok: false, error: bgT('errCollectorDisabled', 'Collector is turned off') };
  const targetTab = tab || await getActiveTab();
  const fallbackText = String((info && info.selectionText) || '').trim();

  let selMeta = {
    ok: !!fallbackText,
    text: fallbackText,
    detectedKind: 'markdown_note',
    codeLang: '',
    title: fallbackText.split(/\r?\n/)[0].slice(0, 64) || ((targetTab && targetTab.title) || bgT('clipDefaultTitle', 'Text Clip')),
    pageTitle: (targetTab && targetTab.title) || '',
    pageUrl: (info && info.pageUrl) || (targetTab && targetTab.url) || ''
  };
  if (targetTab && targetTab.id != null) {
    try {
      const m = await sendTabMessage(targetTab.id, { type: 'trove:selection-meta', selectionText: fallbackText });
      if (m && m.ok && m.text) selMeta = m;
    } catch (e) {}
  }
  if (!selMeta.text) return { ok: false, error: bgT('errNoSelection', 'No text selected') };

  const kind = forcedKind || selMeta.detectedKind || 'markdown_note';
  const kindTag = kind === 'code_snippet' ? bgT('tagCode', 'code') : (kind === 'prompt_template' ? 'Prompt' : bgT('tagClip', 'clip'));
  const tags = mergeTags(parseTagString(st.tags), [kindTag]);
  const res = await performCollectAsset({
    kind: kind,
    domain: 'text_code',
    name: selMeta.title,
    title: selMeta.title,
    pageUrl: selMeta.pageUrl,
    url: selMeta.pageUrl,
    bodyText: selMeta.text,
    bodyJson: {
      sourceUrl: selMeta.pageUrl,
      pageTitle: selMeta.pageTitle,
      codeLang: selMeta.codeLang || '',
      clippedAt: new Date().toISOString()
    },
    previewText: selMeta.text.replace(/\s+/g, ' ').slice(0, 240),
    codeLang: selMeta.codeLang || '',
    folderId: st.folderId || null,
    tags: tags
  });

  if (res && (res.ok || res.queued)) {
    if (targetTab && targetTab.id != null) {
      toastInTab(targetTab.id, res.ok ? bgT('toastClipSaved', 'Clipped as $1: $2', [kindTag, selMeta.title.slice(0, 28)]) : res.error);
    }
    return res;
  }

  if (res && res.unsupported) {
    const ext = kind === 'code_snippet' ? '.txt' : '.md';
    const up = await performUpload({
      dataBase64: utf8ToBase64Bg(selMeta.text),
      filename: sanitizeFilename(selMeta.title, ext),
      mimeType: ext === '.md' ? 'text/markdown' : 'text/plain',
      title: selMeta.title,
      pageUrl: selMeta.pageUrl,
      sourceUrl: selMeta.pageUrl,
      folderId: st.folderId || null,
      tags: tags,
      annotation: selMeta.pageTitle,
      kind: kind
    });
    if (targetTab && targetTab.id != null) {
      if (up && up.ok) toastInTab(targetTab.id, bgT('toastClipCompatSaved', 'Saved text clip (compatibility mode): $1', [selMeta.title.slice(0, 28)]));
      else if (up && up.error) toastInTab(targetTab.id, bgT('toastClipFailed', 'Clip failed: $1', [up.error]));
    }
    return up;
  }

  if (targetTab && targetTab.id != null && res && res.error) {
    toastInTab(targetTab.id, bgT('toastClipFailed', 'Clip failed: $1', [res.error]));
  }
  return res;
}

async function dispatchActiveTab(opts) {
  const tab = await getActiveTab();
  if (!tab || tab.id == null) return { ok: false, error: bgT('errNoActiveTab', 'Active tab not found') };
  if (opts.requireHttp && !/^https?:/i.test(tab.url || '')) {
    return { ok: false, error: opts.urlError };
  }
  if (opts.rejectInternal && INTERNAL_PAGE_RE.test(tab.url || '')) {
    return { ok: false, error: opts.urlError };
  }
  try {
    const r = await sendTabMessage(tab.id, { type: opts.msgType });
    if (r && r.off) return { ok: false, error: bgT('errCollectorDisabled', 'Collector is turned off') };
    return opts.onResponse ? opts.onResponse(r) : { ok: true };
  } catch (e) {
    return { ok: false, error: opts.catchError };
  }
}

async function applyStoredDefaults(msg, overrides, extraTagsFn) {
  const st = await chrome.storage.local.get({ folderId: null, tags: '' });
  const payload = Object.assign({}, msg || {}, overrides || {});
  if (payload.folderId === undefined) payload.folderId = st.folderId || null;
  if (!Array.isArray(payload.tags)) {
    payload.tags = mergeTags(parseTagString(st.tags), extraTagsFn ? extraTagsFn(payload) : []);
  }
  return payload;
}

function sniffImageMime(bytes, contentType, url) {
  const ct = String(contentType || '').toLowerCase().split(';')[0].trim();
  if (ct && ct.indexOf('image/') === 0) return ct;
  if (bytes && bytes.length >= 12) {
    if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) return 'image/png';
    if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return 'image/jpeg';
    if (bytes[0] === 0x47 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x38) return 'image/gif';
    if (bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46 &&
        bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50) return 'image/webp';
    if (bytes[0] === 0x42 && bytes[1] === 0x4d) return 'image/bmp';
    if (bytes[4] === 0x66 && bytes[5] === 0x74 && bytes[6] === 0x79 && bytes[7] === 0x70) {
      const brand = String.fromCharCode(bytes[8], bytes[9], bytes[10], bytes[11]);
      if (brand === 'avif' || brand === 'avis') return 'image/avif';
      if (brand === 'heic' || brand === 'mif1' || brand === 'msf1') return 'image/heic';
    }
  }
  const u = String(url || '').toLowerCase();
  if (/\.jpe?g([?#].*)?$/.test(u)) return 'image/jpeg';
  if (/\.webp([?#].*)?$/.test(u)) return 'image/webp';
  if (/\.gif([?#].*)?$/.test(u)) return 'image/gif';
  if (/\.avif([?#].*)?$/.test(u)) return 'image/avif';
  if (/\.svg([?#].*)?$/.test(u)) return 'image/svg+xml';
  if (/\.bmp([?#].*)?$/.test(u)) return 'image/bmp';
  return 'image/png';
}

function defaultRefererForImageUrl(url, explicitReferer) {
  if (explicitReferer && /^https?:/i.test(explicitReferer)) return explicitReferer;
  try {
    const h = new URL(url).hostname.toLowerCase();
    if (/(^|\.)pximg\.net$/.test(h)) return 'https://www.pixiv.net/';
    if (/(^|\.)sinaimg\.cn$/.test(h)) return 'https://weibo.com/';
    if (/(^|\.)midjourney\.com$/.test(h)) return 'https://www.midjourney.com/';
    if (/(^|\.)cdninstagram\.com$/.test(h)) return 'https://www.instagram.com/';
    if (/(^|\.)zcool\.cn$|(^|\.)zcool\.com\.cn$/.test(h)) return 'https://www.zcool.com.cn/';
    if (/(^|\.)sketchfab\.com$/.test(h)) return 'https://sketchfab.com/';
    if (/(^|\.)polyhaven\.(com|org)$/.test(h)) return 'https://polyhaven.com/';
    if (/(^|\.)vimeocdn\.com$/.test(h)) return 'https://vimeo.com/';
    if (/(^|\.)cosmos\.so$/.test(h)) return 'https://www.cosmos.so/';
  } catch (e) {}
  return '';
}

function sniffSafeFontMagicBg(bytes) {
  if (!bytes || bytes.length < 4) return null;
  if (bytes[0] === 0x77 && bytes[1] === 0x4f && bytes[2] === 0x46 && bytes[3] === 0x32) {
    return { mime: 'font/woff2', format: 'woff2' };
  }
  if (bytes[0] === 0x77 && bytes[1] === 0x4f && bytes[2] === 0x46 && bytes[3] === 0x46) {
    return { mime: 'font/woff', format: 'woff' };
  }
  if (bytes[0] === 0x4f && bytes[1] === 0x54 && bytes[2] === 0x54 && bytes[3] === 0x4f) {
    return { mime: 'font/otf', format: 'opentype' };
  }
  if ((bytes[0] === 0x00 && bytes[1] === 0x01 && bytes[2] === 0x00 && bytes[3] === 0x00) ||
      (bytes[0] === 0x74 && bytes[1] === 0x72 && bytes[2] === 0x75 && bytes[3] === 0x65)) {
    return { mime: 'font/ttf', format: 'truetype' };
  }
  return null;
}

async function fetchFontDataInWorker(msg) {
  const rawUrl = String((msg && msg.url) || '').trim();
  if (!/^https?:\/\//i.test(rawUrl)) {
    return { ok: false, status: 400, error: 'Only http/https font URLs are supported' };
  }
  const maxBytes = (msg && typeof msg.maxBytes === 'number' && msg.maxBytes > 0)
    ? Math.min(msg.maxBytes, MAX_FETCH_FONT_BYTES)
    : MAX_FETCH_FONT_BYTES;
  const timeoutMs = (msg && typeof msg.timeout === 'number' && msg.timeout > 0)
    ? Math.min(msg.timeout, 15000)
    : 5000;
  const ac = new AbortController();
  const timer = setTimeout(function () { ac.abort(); }, timeoutMs);
  try {
    const res = await fetch(rawUrl, { method: 'GET', credentials: 'omit', cache: 'force-cache', signal: ac.signal });
    if (!res.ok) return { ok: false, status: res.status, error: 'HTTP ' + res.status };
    const cl = parseInt(res.headers.get('content-length') || '0', 10);
    if (cl > maxBytes) return { ok: false, status: 413, error: 'Font exceeds size cap' };
    const buf = await res.arrayBuffer();
    if (!buf || !buf.byteLength || buf.byteLength > maxBytes) {
      return { ok: false, status: 413, error: 'Font empty or exceeds size cap' };
    }
    const bytes = new Uint8Array(buf);
    const info = sniffSafeFontMagicBg(bytes);
    if (!info) return { ok: false, status: 415, error: 'Invalid font binary magic' };
    return {
      ok: true,
      dataUrl: 'data:' + info.mime + ';base64,' + bytesToBase64(bytes),
      mime: info.mime,
      format: info.format,
      size: bytes.byteLength
    };
  } catch (e) {
    return { ok: false, status: 0, error: String((e && e.message) || e) };
  } finally {
    clearTimeout(timer);
  }
}

async function fetchImageDataInWorker(msg) {
  const rawUrl = String((msg && msg.url) || '').trim();
  if (!/^https?:\/\//i.test(rawUrl)) {
    return { ok: false, status: 400, error: bgT('errFetchHttpOnly', 'Only http/https image URLs are supported') };
  }
  const timeoutMs = (msg && typeof msg.timeout === 'number' && msg.timeout > 0) ? Math.min(msg.timeout, 60000) : 25000;
  const referer = defaultRefererForImageUrl(rawUrl, msg && msg.referer);
  const baseHeaders = { Accept: 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8' };

  async function attemptFetch(credentials, useReferer) {
    const ac = new AbortController();
    const timer = setTimeout(function () { ac.abort(); }, timeoutMs);
    try {
      const opts = {
        method: 'GET',
        credentials: credentials,
        cache: 'no-store',
        headers: baseHeaders,
        signal: ac.signal
      };
      if (useReferer && referer) {
        opts.referrer = referer;
        opts.referrerPolicy = 'unsafe-url';
      }
      return await fetch(rawUrl, opts);
    } finally {
      clearTimeout(timer);
    }
  }

  let res = null;
  let lastErr = '';
  try {
    res = await attemptFetch('include', !!referer);
  } catch (e) {
    lastErr = String((e && e.message) || e);
    if (referer) {
      try { res = await attemptFetch('include', false); } catch (e2) { lastErr = String((e2 && e2.message) || e2); }
    }
  }
  if (res && (res.status === 401 || res.status === 403)) {
    try {
      const alt = await attemptFetch('omit', false);
      if (alt && alt.ok) res = alt;
    } catch (e) {}
  }
  if (!res) {
    return { ok: false, status: 0, error: lastErr || bgT('errFetchSwFailed', 'Service Worker image fetch failed') };
  }
  if (!res.ok) {
    return { ok: false, status: res.status, error: 'HTTP ' + res.status };
  }

  const contentLength = parseInt(res.headers.get('content-length') || '0', 10);
  if (contentLength > MAX_FETCH_IMAGE_BYTES) {
    return { ok: false, status: 413, error: bgT('errFetchTooLarge', 'Image exceeds the 15 MiB fetch limit') };
  }
  const rawCt = String(res.headers.get('content-type') || '').toLowerCase().split(';')[0].trim();
  if (rawCt && (rawCt.indexOf('text/html') === 0 || rawCt.indexOf('application/json') === 0 || rawCt.indexOf('text/plain') === 0)) {
    return { ok: false, status: 415, error: bgT('errFetchNotImage', 'Response is not an image ($1)', [rawCt]) };
  }

  let buf;
  try {
    buf = await res.arrayBuffer();
  } catch (e) {
    return { ok: false, status: 0, error: String((e && e.message) || e) };
  }
  if (!buf || !buf.byteLength) {
    return { ok: false, status: 422, error: bgT('errFetchEmpty', 'Image response is empty') };
  }
  if (buf.byteLength > MAX_FETCH_IMAGE_BYTES) {
    return { ok: false, status: 413, error: bgT('errFetchTooLarge', 'Image exceeds the 15 MiB fetch limit') };
  }
  const bytes = new Uint8Array(buf);
  const mime = sniffImageMime(bytes, rawCt, rawUrl);
  const dataUrl = 'data:' + mime + ';base64,' + bytesToBase64(bytes);
  return { ok: true, dataUrl: dataUrl, mime: mime, size: bytes.byteLength };
}

async function resolveLoopbackTargetPort() {
  const c = await cfg();
  if (activePort) return { host: c.host, port: activePort, token: c.token };
  const p = await probe({ skipQueueFlush: true });
  if (p && (p.alive || p.authRequired) && p.port) {
    return { host: p.host || c.host, port: p.port, token: c.token };
  }
  return { host: c.host, port: c.port, token: c.token };
}

function normalizeSimilarMatches(rawData) {
  const d = (rawData && rawData.data) || rawData || {};
  const list = Array.isArray(d.matches) ? d.matches : (Array.isArray(d.items) ? d.items : []);
  const out = [];
  for (let i = 0; i < list.length; i++) {
    const m = list[i];
    if (!m || !m.id) continue;
    const libId = String(m.libraryId || m.library_id || activeLibraryId() || '').trim();
    const sha = String(m.sha256 || m.contentSha256 || '').trim();
    const canonicalUri = String(m.canonicalUri || m.canonical_uri || '').trim() || buildCanonicalUri(libId, m.id, sha);
    out.push({
      id: String(m.id),
      name: String(m.name || m.id),
      ext: String(m.ext || '').toLowerCase(),
      score: typeof m.score === 'number' ? m.score : 0,
      matchKind: String(m.matchKind || m.match_kind || 'similar'),
      width: typeof m.width === 'number' ? m.width : 0,
      height: typeof m.height === 'number' ? m.height : 0,
      star: typeof m.star === 'number' ? m.star : 0,
      tags: Array.isArray(m.tags) ? m.tags.map(String) : [],
      url: typeof m.url === 'string' ? m.url : '',
      sha256: sha,
      libraryId: libId,
      canonicalUri: canonicalUri
    });
  }
  return {
    matches: out,
    hasExactMatch: Boolean(d.hasExactMatch || d.has_exact_match),
    modesUsed: Array.isArray(d.modesUsed) ? d.modesUsed : []
  };
}

const HANDLERS = {
  probe: function () { return probe(); },
  pairRequest: async function () {
    const target = await resolveLoopbackTargetPort();
    const r = await fetchJson(target.host, target.port, '/api/pair/request', {
      method: 'POST',
      body: { client: 'trove-chrome-extension-v5' },
      timeout: 5000
    }, '');
    if (r.status === 404 || r.status === 405) {
      return { ok: false, unsupported: true, error: bgT('errPairUnsupported', 'Local Trove does not support 6-digit PIN pairing yet (enter token manually)') };
    }
    if (!r.ok) {
      const msg = (r.data && (r.data.message || r.data.error)) || r.error || bgT('errPairRequestFailed', 'Unable to request pairing PIN from local Trove');
      return { ok: false, status: r.status, error: msg };
    }
    const d = (r.data && r.data.data) || r.data || {};
    return {
      ok: true,
      requested: d.requested !== false,
      expiresAtMs: d.expiresAtMs || 0,
      ttlSeconds: d.ttlSeconds || 120,
      port: target.port
    };
  },
  pairStatus: async function () {
    const target = await resolveLoopbackTargetPort();
    const r = await fetchJson(target.host, target.port, '/api/pair/status', { timeout: 3500 }, target.token);
    if (!r.ok) return { ok: false, status: r.status, error: r.error || '' };
    const d = (r.data && r.data.data) || r.data || {};
    return Object.assign({ ok: true, port: target.port }, d);
  },
  pairExchange: async function (msg) {
    const pin = String((msg && (msg.pin || msg.code)) || '').replace(/\D+/g, '').slice(0, 6);
    if (!/^\d{6}$/.test(pin)) {
      return { ok: false, status: 400, error: bgT('errPairInvalidPinFormat', 'Enter the 6-digit pairing PIN shown in Trove') };
    }
    const target = await resolveLoopbackTargetPort();
    const r = await fetchJson(target.host, target.port, '/api/pair/exchange', {
      method: 'POST',
      body: { pin: pin },
      timeout: 5000
    }, '');
    if (r.status === 429) {
      return { ok: false, status: 429, code: 'pin_locked', error: bgT('errPairLocked', 'Too many failed PIN attempts — request a new PIN in Trove') };
    }
    if (!r.ok) {
      const errCode = (r.data && (r.data.code || r.data.errorCode)) || '';
      const fallback = errCode === 'pin_expired_or_missing'
        ? bgT('errPairExpired', 'Pairing PIN expired — request a new 6-digit PIN')
        : bgT('errPairInvalidPin', 'Invalid or expired 6-digit PIN');
      return { ok: false, status: r.status, code: errCode, error: (r.data && r.data.message) || fallback };
    }
    const d = (r.data && r.data.data) || r.data || {};
    const token = String(d.token || '').trim();
    if (!token) {
      return { ok: false, status: 502, error: bgT('errPairMissingToken', 'Pairing succeeded but no token was returned') };
    }
    const pairedPort = (typeof d.port === 'number' && d.port >= 1 && d.port <= 65535) ? d.port : target.port;
    await chrome.storage.local.set({ host: target.host, port: pairedPort, token: token });
    activePort = pairedPort;
    tagsCache.ts = 0;
    const pr = await probe({ skipQueueFlush: false });
    return {
      ok: true,
      paired: true,
      port: pairedPort,
      libraryName: d.libraryName || (pr && pr.library && pr.library.name) || ''
    };
  },
  findSimilar: async function (msg) {
    const req = {};
    if (msg && typeof msg.url === 'string' && msg.url.trim()) req.url = msg.url.trim();
    if (msg && typeof msg.title === 'string' && msg.title.trim()) req.title = msg.title.trim().slice(0, 240);
    if (msg && typeof msg.query === 'string' && msg.query.trim()) req.query = msg.query.trim().slice(0, 240);
    if (msg && typeof msg.sha256 === 'string' && msg.sha256.trim()) req.sha256 = msg.sha256.trim();
    if (msg && typeof msg.imageBase64 === 'string' && msg.imageBase64.trim()) req.imageBase64 = msg.imageBase64.trim();
    if (msg && typeof msg.dataUrl === 'string' && msg.dataUrl.trim()) req.dataUrl = msg.dataUrl.trim();
    const topK = (msg && typeof msg.topK === 'number' && msg.topK > 0) ? Math.min(20, Math.floor(msg.topK)) : 5;
    req.topK = topK;
    req.limit = topK;
    if (!req.url && !req.title && !req.query && !req.sha256 && !req.imageBase64 && !req.dataUrl) {
      return { ok: false, matches: [], error: bgT('errSimilarNoInput', 'No image URL or text query available for similarity lookup') };
    }
    const r = await api('/api/v1/similar', { method: 'POST', body: req, timeout: 8000 });
    if (r.status === 404 || r.status === 405) {
      return { ok: false, unsupported: true, matches: [], error: bgT('errSimilarUnsupported', 'Reverse visual similarity requires Trove v1.0+') };
    }
    if (!r.ok) {
      return { ok: false, authRequired: !!r.authRequired, matches: [], error: r.error || bgT('errSimilarFailed', 'Similarity check failed') };
    }
    const norm = normalizeSimilarMatches(r.data);
    return {
      ok: true,
      matches: norm.matches,
      hasExactMatch: norm.hasExactMatch,
      modesUsed: norm.modesUsed
    };
  },
  getLastCanonicalUri: async function () {
    const st = await chrome.storage.local.get({ [LAST_CANONICAL_STORAGE_KEY]: null });
    return { ok: true, last: st[LAST_CANONICAL_STORAGE_KEY] || null };
  },
  collectWebAnnotation: async function (msg) {
    const payload = await applyStoredDefaults(msg, {
      kind: 'markdown_note',
      domain: 'text_code',
      codeLang: 'markdown'
    }, function () {
      return [bgT('tagWebAnnotation', 'web-annotation'), 'w3c-oa'];
    });
    return performCollectAsset(payload, { skipQueue: !!(msg && msg.skipQueue) });
  },
  startWebAnnotation: function () {
    return dispatchActiveTab({
      msgType: 'trove:web-annotation',
      requireHttp: true,
      urlError: bgT('errAnnotationHttpOnly', 'Web Annotation only supports http/https pages'),
      catchError: bgT('errAnnotationCannotRun', 'Unable to capture Web Annotation on this page (refresh and try again)'),
      onResponse: function (r) { return r || { ok: false, error: bgT('errAnnotationNoResponse', 'No response from Web Annotation') }; }
    });
  },
  startFindSimilar: function () {
    return dispatchActiveTab({
      msgType: 'trove:find-similar',
      requireHttp: true,
      urlError: bgT('errSimilarHttpOnly', 'Reverse similarity check only supports http/https pages'),
      catchError: bgT('errSimilarCannotRun', 'Unable to check similar assets on this page (refresh and try again)'),
      onResponse: function (r) { return r || { ok: false, matches: [] }; }
    });
  },
  FETCH_IMAGE_DATA: function (msg) { return fetchImageDataInWorker(msg || {}); },
  FETCH_FONT_DATA: function (msg) { return fetchFontDataInWorker(msg || {}); },
  folders: async function () {
    const r = await api('/api/folders', { timeout: 8000 });
    return {
      ok: r.ok,
      authRequired: !!r.authRequired,
      flat: (r.data && r.data.data && r.data.data.flat) || [],
      error: r.error
    };
  },
  tags: async function (msg) {
    const c = await cfg();
    const cacheKey = c.host + ':' + (activePort || c.port);
    const now = Date.now();
    if (!(msg && msg.force) && tagsCache.key === cacheKey && (now - tagsCache.ts) < TAG_CACHE_TTL_MS && tagsCache.tags.length) {
      return { ok: true, tags: tagsCache.tags, cached: true };
    }
    const r = await api('/api/tags', { timeout: 5000 });
    if (r.status === 404 || r.status === 405) return { ok: false, unsupported: true, tags: [] };
    if (!r.ok) return { ok: false, authRequired: !!r.authRequired, tags: [], error: r.error };
    const list = normalizeTagsList(r.data);
    tagsCache = { key: cacheKey, ts: now, tags: list };
    return { ok: true, tags: list };
  },
  checkUrls: async function (msg) {
    const urls = (msg && Array.isArray(msg.urls)) ? msg.urls.filter(Boolean).slice(0, 200) : [];
    if (!urls.length) return { ok: true, existing: {} };
    const r = await api('/api/collect/check', { method: 'POST', body: { urls: urls }, timeout: 8000 });
    if (r.status === 404 || r.status === 405) return { ok: false, unsupported: true, existing: {} };
    if (!r.ok) return { ok: false, authRequired: !!r.authRequired, existing: {}, error: r.error };
    return { ok: true, existing: normalizeCheckResult(r.data) };
  },
  collect: function (msg) {
    return performCollect(msg || {}, { skipQueue: !!(msg && msg.skipQueue) });
  },
  uploadBlob: function (msg) {
    return performUpload(msg || {}, { skipQueue: !!(msg && msg.skipQueue) });
  },
  collectAsset: async function (msg) {
    const payload = await applyStoredDefaults(msg, null, function (p) { return p.kind === 'palette' ? [bgT('tagPalette', 'palette')] : []; });
    return performCollectAsset(payload, { skipQueue: !!(msg && msg.skipQueue) });
  },
  uploadWebArchive: async function (msg) {
    const payload = await applyStoredDefaults(msg, { kind: 'web_archive', mimeType: 'text/html' }, function () { return [bgT('tagWebArchive', 'web-archive')]; });
    return performUpload(payload, { skipQueue: !!(msg && msg.skipQueue) });
  },
  uploadVideoFrame: async function (msg) {
    const payload = await applyStoredDefaults(msg, { kind: 'video_frame' }, function () {
      return [bgT('tagVideoFrame', 'video-frame'), bgT('tagTimestamp', 'timestamp')];
    });
    const res = await performUpload(payload, { skipQueue: !!(msg && msg.skipQueue) });
    if (res && res.unsupported && payload.pageUrl && /^https?:/i.test(payload.pageUrl)) {
      const fb = await performCollectAsset({
        kind: 'web_bookmark',
        domain: 'web_archive',
        name: payload.title || 'Video Bookmark',
        title: payload.title || 'Video Bookmark',
        url: payload.pageUrl,
        pageUrl: payload.pageUrl,
        bodyText: payload.pageUrl,
        bodyJson: payload.videoMeta || { url: payload.pageUrl, title: payload.title },
        previewText: payload.annotation || payload.pageUrl,
        annotation: payload.annotation || '',
        folderId: payload.folderId || null,
        tags: payload.tags || []
      }, { skipQueue: !!(msg && msg.skipQueue) });
      if (fb && fb.ok) fb.downgraded = true;
      return fb;
    }
    return res;
  },
  collectReaderMarkdown: async function (msg) {
    const payload = await applyStoredDefaults(msg, {
      kind: 'markdown_note',
      domain: 'text_code',
      codeLang: 'markdown'
    }, function () {
      return [bgT('tagReader', 'reader'), 'markdown'];
    });
    return performCollectAsset(payload, { skipQueue: !!(msg && msg.skipQueue) });
  },
  startWebArchive: function () {
    return dispatchActiveTab({
      msgType: 'trove:archive-page',
      requireHttp: true,
      urlError: bgT('errArchiveHttpOnly', 'Offline web archive only supports http/https pages'),
      catchError: bgT('errArchiveCannotRun', 'Unable to archive this page (refresh and try again)'),
      onResponse: function (r) { return r || { ok: false, error: bgT('errArchiveNoResponse', 'No response from web archive') }; }
    });
  },
  startReaderMarkdown: function () {
    return dispatchActiveTab({
      msgType: 'trove:reader-markdown',
      requireHttp: true,
      urlError: bgT('errReaderHttpOnly', 'Reader Markdown only supports http/https pages'),
      catchError: bgT('errReaderCannotRun', 'Unable to extract Markdown on this page (refresh and try again)'),
      onResponse: function (r) { return r || { ok: false, error: bgT('errReaderNoResponse', 'No response from Reader Markdown') }; }
    });
  },
  startCaptureVideoFrame: function () {
    return dispatchActiveTab({
      msgType: 'trove:capture-video-frame',
      rejectInternal: true,
      urlError: bgT('errVideoInternal', 'Video frame capture is not supported on built-in browser pages'),
      catchError: bgT('errVideoCannotRun', 'Unable to capture video frame on this page (refresh and try again)'),
      onResponse: function (r) { return r || { ok: false, error: bgT('errNoVideoFound', 'No active video found on this page') }; }
    });
  },
  startCaptureFullPage: function () {
    return dispatchActiveTab({
      msgType: 'trove:capture-fullpage',
      rejectInternal: true,
      urlError: bgT('errInternalPageCapture', 'Screenshots are not supported on built-in browser pages'),
      catchError: bgT('errFullPageCannotRun', 'Full-page screenshot is unavailable on this page (refresh and try again)'),
      onResponse: function (r) { return r || { ok: false, error: bgT('errCapturePageFailed', 'Unable to capture the current page') }; }
    });
  },
  startExtractPalette: function () {
    return dispatchActiveTab({
      msgType: 'trove:extract-palette',
      rejectInternal: true,
      urlError: bgT('errPaletteInternal', 'Palette extraction is not supported on built-in browser pages'),
      catchError: bgT('errPaletteCannotRun', 'Unable to extract palette on this page (refresh and try again)'),
      onResponse: function (r) { return r || { ok: false, error: bgT('errPaletteNoResponse', 'No response from palette extractor') }; }
    });
  },
  captureVisibleRaw: async function (msg, sender) {
    const winId = (sender && sender.tab && sender.tab.windowId != null) ? sender.tab.windowId : null;
    try {
      if (msg && (msg.throttled || msg.rawPng)) {
        const dataUrl = msg.throttled
          ? await captureVisibleTabThrottled(winId, { format: 'png' })
          : await captureVisibleTabWithFormat(winId, { format: 'png' });
        lastCaptureTabTs = Date.now();
        return { ok: true, dataUrl: dataUrl };
      }
      const dataUrl = await captureVisibleTabPng(winId);
      lastCaptureTabTs = Date.now();
      return { ok: true, dataUrl: dataUrl };
    } catch (e) {
      return { ok: false, error: String((e && e.message) || e) };
    }
  },
  captureVisible: function (msg) { return handleCaptureVisible(msg || {}); },
  collectBookmark: function (msg) { return handleCollectBookmark(msg || {}); },
  getQueue: offlineQueue.snapshot,
  changeQueueItem: offlineQueue.changeQueueItem,
  retryQueueItem: async function (msg) {
    if (!msg || !msg.id) return { ok: false };
    return offlineQueue.flush({ id: msg.id });
  },
  flushQueue: function (msg) {
    return offlineQueue.flush({ retryFailed: !!(msg && msg.retryFailed) });
  },
  clearQueue: offlineQueue.clear,
  config: cfg,
  startBatch: function () {
    return dispatchActiveTab({
      msgType: 'trove:batch',
      catchError: bgT('errBatchCannotRun', 'Unable to scan this page (chrome:// or Web Store)'),
      onResponse: function (r) {
        if (r && !r.count) return { ok: false, error: bgT('errBatchNoneDetected', 'No downloadable images detected on this page — try Box-Select') };
        return { ok: true, count: (r && r.count) || 0 };
      }
    });
  },
  startSelect: function () {
    return dispatchActiveTab({
      msgType: 'trove:select',
      catchError: bgT('errSelectCannotRun', 'Box-select is unavailable on this page (chrome:// or Web Store)')
    });
  },
  startCaptureRegion: function () {
    return dispatchActiveTab({
      msgType: 'trove:capture-region',
      catchError: bgT('errRegionCannotRun', 'Region screenshot is unavailable on this page (chrome:// or Web Store)')
    });
  }
};

chrome.runtime.onMessage.addListener(function (msg, sender, reply) {
  if (!msg || !msg.type || !HANDLERS[msg.type]) return false;
  HANDLERS[msg.type](msg, sender).then(
    function (r) { reply(r); },
    function (e) { reply({ ok: false, status: 0, error: String(e) }); }
  );
  return true;
});

// ---------------- 快捷键命令（manifest.json commands） ----------------
if (chrome.commands && chrome.commands.onCommand) {
  chrome.commands.onCommand.addListener(function (command, tab) {
    chrome.storage.local.get({ enabled: true }).then(function (c) {
      if (c && c.enabled === false) return;
      if (command === 'collect-page') {
        handleCollectBookmark({}, tab).catch(function () {});
      } else if (command === 'capture-visible') {
        handleCaptureVisible({}, tab).catch(function () {});
      } else if (command === 'capture-region' || command === 'batch-collect') {
        const msgType = command === 'capture-region' ? 'trove:capture-region' : 'trove:batch';
        const fallback = command === 'capture-region' ? HANDLERS.startCaptureRegion : HANDLERS.startBatch;
        if (tab && tab.id != null) sendTabMessage(tab.id, { type: msgType }).catch(function () {});
        else fallback().catch(function () {});
      }
    });
  });
}

// ---------------- 右键菜单与徽标：都跟着工具条图标里的总开关走 ----------------
function getContextMenus() {
  return [
    { id: 'trove-collect', title: bgT('menuCollect', 'Save to Trove'), contexts: ['image', 'video', 'page', 'link'] },
    { id: 'trove-find-similar', title: bgT('menuFindSimilar', 'Find Visual Similar in Trove'), contexts: ['image', 'page', 'link'] },
    { id: 'trove-capture-video-frame', title: bgT('menuCaptureVideoFrame', 'Capture Video Frame & Timestamp'), contexts: ['video', 'page'] },
    { id: 'trove-select', title: bgT('menuSelect', 'Box-Select Batch Download\u2026'), contexts: ['page', 'image', 'video'] },
    { id: 'trove-capture-region', title: bgT('menuCaptureRegion', 'Capture Region Screenshot\u2026'), contexts: ['page', 'image', 'video'] },
    { id: 'trove-capture-visible', title: bgT('menuCaptureVisible', 'Capture Visible Area'), contexts: ['page'] },
    { id: 'trove-capture-fullpage', title: bgT('menuCaptureFullPage', 'Capture Full Page (Scroll)'), contexts: ['page'] },
    { id: 'trove-bookmark', title: bgT('menuBookmark', 'Save Page Bookmark'), contexts: ['page'] },
    { id: 'trove-reader-markdown', title: bgT('menuReaderMarkdown', 'Save Clean Markdown (Reader)'), contexts: ['page'] },
    { id: 'trove-web-annotation', title: bgT('menuWebAnnotation', 'Save as W3C Web Annotation'), contexts: ['selection', 'page'] },
    { id: 'trove-web-archive', title: bgT('menuWebArchive', 'Save Offline Web Archive'), contexts: ['page'] },
    { id: 'trove-extract-palette', title: bgT('menuExtractPalette', 'Extract Page Palette (6 Colors + CSS Vars)'), contexts: ['page'] },
    { id: 'trove-clip-selection', title: bgT('menuClipSelection', 'Clip Selection to Trove (Auto Text/Code/Prompt)'), contexts: ['selection'] },
    { id: 'trove-clip-code', title: bgT('menuClipCode', 'Clip Selection as Code Snippet'), contexts: ['selection'] },
    { id: 'trove-clip-prompt', title: bgT('menuClipPrompt', 'Clip Selection as Prompt Template'), contexts: ['selection'] }
  ];
}

const MENU_TAB_MESSAGES = {
  'trove-web-archive': 'trove:archive-page',
  'trove-reader-markdown': 'trove:reader-markdown',
  'trove-web-annotation': 'trove:web-annotation',
  'trove-capture-fullpage': 'trove:capture-fullpage',
  'trove-extract-palette': 'trove:extract-palette',
  'trove-select': 'trove:select',
  'trove-capture-region': 'trove:capture-region'
};

let menusOn = null;
let menuSyncPromise = Promise.resolve();

function ensureMenus(force) {
  menuSyncPromise = menuSyncPromise.then(async function () {
    const c = await chrome.storage.local.get({ enabled: true });
    const want = c.enabled !== false;
    if (!force && menusOn === want) return want;
    await new Promise(function (res) {
      chrome.contextMenus.removeAll(function () { void chrome.runtime.lastError; res(); });
    });
    if (want) {
      const menus = getContextMenus();
      for (let i = 0; i < menus.length; i++) {
        await new Promise(function (res) {
          chrome.contextMenus.create(menus[i], function () { void chrome.runtime.lastError; res(); });
        });
      }
    }
    menusOn = want;
    return want;
  }).catch(function () { return menusOn; });
  return menuSyncPromise;
}

async function paintBadge() {
  const { enabled: on, count: qLen, failedCount: fLen } = await offlineQueue.badgeState();
  if (!on) {
    chrome.action.setBadgeText({ text: bgT('badgeOffText', 'OFF') });
    chrome.action.setBadgeBackgroundColor({ color: '#868e96' });
    chrome.action.setTitle({ title: bgT('badgeOffTitle', 'Trove Collector: Off (click icon to enable)') });
  } else if (qLen > 0) {
    chrome.action.setBadgeText({ text: String(qLen > 99 ? '99+' : qLen) });
    chrome.action.setBadgeBackgroundColor({ color: fLen > 0 ? '#e06c65' : '#f0a04b' });
    chrome.action.setTitle({
      title: fLen > 0
        ? bgT('badgeQueueWithFailedTitle', 'Trove Collector: $1 pending, $2 failed in offline queue', [qLen, fLen])
        : bgT('badgeQueueTitle', 'Trove Collector: $1 pending in offline queue', [qLen])
    });
  } else if (fLen > 0) {
    chrome.action.setBadgeText({ text: '!' });
    chrome.action.setBadgeBackgroundColor({ color: '#e06c65' });
    chrome.action.setTitle({ title: bgT('badgeFailedOnlyTitle', 'Trove Collector: $1 failed in offline queue (click to view)', [fLen]) });
  } else {
    chrome.action.setBadgeText({ text: '' });
    chrome.action.setTitle({ title: bgT('actionDefaultTitle', 'Trove Collector (click icon to toggle)') });
  }
}

paintBadge();
offlineQueue.start();

chrome.runtime.onInstalled.addListener(function () {
  menusOn = null;
  ensureMenus(true);
  paintBadge();
});

if (chrome.runtime.onStartup) {
  chrome.runtime.onStartup.addListener(function () {
    menusOn = null;
    ensureMenus(true);
    paintBadge();
  });
}

chrome.storage.onChanged.addListener(function (ch, area) {
  if (area !== 'local' || !ch) return;
  if (ch.enabled || offlineQueue.affectsBadge(ch)) {
    if (ch.enabled) ensureMenus(false);
    paintBadge();
  }
  if (ch.host || ch.port || ch.token) {
    activePort = null;
    tagsCache.ts = 0;
  }
});

chrome.contextMenus.onClicked.addListener(function (info, tab) {
  if (!tab || tab.id == null) return;
  const id = info.menuItemId;
  if (id === 'trove-capture-visible') {
    handleCaptureVisible({}, tab).catch(function () {});
  } else if (id === 'trove-bookmark') {
    handleCollectBookmark({}, tab).catch(function () {});
  } else if (id === 'trove-clip-selection' || id === 'trove-clip-code' || id === 'trove-clip-prompt') {
    const forced = id === 'trove-clip-code' ? 'code_snippet' : (id === 'trove-clip-prompt' ? 'prompt_template' : null);
    handleCollectSelection(info, tab, forced).catch(function () {});
  } else if (id === 'trove-capture-video-frame') {
    sendTabMessage(tab.id, { type: 'trove:capture-video-frame', fromContext: true }).catch(function () {});
  } else if (id === 'trove-find-similar') {
    chrome.tabs.sendMessage(tab.id, {
      type: 'trove:find-similar',
      fromContext: true,
      srcUrl: info.srcUrl || '',
      linkUrl: info.linkUrl || ''
    }, function () { void chrome.runtime.lastError; });
  } else if (id === 'trove-collect') {
    chrome.tabs.sendMessage(tab.id, {
      type: 'trove:context-collect',
      srcUrl: info.srcUrl || '',
      linkUrl: info.linkUrl || ''
    }, function () { void chrome.runtime.lastError; });
  } else if (MENU_TAB_MESSAGES[id]) {
    sendTabMessage(tab.id, { type: MENU_TAB_MESSAGES[id] }).catch(function () {});
  }
});
