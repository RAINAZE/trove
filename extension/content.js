/* Trove 采集 v4 —— content script 入口：右键菜单、快捷键与页面元信息桥接。
 * 拖拽在 drag.js（D8：不依赖原生 dragstart），截图/滚屏长图在 capture.js，
 * 单页归档在 archive.js，纯净 Reader Markdown 摘录在 reader.js，色板在 palette.js。
 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || T.contentInstalled) return;
  T.contentInstalled = true;
  const tr = T.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };

  let lastTarget = null;
  let lastContextPoint = null;
  window.addEventListener('contextmenu', function (e) {
    lastTarget = e.target;
    lastContextPoint = { x: e.clientX, y: e.clientY };
  }, true);

  chrome.runtime.onMessage.addListener(function (msg, sender, reply) {
    if (!msg || !msg.type) return false;

    if (msg.type === 'trove:toast') {
      if (T.toast && msg.text) T.toast(msg.text);
      reply({ ok: true });
      return false;
    }
    if (msg.type === 'trove:page-meta') {
      reply(T.collectPageMeta ? T.collectPageMeta() : { ok: true, title: document.title, url: location.href });
      return false;
    }
    if (msg.type === 'trove:selection-meta') {
      reply(T.collectSelectionMeta ? T.collectSelectionMeta(msg.selectionText || '') : { ok: false, text: msg.selectionText || '' });
      return false;
    }
    if (msg.type === 'trove:archive-page') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      if (!T.collectWebArchive) { reply({ ok: false, error: tr('errArchiveModuleMissing', 'Archive module not loaded') }); return false; }
      T.collectWebArchive(msg).then(
        function (r) { reply(r); },
        function (e) { reply({ ok: false, error: String((e && e.message) || e) }); }
      );
      return true;
    }
    if (msg.type === 'trove:reader-markdown') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      if (!T.collectReaderMarkdown) { reply({ ok: false, error: tr('errReaderModuleMissing', 'Reader Markdown module not loaded') }); return false; }
      T.collectReaderMarkdown(msg).then(
        function (r) { reply(r); },
        function (e) { reply({ ok: false, error: String((e && e.message) || e) }); }
      );
      return true;
    }
    if (msg.type === 'trove:web-annotation') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      if (!T.collectWebAnnotation) { reply({ ok: false, error: tr('errAnnotationModuleMissing', 'Web Annotation module not loaded') }); return false; }
      T.collectWebAnnotation(msg).then(
        function (r) { reply(r); },
        function (e) { reply({ ok: false, error: String((e && e.message) || e) }); }
      );
      return true;
    }
    if (msg.type === 'trove:find-similar') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      const rawUrl = msg.srcUrl || msg.linkUrl || '';
      let targetUrl = /^https?:/i.test(rawUrl) ? rawUrl : '';
      let targetTitle = document.title || '';
      if (!targetUrl && msg.fromContext && lastTarget && T.resolveSource) {
        const resolved = T.resolveSource(lastTarget);
        if (resolved && /^https?:/i.test(resolved.url || '')) {
          targetUrl = resolved.url;
          if (resolved.title) targetTitle = resolved.title;
        }
      }
      if (!targetUrl && /^https?:/i.test(location.href)) {
        targetUrl = location.href;
      }
      T.send({
        type: 'findSimilar',
        url: targetUrl,
        title: targetTitle,
        query: targetTitle,
        topK: 5
      }).then(
        function (r) {
          if (r && r.ok) {
            if (T.showSimilarOverlay) T.showSimilarOverlay(r.matches || [], tr('similarOverlayTitle', 'Similar Assets in Trove'));
          } else if (r && r.error && T.toast) {
            T.toast(r.error);
          }
          reply(r || { ok: false, matches: [] });
        },
        function (e) {
          reply({ ok: false, matches: [], error: String((e && e.message) || e) });
        }
      );
      return true;
    }
    if (msg.type === 'trove:capture-video-frame') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      if (!T.captureCurrentVideoFrame) { reply({ ok: false, error: tr('errVideoModuleMissing', 'Video capture module not loaded') }); return false; }
      T.captureCurrentVideoFrame({
        el: msg.fromContext ? lastTarget : null,
        point: msg.fromContext ? lastContextPoint : null,
        folderId: msg.folderId,
        tags: msg.tags
      }).then(
        function (r) { reply(r); },
        function (e) { reply({ ok: false, error: String((e && e.message) || e) }); }
      );
      return true;
    }
    if (msg.type === 'trove:capture-fullpage') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      if (!T.startFullPageCapture) { reply({ ok: false, error: tr('errCaptureModuleMissing', 'Capture module not loaded') }); return false; }
      reply(T.startFullPageCapture(msg));
      return false;
    }
    if (msg.type === 'trove:extract-palette') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      if (!T.collectPagePalette) { reply({ ok: false, error: tr('errPaletteModuleMissing', 'Palette module not loaded') }); return false; }
      T.collectPagePalette(msg).then(
        function (r) { reply(r); },
        function (e) { reply({ ok: false, error: String((e && e.message) || e) }); }
      );
      return true;
    }
    if (msg.type === 'trove:select') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      if (T.startSelect) T.startSelect();
      reply({ ok: true });
      return false;
    }
    if (msg.type === 'trove:capture-region') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      if (T.startRegionCapture) T.startRegionCapture();
      reply({ ok: true });
      return false;
    }
    if (msg.type === 'trove:batch') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      const items = T.collectAll ? T.collectAll() : [];
      if (T.openBatch) T.openBatch(items);
      reply({ ok: true, count: items.length });
      return false;
    }
    if (msg.type === 'trove:context-collect') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      const url = msg.srcUrl || msg.linkUrl || '';
      const passUrl = (/^https?:/i.test(url) || (T.isInlineMediaUri && T.isInlineMediaUri(url))) ? url : '';
      T.collectElement(lastTarget, passUrl);
      reply({ ok: true });
      return false;
    }
    return false;
  });
})();
