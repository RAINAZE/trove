/* Trove 采集 —— 批量下载窗口（Eagle 式大窗口）
 * 入口：工具条弹层的「批量下载此页图片」/「框选批量下载」，或选区松手。
 * 形态：同页 top layer 大窗口（popover），中间缩略图网格可勾选，底部选文件夹/标签后一次性下载。
 * 依赖：util.js（T.send/T.storageGet/T.storageSet/T.toast）。
 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || T.batchInstalled) return;
  T.batchInstalled = true;

  const FONT_UI = '-apple-system,BlinkMacSystemFont,"PingFang SC","Microsoft YaHei",system-ui,sans-serif';
  const tr = T.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };
  const CSS = [
    ':host{color-scheme:dark light;',
    '--bg:#22242a;--surface:#262930;--surface-sub:#23262d;--surface-elev:#2b2f37;--surface-elev-hover:#353a44;',
    '--input-bg:#1b1d22;--thumb-bg:#14161a;--text:#eef0f3;--text-body:#dfe3e9;--text-sec:#9aa1ad;--text-muted:#8e96a2;',
    '--border:#343943;--border-outer:#3c414b;--border-ctrl:#454b57;--border-hover:#5a6170;--border-card:#3a3f49;--border-cap:#2e323a;',
    '--accent:#f0a04b;--accent-hover:#f5b467;--accent-on:#1b1d22;--accent-ring:rgba(240,160,75,.16);',
    '--disabled-bg:#3b3f48;--disabled-fg:#8e96a2;--ok:#9fd8a8;--err:#ff9a8b;--shadow:0 24px 70px rgba(0,0,0,.6);}',
    '@media (prefers-color-scheme:light){:host{',
    '--bg:#f4f5f7;--surface:#ffffff;--surface-sub:#f8f9fb;--surface-elev:#eef0f4;--surface-elev-hover:#e3e6ed;',
    '--input-bg:#ffffff;--thumb-bg:#eceef2;--text:#1a1d24;--text-body:#1f2430;--text-sec:#4f5665;--text-muted:#646c7a;',
    '--border:#d5d9e2;--border-outer:#c7cdd9;--border-ctrl:#b8c0cf;--border-hover:#717989;--border-card:#d5d9e2;--border-cap:#e5e7eb;',
    '--accent:#b45309;--accent-hover:#9a4a06;--accent-on:#ffffff;--accent-ring:rgba(180,83,9,.18);',
    '--disabled-bg:#e5e7eb;--disabled-fg:#6b7280;--ok:#15703a;--err:#b91c1c;--shadow:0 20px 56px rgba(15,23,42,.22);}}',
    '.bd{position:fixed;left:0;top:0;right:0;bottom:0;background:rgba(12,13,16,.42)}',
    '.win{position:fixed;left:50%;top:50%;transform:translate(-50%,-50%);',
    'width:min(780px,92vw);height:min(620px,86vh);box-sizing:border-box;display:flex;flex-direction:column;',
    'font:14px/1.5 ' + FONT_UI + ';color:var(--text);background:var(--bg);',
    'border:1px solid var(--border-outer);border-radius:14px;box-shadow:var(--shadow);overflow:hidden}',
    '.hd{display:flex;align-items:center;gap:10px;padding:14px 16px;border-bottom:1px solid var(--border);background:var(--surface)}',
    '.hd .t{font:600 16px/1.2 ' + FONT_UI + '}',
    '.hd .n{font-size:12px;color:var(--text-sec)}',
    '.x{margin-left:auto;width:28px;height:28px;border:0;border-radius:8px;background:transparent;color:var(--text-sec);',
    'font-size:18px;line-height:1;cursor:pointer}',
    '.x:hover{background:var(--surface-elev-hover);color:var(--text)}',
    '.bar{display:flex;align-items:center;gap:8px;padding:10px 16px;border-bottom:1px solid var(--border);flex-wrap:wrap}',
    '.bar button{padding:5px 10px;border:1px solid var(--border-ctrl);border-radius:8px;background:var(--surface-elev);color:var(--text-body);',
    'font:12px/1.4 ' + FONT_UI + ';cursor:pointer}',
    '.bar button:hover{background:var(--surface-elev-hover);border-color:var(--border-hover)}',
    '.bar .tip{margin-left:auto;font-size:12px;color:var(--text-muted)}',
    '.fbar{display:flex;align-items:center;gap:8px;padding:8px 16px;border-bottom:1px solid var(--border);background:var(--surface-sub)}',
    '.fbar input,.fbar select{box-sizing:border-box;padding:5px 8px;border:1px solid var(--border-ctrl);border-radius:7px;',
    'background:var(--input-bg);color:var(--text);font:12px/1.4 ' + FONT_UI + ';outline:none}',
    '.fbar input{flex:1;min-width:120px}',
    '.fbar input:focus,.fbar select:focus{border-color:var(--accent)}',
    '.fbar select{flex:none}',
    '.grid{flex:1;overflow:auto;display:grid;grid-template-columns:repeat(auto-fill,minmax(136px,1fr));',
    'gap:10px;padding:14px 16px;align-content:start}',
    '.it{position:relative;border:2px solid var(--border-card);border-radius:10px;overflow:hidden;background:var(--input-bg);cursor:pointer;',
    'transition:border-color .12s ease,box-shadow .12s ease}',
    '.it.hidden{display:none}',
    '.it:hover{border-color:var(--border-hover)}',
    '.it.on{border-color:var(--accent);box-shadow:0 0 0 3px var(--accent-ring)}',
    '.it .thumb{position:relative;width:100%;height:104px;background:var(--thumb-bg);overflow:hidden}',
    '.it img{display:block;width:100%;height:104px;object-fit:cover;background:var(--thumb-bg)}',
    '.it.vec img{object-fit:contain;padding:8px;box-sizing:border-box;background:repeating-conic-gradient(var(--surface-elev) 0% 25%,var(--thumb-bg) 0% 50%) 50%/12px 12px}',
    '.it .ph{display:none;height:104px;align-items:center;justify-content:center;padding:6px;box-sizing:border-box;',
    'font-size:11px;color:var(--text-muted);text-align:center;word-break:break-all}',
    '.it .vec-ph{display:none;height:104px;flex-direction:column;align-items:center;justify-content:center;gap:6px;',
    'background:var(--surface-elev);color:var(--text-body);padding:8px;box-sizing:border-box}',
    '.it .vec-ph svg{width:28px;height:28px;opacity:.9}',
    '.it .vec-badge{font:600 10px/1.2 ' + FONT_UI + ';letter-spacing:.6px;padding:2px 6px;border-radius:5px;',
    'background:rgba(240,160,75,.18);color:var(--accent);border:1px solid rgba(240,160,75,.4)}',
    '.it.bad img{display:none}.it.bad .ph{display:flex}',
    '.it.vec-fallback img{display:none}.it.vec-fallback .vec-ph{display:flex}',
    '.it .dim{display:none;position:absolute;left:6px;bottom:6px;padding:1px 5px;border-radius:5px;',
    'background:rgba(16,18,24,.82);color:#eef0f3;border:1px solid rgba(255,255,255,.12);',
    'font:600 10px/1.3 ' + FONT_UI + ';font-variant-numeric:tabular-nums;pointer-events:none}',
    '.it .dim.on{display:inline-block}',
    '.it .tick{position:absolute;right:6px;top:6px;width:20px;height:20px;border-radius:50%;',
    'border:2px solid rgba(255,255,255,.9);background:rgba(0,0,0,.4);box-sizing:border-box}',
    '.it .dup{display:none;position:absolute;left:6px;top:6px;padding:2px 6px;border-radius:999px;',
    'background:rgba(24,26,32,.86);color:#f6c978;border:1px solid rgba(240,160,75,.55);font:600 10px/1.2 ' + FONT_UI + '}',
    '.it.dup-hit .dup{display:inline-block}',
    '.it.on .tick{background:var(--accent);border-color:var(--accent)}',
    '.it.on .tick:after{content:"";position:absolute;left:6px;top:3px;width:5px;height:9px;',
    'border:solid var(--accent-on);border-width:0 2px 2px 0;transform:rotate(42deg)}',
    '.it .cap{display:block;padding:6px 8px;font-size:11px;color:var(--text-sec);white-space:nowrap;overflow:hidden;',
    'text-overflow:ellipsis;border-top:1px solid var(--border-cap)}',
    '.ft{display:flex;align-items:center;gap:10px;padding:12px 16px;border-top:1px solid var(--border);background:var(--surface)}',
    '.ft .lb{font-size:12px;color:var(--text-sec)}',
    '.ft select,.ft input{box-sizing:border-box;padding:7px 9px;border:1px solid var(--border-ctrl);border-radius:8px;',
    'background:var(--input-bg);color:var(--text);font:13px/1.4 ' + FONT_UI + ';outline:none}',
    '.ft select{max-width:190px}',
    '.ft input{width:150px}',
    '.go{margin-left:auto;padding:10px 18px;border:0;border-radius:9px;background:var(--accent);color:var(--accent-on);',
    'font:600 14px/1 ' + FONT_UI + ';cursor:pointer}',
    '.go:hover{background:var(--accent-hover)}',
    '.go[disabled]{background:var(--disabled-bg);color:var(--disabled-fg);cursor:default}',
    '.st{min-height:16px;padding:0 16px 12px;font-size:12px;color:var(--ok)}',
    '.st.bad{color:var(--err)}'
  ].join('');

  const B = {
    host: null, root: null, items: [], sel: [], visible: [], cards: [],
    existingMap: Object.create(null), folder: null, busy: false,
    filterKw: '', filterMin: 0, lastClickedIdx: -1, dupCount: 0
  };

  function build() {
    if (B.host) return;
    const host = document.createElement('div');
    host.id = 'trove-batch-window';       // 探针定位用
    host.setAttribute('popover', 'manual');
    host.style.cssText = 'position:fixed;top:0;left:0;right:auto;bottom:auto;width:0;height:0;' +
      'margin:0;border:0;padding:0;background:transparent;overflow:visible;display:none';
    const root = host.attachShadow({ mode: 'open' });
    root.innerHTML = '<style>' + CSS + '</style>' +
      '<div class="bd" id="bd"></div>' +
      '<div class="win" id="win">' +
      '<div class="hd"><span class="t">' + tr('batchTitle', 'Batch Download') + '</span><span class="n" id="hn"></span>' +
      '<button class="x" id="close" title="' + tr('batchCloseTitle', 'Close (Esc)') + '">\u00d7</button></div>' +
      '<div class="bar"><button id="all">' + tr('batchSelectAll', 'All') + '</button>' +
      '<button id="inv">' + tr('batchInvert', 'Invert') + '</button>' +
      '<button id="none">' + tr('batchSelectNone', 'None') + '</button>' +
      '<button id="skipDup" style="display:none">' + tr('batchUnselectDup', 'Skip In Library') + '</button>' +
      '<span class="tip" id="dupTip">' + tr('batchClickThumbTip', 'Click thumbnails to toggle selection') + '</span></div>' +
      '<div class="fbar">' +
      '<input id="fKw" type="search" autocomplete="off" placeholder="' + tr('batchFilterPlaceholder', 'Filter by title or URL\u2026') + '">' +
      '<select id="fMin">' +
      '<option value="0">' + tr('batchMinSizeAny', 'Any size') + '</option>' +
      '<option value="200">\u2265 200 px</option>' +
      '<option value="400">\u2265 400 px</option>' +
      '<option value="800">\u2265 800 px</option>' +
      '<option value="1200">\u2265 1200 px</option>' +
      '</select>' +
      '</div>' +
      '<div class="grid" id="grid"></div>' +
      '<div class="ft"><span class="lb">' + tr('batchFolder', 'Folder') + '</span><select id="folder"></select>' +
      '<span class="lb">' + tr('batchTags', 'Tags') + '</span><input id="tags" autocomplete="off" placeholder="' + tr('dragTagsPlaceholder', 'Tags (comma-separated, auto-complete)') + '">' +
      '<button class="go" id="go">' + tr('batchDownload', 'Download') + '</button></div>' +
      '<div class="st" id="st"></div>' +
      '</div>';
    document.documentElement.appendChild(host);
    B.host = host; B.root = root;
    root.getElementById('bd').addEventListener('click', close);
    root.getElementById('close').addEventListener('click', close);
    root.getElementById('all').addEventListener('click', function () { setAll(true); });
    root.getElementById('none').addEventListener('click', function () { setAll(false); });
    root.getElementById('inv').addEventListener('click', invert);
    root.getElementById('skipDup').addEventListener('click', toggleDuplicates);
    root.getElementById('go').addEventListener('click', download);
    root.getElementById('folder').addEventListener('change', function () {
      B.folder = this.value || null;
      T.storageSet({ folderId: B.folder });
    });
    root.getElementById('fKw').addEventListener('input', function () {
      B.filterKw = String(this.value || '').trim().toLowerCase();
      applyFilter();
    });
    root.getElementById('fMin').addEventListener('change', function () {
      B.filterMin = parseInt(this.value, 10) || 0;
      if (B.filterMin > 0) {
        const imgs = B.root.querySelectorAll('.it img');
        for (let i = 0; i < imgs.length; i++) imgs[i].loading = 'eager';
      }
      applyFilter();
    });
    const tagsInput = root.getElementById('tags');
    tagsInput.addEventListener('change', function () { T.storageSet({ tags: tagsInput.value }); });
    if (T.attachTagAutocomplete) T.attachTagAutocomplete(tagsInput, root);
  }

  function open() {
    build();
    B.host.style.display = 'block';
    try { if (!B.host.matches(':popover-open')) B.host.showPopover(); } catch (e) {}
  }
  function close() {
    if (!B.host) return;
    try { if (B.host.matches(':popover-open')) B.host.hidePopover(); } catch (e) {}
    B.host.style.display = 'none';
    B.items = []; B.sel = []; B.visible = []; B.cards = []; B.busy = false;
    B.lastClickedIdx = -1; B.dupCount = 0;
  }
  function setStatus(text, bad) {
    const el = B.root.getElementById('st');
    el.textContent = text || '';
    el.className = bad ? 'st bad' : 'st';
  }
  function setAll(v) {
    for (let i = 0; i < B.items.length; i++) {
      if (B.visible[i]) B.sel[i] = v;
    }
    paintSel();
  }
  function invert() {
    for (let i = 0; i < B.items.length; i++) {
      if (B.visible[i]) B.sel[i] = !B.sel[i];
    }
    paintSel();
  }
  function hasSelectedDuplicate() {
    for (let i = 0; i < B.items.length; i++) {
      if (B.visible[i] !== false && B.existingMap[B.items[i].url] && B.sel[i]) return true;
    }
    return false;
  }
  function updateSkipDupButton() {
    if (!B.root) return;
    const skipBtn = B.root.getElementById('skipDup');
    if (!skipBtn) return;
    if (!B.dupCount) {
      skipBtn.style.display = 'none';
      return;
    }
    skipBtn.style.display = 'inline-block';
    const selectedDup = hasSelectedDuplicate();
    skipBtn.textContent = (selectedDup
      ? tr('batchUnselectDup', 'Skip In Library')
      : tr('batchIncludeDup', 'Include In Library')) + ' (' + B.dupCount + ')';
  }
  function toggleDuplicates() {
    const shouldSelect = !hasSelectedDuplicate();
    for (let i = 0; i < B.items.length; i++) {
      if (B.visible[i] !== false && B.existingMap[B.items[i].url]) {
        B.sel[i] = shouldSelect;
      }
    }
    paintSel();
  }
  function initialDimsOf(it) {
    if (!it) return { w: 0, h: 0 };
    if (it.el) {
      if (it.el.tagName === 'IMG' && it.el.naturalWidth > 0 && it.el.naturalHeight > 0) {
        return { w: it.el.naturalWidth, h: it.el.naturalHeight };
      }
      if (it.el.tagName === 'CANVAS' && it.el.width > 0 && it.el.height > 0) {
        return { w: it.el.width, h: it.el.height };
      }
      if (it.el.getBoundingClientRect) {
        try {
          const r = it.el.getBoundingClientRect();
          if (r.width > 0 && r.height > 0 && (it.type === 'svg' || it.type === 'canvas')) {
            return { w: Math.round(r.width), h: Math.round(r.height) };
          }
        } catch (e) {}
      }
    }
    const m = /\/(\d+)x(\d+)$/.exec(String(it.url || ''));
    if (m) return { w: parseInt(m[1], 10) || 0, h: parseInt(m[2], 10) || 0 };
    return { w: 0, h: 0 };
  }
  function makeVectorPreviewUrl(it) {
    if (!it || !it.el) return '';
    if (it.type === 'canvas' && typeof it.el.toDataURL === 'function') {
      try { return it.el.toDataURL('image/png'); } catch (e) { return ''; }
    }
    if (it.type === 'svg') {
      try {
        const clone = it.el.cloneNode(true);
        if (!clone.getAttribute('xmlns')) clone.setAttribute('xmlns', 'http://www.w3.org/2000/svg');
        const r = it.el.getBoundingClientRect();
        if (!clone.getAttribute('width') && r.width > 0) clone.setAttribute('width', String(Math.round(r.width)));
        if (!clone.getAttribute('height') && r.height > 0) clone.setAttribute('height', String(Math.round(r.height)));
        const xml = new XMLSerializer().serializeToString(clone);
        if (T.utf8ToBase64) return 'data:image/svg+xml;base64,' + T.utf8ToBase64(xml);
      } catch (e) {}
    }
    return '';
  }
  function makeVectorIconMarkup(kind) {
    if (kind === 'canvas') {
      return '<svg viewBox="0 0 24 24" fill="none" stroke="#f0a04b" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">' +
        '<rect x="3" y="4" width="18" height="14" rx="2"/><path d="M8 21h8M12 18v3"/><path d="M7 13l3-3 2.5 2.5L16 9l2 2"/></svg>' +
        '<span class="vec-badge">CANVAS</span>';
    }
    return '<svg viewBox="0 0 24 24" fill="none" stroke="#f0a04b" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">' +
      '<polygon points="12 3 21 19 3 19"/><circle cx="12" cy="13.5" r="2.2"/></svg>' +
      '<span class="vec-badge">SVG</span>';
  }
  function applyFilter() {
    if (!B.root) return;
    const kw = B.filterKw;
    const minDim = B.filterMin;
    for (let i = 0; i < B.items.length; i++) {
      const it = B.items[i];
      let show = true;
      if (kw) {
        const hay = (String(it.title || '') + ' ' + String(it.url || '')).toLowerCase();
        if (hay.indexOf(kw) < 0) show = false;
      }
      if (show && minDim > 0) {
        const maxD = Math.max(it._w || 0, it._h || 0);
        if (maxD > 0 && maxD < minDim) show = false;
      }
      B.visible[i] = show;
      if (B.cards[i]) B.cards[i].classList.toggle('hidden', !show);
    }
    paintSel();
  }
  async function checkDuplicates() {
    if (!B.root) return;
    B.existingMap = Object.create(null);
    B.dupCount = 0;
    const skipBtn = B.root.getElementById('skipDup');
    const dupTip = B.root.getElementById('dupTip');
    if (skipBtn) skipBtn.style.display = 'none';
    if (dupTip) dupTip.textContent = tr('batchClickThumbTip', 'Click to select · Shift-click range · ⌘↩ Save');
    const urls = B.items.filter(function (s) { return s && /^https?:/i.test(s.url || ''); })
      .map(function (s) { return s.url; });
    if (!urls.length) return;
    const r = await T.send({ type: 'checkUrls', urls: urls });
    if (!B.root || !r || !r.ok || !r.existing) return;
    B.existingMap = r.existing;
    const cards = B.cards;
    let dupCount = 0;
    for (let i = 0; i < B.items.length && i < cards.length; i++) {
      const hit = !!B.existingMap[B.items[i].url];
      cards[i].classList.toggle('dup-hit', hit);
      if (hit) {
        dupCount++;
        // Auto-deselect exact in-library duplicates so users don't re-import them accidentally
        B.sel[i] = false;
      }
    }
    B.dupCount = dupCount;
    if (dupCount > 0) {
      paintSel();
      if (dupTip) dupTip.textContent = tr('batchDupAutoSkippedTip', 'Auto-skipped $1 already in library · Shift-click range · ⌘↩ Save', [dupCount]);
    }
  }
  function paintSel() {
    const root = B.root;
    let n = 0;
    let visCount = 0;
    for (let i = 0; i < B.cards.length; i++) {
      const vis = B.visible[i] !== false;
      if (vis) visCount++;
      B.cards[i].classList.toggle('on', !!B.sel[i]);
      if (vis && B.sel[i]) n++;
    }
    root.getElementById('hn').textContent = (visCount !== B.items.length)
      ? tr('batchCountFiltered', 'Showing $1 of $2', [visCount, B.items.length])
      : tr('batchCountTotal', '$1 total', [B.items.length]);
    const go = root.getElementById('go');
    go.textContent = n ? tr('batchDownloadCount', 'Download ($1)', [n]) : tr('batchDownload', 'Download');
    go.disabled = !n || B.busy;
    updateSkipDupButton();
  }
  function render() {
    const grid = B.root.getElementById('grid');
    grid.textContent = '';
    B.cards = [];
    B.visible = B.items.map(function () { return true; });
    for (let i = 0; i < B.items.length; i++) {
      const it = B.items[i];
      const dims = initialDimsOf(it);
      it._w = dims.w;
      it._h = dims.h;
      const isVec = it.type === 'canvas' || it.type === 'svg' || /^(canvas|svg):\/\//i.test(String(it.url || ''));
      const vecKind = (it.type === 'canvas' || /^canvas:\/\//i.test(String(it.url || ''))) ? 'canvas' : 'svg';

      const el = document.createElement('div');
      el.className = 'it' + (B.sel[i] ? ' on' : '') + (isVec ? ' vec' : '');

      const thumb = document.createElement('div');
      thumb.className = 'thumb';

      const img = document.createElement('img');
      img.loading = 'lazy';
      let srcUrl = it.thumb || (/^(https?|data|blob):/i.test(it.url) ? it.url : '');
      if (!srcUrl && isVec) {
        srcUrl = makeVectorPreviewUrl(it);
      }

      const dim = document.createElement('span');
      dim.className = 'dim' + (it._w > 0 && it._h > 0 ? ' on' : '');
      if (it._w > 0 && it._h > 0) dim.textContent = it._w + '\u00d7' + it._h;

      if (srcUrl) {
        img.src = srcUrl;
        img.addEventListener('load', function () {
          if (img.naturalWidth > 0 && img.naturalHeight > 0) {
            it._w = img.naturalWidth;
            it._h = img.naturalHeight;
            dim.textContent = it._w + '\u00d7' + it._h;
            dim.classList.add('on');
            if (B.filterMin > 0) applyFilter();
          }
        });
        img.addEventListener('error', function () {
          if (isVec) el.classList.add('vec-fallback');
          else el.classList.add('bad');
        });
      } else if (isVec) {
        el.classList.add('vec-fallback');
      } else {
        el.classList.add('bad');
      }

      const ph = document.createElement('div');
      ph.className = 'ph';
      ph.textContent = it.title || it.url;

      const vecPh = document.createElement('div');
      vecPh.className = 'vec-ph';
      vecPh.innerHTML = makeVectorIconMarkup(vecKind);

      const dup = document.createElement('span');
      dup.className = 'dup';
      dup.textContent = tr('dragInLibrary', 'In Library');
      const tick = document.createElement('span');
      tick.className = 'tick';
      const cap = document.createElement('span');
      cap.className = 'cap';
      cap.textContent = it.title || it.url;
      cap.title = it.title || it.url;

      thumb.appendChild(img);
      thumb.appendChild(ph);
      thumb.appendChild(vecPh);
      thumb.appendChild(dim);
      thumb.appendChild(dup);
      thumb.appendChild(tick);
      el.appendChild(thumb);
      el.appendChild(cap);

      el.addEventListener('click', function (e) {
        if (e && e.shiftKey && B.lastClickedIdx >= 0 && B.lastClickedIdx < B.items.length && B.lastClickedIdx !== i) {
          const targetVal = !!B.sel[B.lastClickedIdx];
          const lo = Math.min(B.lastClickedIdx, i);
          const hi = Math.max(B.lastClickedIdx, i);
          for (let k = lo; k <= hi; k++) {
            if (B.visible[k] !== false) B.sel[k] = targetVal;
          }
          B.lastClickedIdx = i;
        } else {
          B.sel[i] = !B.sel[i];
          B.lastClickedIdx = i;
        }
        paintSel();
      });
      grid.appendChild(el);
      B.cards.push(el);
    }
    paintSel();
  }
  async function loadFolders() {
    const sel = B.root.getElementById('folder');
    const st = await T.storageGet({ folderId: null, tags: '' });
    B.folder = st.folderId || null;
    B.root.getElementById('tags').value = st.tags || '';
    sel.textContent = '';
    const o0 = document.createElement('option');
    o0.value = ''; o0.textContent = tr('folderUncategorized', 'Uncategorized (Root)');
    sel.appendChild(o0);
    let r = null;
    try { r = await T.send({ type: 'folders' }); } catch (e) { r = null; }
    const flat = (r && r.flat) || [];
    for (let i = 0; i < flat.length; i++) {
      const o = document.createElement('option');
      o.value = flat[i].id;
      o.textContent = new Array(Math.min(flat[i].depth || 0, 4) + 1).join('\u3000') + flat[i].name;
      sel.appendChild(o);
    }
    const hasVal = !!B.folder && Array.from(sel.options).some(function (op) { return op.value === B.folder; });
    sel.value = hasVal ? B.folder : '';
    B.folder = sel.value || null;
  }
  async function download() {
    if (B.busy) return;
    const items = [];
    for (let i = 0; i < B.items.length; i++) {
      if (B.visible[i] !== false && B.sel[i]) items.push(B.items[i]);
    }
    if (!items.length) return;
    B.busy = true;
    paintSel();
    setStatus(tr('batchProgress', 'Done $1 / $2', [0, items.length]));
    const tagText = B.root.getElementById('tags').value;
    const tags = tagText.split(/[,，]/).map(function (s) { return s.trim(); }).filter(Boolean);
    const r = await T.submitSmartCollect(items, B.folder || null, tags, {
      onProgress: function (p) {
        if (!B.root) return;
        setStatus(p.skipped
          ? tr('batchProgressWithSkipped', 'Done $1 / $2, skipped $3', [p.done, p.total, p.skipped])
          : tr('batchProgress', 'Done $1 / $2', [p.done, p.total]));
      }
    });
    B.busy = false;
    if (r.queued && !r.imported) {
      setStatus(r.error || tr('dragQueuedStatus', 'Trove not running — queued offline, will import on reconnect'), false);
      if (T.toast) T.toast(r.error || tr('dragQueuedToast', 'Added to offline retry queue'));
      await T.storageSet({ tags: tagText, folderId: B.folder || null });
      paintSel();
      setTimeout(close, 1600);
      return;
    }
    if (!r.ok && !r.imported) {
      setStatus(tr('batchDownloadFailed', 'Download failed: $1', [r.error || tr('errSubmitFailed', 'Submission failed')]), true);
      paintSel();
      return;
    }
    const n = r.imported || 0;
    const sk = (r.skipped || []).length;
    const reason = sk ? ((r.skipped[0] && r.skipped[0].reason) || '') : '';
    setStatus(n
      ? (sk ? tr('statusImportedWithSkipped', 'Saved $1 item(s), skipped $2', [n, sk]) : tr('statusImported', 'Saved $1 item(s)', [n]))
      : (reason ? tr('statusNotImportedReason', 'Nothing imported ($1)', [reason]) : tr('statusNotImported', 'Nothing imported')), !n);
    const note = T.collectNote(r);      // 原图没拿到时如实说一声（A4-03）
    if (note && T.toast) T.toast(note);
    await T.storageSet({ tags: tagText, folderId: B.folder || null });
    paintSel();
    if (n) setTimeout(close, 1200);
  }

  T.openBatch = async function (items, opts) {
    if (!T.enabled) { if (T.toast) T.toast(tr('errCollectorDisabledHint', 'Trove Collector is turned off (click the toolbar icon to enable)')); return; }
    items = (items || []).filter(function (s) { return s && (s.url || s.needUpload); });
    if (!items.length) { if (T.toast) T.toast(tr('toastNoDownloadableImages', 'No downloadable images found')); return; }
    build();
    B.items = items;
    B.sel = items.map(function () { return true; });   // 默认全选，查重后自动取消已在库项
    B.filterKw = '';
    B.filterMin = 0;
    B.lastClickedIdx = -1;
    B.dupCount = 0;
    const fKw = B.root.getElementById('fKw');
    const fMin = B.root.getElementById('fMin');
    if (fKw) fKw.value = '';
    if (fMin) fMin.value = '0';
    setStatus('');
    render();
    open();
    await loadFolders();
    paintSel();
    checkDuplicates().catch(function () {});
    return items.length;
  };
  T.closeBatch = close;
  // 关掉总开关时立刻收掉窗口
  if (T.onDisabled) T.onDisabled(close);
  window.addEventListener('keydown', function (e) {
    const isOpen = B.host && B.host.style.display !== 'none';
    if (!isOpen) return;
    if (e.key === 'Escape') {
      close();
      e.stopPropagation();
    } else if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) {
      e.preventDefault();
      e.stopPropagation();
      download();
    }
  }, true);
})();
