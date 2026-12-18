/* Trove 采集 v4 —— Reader Clean Markdown 网页正文摘录器（纯原生 ES，零构建）
 * 职责：
 *   1) 智能识别页面主正文容器（兼容 Article/Main/JSON-LD/知乎/微信/博客/文档站），剥离导航、评论与广告噪声；
 *   2) 提取标题、来源 URL、作者、发布日期与站点名，将 DOM 转换为结构清晰的 Markdown（标题/段落/围栏代码块/引用/列表/表格/图片链接）；
 *   3) 经 POST /api/collect/asset（kind: 'markdown_note'）直传 Trove，原生接入 FTS5 全文检索与 AI 语义索引。
 */
(function () {
  'use strict';
  const T = (window.Trove = window.Trove || {});
  if (T.readerInstalled) return;
  T.readerInstalled = true;

  const MAX_MARKDOWN_BYTES = 450 * 1024; // 留出余量，严格低于服务端 512 KiB snippet 上限
  const NEGATIVE_CLASS_RE = /(comment|disqus|sidebar|widget|nav|navbar|topbar|footer|header|breadcrumb|related|recommend|share|social|advert|ad-|sponsor|promo|popup|modal|cookie|newsletter|subscribe|pagination|pager|copy-btn|copy-button|toolbar|masthead)/i;
  const POSITIVE_CLASS_RE = /(article|content|entry|post|story|markdown|prose|rich_media_content|Post-RichText|doc-content|main-content|detail-content|blog-post|wiki-content)/i;
  const REMOVE_NOISE_SEL = [
    'script', 'style', 'noscript', 'template', 'iframe', 'frame', 'object', 'embed',
    'canvas', 'svg', 'form', 'button', 'input', 'select', 'textarea', 'nav', 'footer', 'aside',
    '[aria-hidden="true"]', '[hidden]', '[role="navigation"]', '[role="banner"]',
    '[role="contentinfo"]', '[role="complementary"]', '[role="search"]',
    '[data-trove-ui]', '#trove-drag-panel', '#trove-batch-window'
  ].join(', ');

  function cleanText(s) {
    return String(s || '').replace(/[\u200b-\u200d\ufeff]/g, '').replace(/\s+/g, ' ').trim();
  }

  function resolveAbs(raw) {
    const s = String(raw || '').trim();
    if (!s) return '';
    if (/^(javascript|vbscript|data):/i.test(s)) return '';
    try { return new URL(s, location.href).href; } catch (e) { return ''; }
  }

  function metaContent(sel) {
    try {
      const el = document.querySelector(sel);
      return el ? cleanText(el.getAttribute('content') || '') : '';
    } catch (e) {
      return '';
    }
  }

  function parseJsonLdArticle() {
    const out = { title: '', author: '', publishedAt: '', siteName: '', description: '' };
    const scripts = document.querySelectorAll('script[type="application/ld+json"]');
    function scanNode(node) {
      if (!node || typeof node !== 'object') return;
      if (Array.isArray(node)) {
        for (let i = 0; i < node.length; i++) scanNode(node[i]);
        return;
      }
      if (Array.isArray(node['@graph'])) scanNode(node['@graph']);
      const type = String(node['@type'] || '').toLowerCase();
      const isArticleLike = !type || /(article|blogposting|newsarticle|webpage|techarticle|report|scholarlyarticle)/i.test(type);
      if (!isArticleLike) return;
      if (!out.title && (node.headline || node.name)) {
        out.title = cleanText(node.headline || node.name);
      }
      if (!out.author && node.author) {
        if (typeof node.author === 'string') out.author = cleanText(node.author);
        else if (Array.isArray(node.author)) {
          out.author = node.author.map(function (a) { return cleanText(typeof a === 'string' ? a : (a && a.name)); }).filter(Boolean).join(', ');
        } else if (node.author.name) {
          out.author = cleanText(node.author.name);
        }
      }
      if (!out.publishedAt && (node.datePublished || node.dateCreated || node.dateModified)) {
        out.publishedAt = cleanText(node.datePublished || node.dateCreated || node.dateModified);
      }
      if (!out.siteName && node.publisher && node.publisher.name) {
        out.siteName = cleanText(node.publisher.name);
      }
      if (!out.description && node.description) {
        out.description = cleanText(node.description);
      }
    }
    for (let i = 0; i < scripts.length; i++) {
      const txt = scripts[i].textContent || '';
      if (!txt.trim()) continue;
      try { scanNode(JSON.parse(txt)); } catch (e) {}
    }
    return out;
  }

  function normalizeDateString(raw) {
    const s = cleanText(raw);
    if (!s) return '';
    const iso = /^(\d{4}-\d{2}-\d{2})/.exec(s);
    if (iso) return iso[1];
    try {
      const d = new Date(s);
      if (!isNaN(d.getTime()) && d.getFullYear() > 1990 && d.getFullYear() < 2100) {
        return d.toISOString().slice(0, 10);
      }
    } catch (e) {}
    return s.slice(0, 32);
  }

  function firstCleanText(sels, maxLen) {
    for (let i = 0; i < sels.length; i++) {
      let el = null;
      try { el = document.querySelector(sels[i]); } catch (e) {}
      if (!el) continue;
      const t = cleanText(el.getAttribute('datetime') || el.textContent || '');
      if (t && (!maxLen || t.length <= maxLen)) return t;
    }
    return '';
  }

  function extractArticleMeta() {
    const ld = parseJsonLdArticle();
    const canonicalEl = document.querySelector('link[rel="canonical"]');
    const sourceUrl = (canonicalEl && canonicalEl.href && /^https?:/i.test(canonicalEl.href))
      ? canonicalEl.href
      : location.href;

    const h1Text = firstCleanText(['article h1', 'main h1', '[role="main"] h1', '.post-title', '.article-title', 'h1'], 180);
    const title = (
      h1Text ||
      metaContent('meta[property="og:title"]') ||
      ld.title ||
      cleanText(document.title) ||
      location.hostname ||
      'Article'
    ).slice(0, 140);

    const author = (
      metaContent('meta[name="author"]') ||
      metaContent('meta[property="article:author"]') ||
      metaContent('meta[name="twitter:creator"]') ||
      ld.author ||
      firstCleanText(['[rel="author"]', '[itemprop="author"] [itemprop="name"]', '[itemprop="author"]', '.author-name', '.post-author', '.article-author', '.byline a', '.byline'], 80)
    ).slice(0, 80);

    const rawDate = (
      metaContent('meta[property="article:published_time"]') ||
      metaContent('meta[name="publishdate"]') ||
      metaContent('meta[name="pubdate"]') ||
      metaContent('meta[name="date"]') ||
      ld.publishedAt ||
      firstCleanText(['article time[datetime]', 'main time[datetime]', 'time[datetime]', '[itemprop="datePublished"]'], 48)
    );
    const publishedAt = normalizeDateString(rawDate);

    const siteName = (
      metaContent('meta[property="og:site_name"]') ||
      ld.siteName ||
      String(location.hostname || '').replace(/^www\./i, '')
    ).slice(0, 64);

    const description = (
      metaContent('meta[property="og:description"]') ||
      metaContent('meta[name="description"]') ||
      ld.description
    ).slice(0, 300);

    return {
      title: title,
      sourceUrl: sourceUrl,
      author: author,
      publishedAt: publishedAt,
      siteName: siteName,
      description: description
    };
  }

  function isElementVisible(el) {
    if (!el || el.nodeType !== 1) return false;
    if (el.hidden || el.getAttribute('aria-hidden') === 'true') return false;
    try {
      const cs = getComputedStyle(el);
      if (cs && (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0')) return false;
    } catch (e) {}
    return true;
  }

  function scoreCandidate(el) {
    if (!isElementVisible(el)) return -1;
    const tag = (el.tagName || '').toUpperCase();
    const clsId = String(el.className || '') + ' ' + String(el.id || '');
    if (NEGATIVE_CLASS_RE.test(clsId) && !POSITIVE_CLASS_RE.test(clsId) && tag !== 'ARTICLE' && tag !== 'MAIN') {
      return -1;
    }
    const text = cleanText(el.innerText || el.textContent || '');
    const textLen = text.length;
    if (textLen < 120) return -1;

    const ps = el.querySelectorAll('p, li, blockquote');
    let paraLen = 0;
    for (let i = 0; i < ps.length; i++) {
      const t = cleanText(ps[i].textContent || '');
      if (t.length >= 20) paraLen += t.length;
    }
    const pres = el.querySelectorAll('pre').length;
    const links = el.querySelectorAll('a');
    let linkLen = 0;
    for (let i = 0; i < links.length; i++) {
      linkLen += cleanText(links[i].textContent || '').length;
    }
    const linkDensity = Math.min(0.9, linkLen / Math.max(1, textLen));
    const punctMatches = text.match(/[,.;:!?，。；：！？]/g);
    const punctCount = punctMatches ? punctMatches.length : 0;

    let score = (paraLen * 1.15 + textLen * 0.25 + punctCount * 10 + pres * 160) * (1 - linkDensity * 0.85);
    if (tag === 'ARTICLE') score *= 1.45;
    else if (tag === 'MAIN' || el.getAttribute('role') === 'main') score *= 1.25;
    if (POSITIVE_CLASS_RE.test(clsId)) score *= 1.3;
    if (el.getAttribute('itemprop') === 'articleBody') score *= 1.5;
    return score;
  }

  function findMainContentNode() {
    const prioritySel = [
      '[itemprop="articleBody"]',
      '.markdown-body',
      '.rich_media_content',
      '.Post-RichText',
      'article',
      '[role="main"] article',
      'main',
      '[role="main"]',
      '.article-content',
      '.post-content',
      '.entry-content',
      '.prose'
    ].join(', ');

    const seen = new Set();
    let bestNode = null;
    let bestScore = 0;

    function testNode(el) {
      if (!el || seen.has(el)) return;
      seen.add(el);
      const sc = scoreCandidate(el);
      if (sc > bestScore) {
        bestScore = sc;
        bestNode = el;
      }
    }

    try {
      const pri = document.querySelectorAll(prioritySel);
      for (let i = 0; i < pri.length; i++) testNode(pri[i]);
    } catch (e) {}

    // If priority semantic containers had low score, scan structural sections/divs
    if (bestScore < 600 && document.body) {
      const blocks = document.body.querySelectorAll('section, div');
      const cap = Math.min(blocks.length, 400);
      for (let i = 0; i < cap; i++) testNode(blocks[i]);
    }

    return bestNode || document.body || document.documentElement;
  }

  function pruneCloneNoise(root) {
    if (!root || !root.querySelectorAll) return;
    const bad = root.querySelectorAll(REMOVE_NOISE_SEL);
    for (let i = 0; i < bad.length; i++) {
      if (bad[i].parentNode) bad[i].parentNode.removeChild(bad[i]);
    }
    const candidates = root.querySelectorAll('div, section, ul, p, span');
    for (let i = 0; i < candidates.length; i++) {
      const el = candidates[i];
      if (!el.parentNode) continue;
      const clsId = String(el.className || '') + ' ' + String(el.id || '');
      if (!clsId.trim()) continue;
      if (NEGATIVE_CLASS_RE.test(clsId) && !POSITIVE_CLASS_RE.test(clsId)) {
        const len = cleanText(el.textContent || '').length;
        // Avoid accidentally removing a huge wrapper that happens to contain a word like "header"
        if (len < 1200) {
          el.parentNode.removeChild(el);
        }
      }
    }
  }

  function detectCodeLang(preEl, codeEl) {
    const nodes = [codeEl, preEl, preEl && preEl.parentElement];
    for (let i = 0; i < nodes.length; i++) {
      const n = nodes[i];
      if (!n || !n.getAttribute) continue;
      const dl = n.getAttribute('data-lang') || n.getAttribute('data-language') || '';
      if (dl && /^[a-z0-9_+#.-]{1,24}$/i.test(dl.trim())) return dl.trim().toLowerCase();
      const cls = String(n.className || '');
      const m = /\b(?:language|lang|brush)[:\-]([a-z0-9_+#.-]+)\b/i.exec(cls);
      if (m && m[1]) return m[1].toLowerCase();
    }
    return '';
  }

  function escapeTableCell(s) {
    return cleanText(s).replace(/\|/g, '\\|');
  }

  function serializeTable(tableEl) {
    const rows = [];
    const trs = tableEl.querySelectorAll('tr');
    for (let i = 0; i < trs.length; i++) {
      const cells = trs[i].querySelectorAll('th, td');
      if (!cells.length) continue;
      const row = [];
      for (let j = 0; j < cells.length; j++) {
        row.push(escapeTableCell(cells[j].textContent || ''));
      }
      rows.push(row);
    }
    if (!rows.length) return '';
    const colCount = rows.reduce(function (mx, r) { return Math.max(mx, r.length); }, 0);
    if (!colCount) return '';
    function padRow(r) {
      const copy = r.slice();
      while (copy.length < colCount) copy.push('');
      return '| ' + copy.join(' | ') + ' |';
    }
    const lines = [
      padRow(rows[0]),
      '| ' + new Array(colCount).fill('---').join(' | ') + ' |'
    ];
    for (let i = 1; i < rows.length; i++) lines.push(padRow(rows[i]));
    return '\n\n' + lines.join('\n') + '\n\n';
  }

  function normalizeInlineText(str) {
    return String(str || '').replace(/[\u200b-\u200d\ufeff]/g, '').replace(/\s+/g, ' ');
  }

  function renderChildren(node, ctx) {
    let out = '';
    const kids = node.childNodes || [];
    for (let i = 0; i < kids.length; i++) {
      out += nodeToMarkdown(kids[i], ctx);
    }
    return out;
  }

  function nodeToMarkdown(node, ctx) {
    if (!node) return '';
    if (node.nodeType === 3) {
      return ctx.inPre ? String(node.nodeValue || '') : normalizeInlineText(node.nodeValue || '');
    }
    if (node.nodeType !== 1) return '';

    const tag = (node.tagName || '').toUpperCase();
    if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'SVG' || tag === 'BUTTON' || tag === 'NAV' || tag === 'FOOTER') {
      return '';
    }

    if (tag === 'BR') return ctx.inPre ? '\n' : '  \n';
    if (tag === 'HR') return '\n\n---\n\n';

    if (/^H[1-6]$/.test(tag)) {
      const level = parseInt(tag.charAt(1), 10);
      const txt = cleanText(renderChildren(node, ctx));
      if (!txt) return '';
      // Avoid duplicating article H1 title right below our Markdown header
      if (level === 1 && !ctx.sawBody && ctx.articleTitle && txt.toLowerCase() === ctx.articleTitle.toLowerCase()) {
        return '';
      }
      ctx.sawBody = true;
      return '\n\n' + new Array(level + 1).join('#') + ' ' + txt + '\n\n';
    }

    if (tag === 'PRE') {
      const codeEl = node.querySelector('code');
      const lang = detectCodeLang(node, codeEl);
      let code = String((codeEl || node).textContent || '').replace(/\r\n/g, '\n');
      code = code.replace(/^\n+/, '').replace(/\n+$/, '');
      if (!code.trim()) return '';
      ctx.sawBody = true;
      const fence = code.indexOf('```') >= 0 ? '````' : '```';
      return '\n\n' + fence + lang + '\n' + code + '\n' + fence + '\n\n';
    }

    if (tag === 'CODE') {
      if (ctx.inPre) return String(node.textContent || '');
      const raw = cleanText(node.textContent || '');
      if (!raw) return '';
      const delim = raw.indexOf('`') >= 0 ? '``' : '`';
      const pad = raw.indexOf('`') >= 0 ? ' ' : '';
      return delim + pad + raw + pad + delim;
    }

    if (tag === 'BLOCKQUOTE') {
      const inner = renderChildren(node, ctx).trim();
      if (!inner) return '';
      ctx.sawBody = true;
      const quoted = inner.split('\n').map(function (line) {
        return line.trim() ? ('> ' + line) : '>';
      }).join('\n');
      return '\n\n' + quoted + '\n\n';
    }

    if (tag === 'UL' || tag === 'OL') {
      const isOrd = tag === 'OL';
      const nextCtx = Object.assign({}, ctx, { listDepth: (ctx.listDepth || 0) + 1 });
      const indent = new Array(Math.max(0, (ctx.listDepth || 0))).join('  ');
      const items = [];
      let idx = parseInt(node.getAttribute('start') || '1', 10) || 1;
      const kids = node.children || [];
      for (let i = 0; i < kids.length; i++) {
        if ((kids[i].tagName || '').toUpperCase() !== 'LI') continue;
        const body = renderChildren(kids[i], nextCtx).trim();
        if (!body) continue;
        const bullet = isOrd ? (idx++ + '. ') : '- ';
        const lines = body.split('\n');
        const first = indent + bullet + lines[0];
        const rest = lines.slice(1).map(function (ln) {
          return ln.trim() ? (indent + '  ' + ln) : '';
        });
        items.push([first].concat(rest).join('\n'));
      }
      if (!items.length) return '';
      ctx.sawBody = true;
      return (ctx.listDepth ? '\n' : '\n\n') + items.join('\n') + (ctx.listDepth ? '' : '\n\n');
    }

    if (tag === 'LI') {
      return renderChildren(node, ctx);
    }

    if (tag === 'TABLE') {
      const md = serializeTable(node);
      if (md) ctx.sawBody = true;
      return md;
    }

    if (tag === 'IMG') {
      const rawSrc = (T.imageUrlOf && T.imageUrlOf(node)) || node.getAttribute('src') || '';
      const src = resolveAbs(rawSrc);
      if (!src) return '';
      const aw = parseInt(node.getAttribute('width') || '0', 10);
      const ah = parseInt(node.getAttribute('height') || '0', 10);
      if ((aw > 0 && aw < 24) || (ah > 0 && ah < 24)) return '';
      const alt = cleanText(node.getAttribute('alt') || node.getAttribute('title') || '').replace(/[\[\]]/g, '');
      ctx.sawBody = true;
      return '\n\n![' + alt + '](' + src + ')\n\n';
    }

    if (tag === 'FIGURE') {
      const inner = renderChildren(node, ctx).trim();
      if (!inner) return '';
      ctx.sawBody = true;
      return '\n\n' + inner + '\n\n';
    }

    if (tag === 'FIGCAPTION') {
      const cap = cleanText(renderChildren(node, ctx));
      return cap ? ('\n*' + cap + '*\n') : '';
    }

    if (tag === 'A') {
      const href = resolveAbs(node.getAttribute('href') || '');
      const inner = cleanText(renderChildren(node, ctx));
      if (!inner) return '';
      if (!href) return inner;
      if (inner === href) return '<' + href + '>';
      return '[' + inner.replace(/\[/g, '\\[').replace(/\]/g, '\\]') + '](' + href + ')';
    }

    if (tag === 'STRONG' || tag === 'B') {
      const inner = cleanText(renderChildren(node, ctx));
      return inner ? ('**' + inner + '**') : '';
    }

    if (tag === 'EM' || tag === 'I') {
      const inner = cleanText(renderChildren(node, ctx));
      return inner ? ('*' + inner + '*') : '';
    }

    if (tag === 'DEL' || tag === 'S' || tag === 'STRIKE') {
      const inner = cleanText(renderChildren(node, ctx));
      return inner ? ('~~' + inner + '~~') : '';
    }

    if (tag === 'P') {
      const inner = renderChildren(node, ctx).trim();
      if (!inner) return '';
      ctx.sawBody = true;
      return '\n\n' + inner + '\n\n';
    }

    const isBlock = /^(DIV|SECTION|ARTICLE|MAIN|HEADER|DETAILS|SUMMARY|DL|DT|DD)$/.test(tag);
    const out = renderChildren(node, ctx);
    if (isBlock && out.trim()) {
      ctx.sawBody = true;
      return '\n\n' + out.trim() + '\n\n';
    }
    return out;
  }

  function cleanMarkdownSpacing(raw) {
    const lines = String(raw || '').replace(/\r\n/g, '\n').split('\n');
    const out = [];
    let inFence = false;
    let blankRun = 0;
    for (let i = 0; i < lines.length; i++) {
      const ln = lines[i];
      if (/^\s*`{3,}/.test(ln)) {
        inFence = !inFence;
        blankRun = 0;
        out.push(ln.replace(/\s+$/, ''));
        continue;
      }
      if (inFence) {
        out.push(ln);
        continue;
      }
      const trimmed = ln.replace(/[ \t]+$/g, '');
      if (!trimmed.trim()) {
        blankRun++;
        if (blankRun <= 1 && out.length > 0) out.push('');
      } else {
        blankRun = 0;
        out.push(trimmed);
      }
    }
    return out.join('\n').trim();
  }

  function countWords(text) {
    const s = String(text || '');
    const cjk = (s.match(/[\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af]/g) || []).length;
    const latin = (s.replace(/[\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af]/g, ' ').match(/[A-Za-z0-9_]+/g) || []).length;
    return cjk + latin;
  }

  function truncateUtf8(str, maxBytes) {
    const enc = new TextEncoder();
    if (enc.encode(str).length <= maxBytes) return { text: str, truncated: false };
    let lo = 0;
    let hi = str.length;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (enc.encode(str.slice(0, mid)).length <= maxBytes - 64) lo = mid;
      else hi = mid - 1;
    }
    return { text: str.slice(0, lo).trimEnd() + '\n\n---\n*[Truncated at 450 KiB limit]*', truncated: true };
  }

  T.extractReaderMarkdown = function (opts) {
    opts = opts || {};
    const meta = extractArticleMeta();
    const rootNode = opts.root || findMainContentNode();
    if (!rootNode) {
      return { ok: false, error: T.t('errReaderEmpty', 'Unable to extract readable article content from this page') };
    }

    const clone = rootNode.cloneNode(true);
    pruneCloneNoise(clone);
    const ctx = { inPre: false, listDepth: 0, sawBody: false, articleTitle: meta.title };
    let bodyMd = cleanMarkdownSpacing(nodeToMarkdown(clone, ctx));

    if (!bodyMd || bodyMd.length < 24) {
      const fallbackText = cleanMarkdownSpacing(String((document.body && document.body.innerText) || ''));
      if (!fallbackText) {
        return { ok: false, error: T.t('errReaderEmpty', 'Unable to extract readable article content from this page') };
      }
      bodyMd = fallbackText;
    }

    const clippedAt = new Date().toISOString();
    const headerLines = ['# ' + meta.title, ''];
    headerLines.push('> **Source**: ' + meta.sourceUrl);
    if (meta.author) headerLines.push('> **Author**: ' + meta.author);
    if (meta.publishedAt) headerLines.push('> **Published**: ' + meta.publishedAt);
    if (meta.siteName) headerLines.push('> **Site**: ' + meta.siteName);
    headerLines.push('> **Clipped**: ' + clippedAt.slice(0, 16).replace('T', ' ') + ' UTC');
    headerLines.push('', '---', '');

    const combined = headerLines.join('\n') + bodyMd;
    const capped = truncateUtf8(combined, MAX_MARKDOWN_BYTES);
    const wordCount = countWords(bodyMd);
    const previewPlain = cleanText(bodyMd.replace(/```[\s\S]*?```/g, ' [code] ').replace(/!\[[^\]]*\]\([^)]*\)/g, '').replace(/[#>*_`~]/g, ' '));

    return {
      ok: true,
      title: meta.title,
      sourceUrl: meta.sourceUrl,
      author: meta.author,
      publishedAt: meta.publishedAt,
      siteName: meta.siteName,
      description: meta.description,
      markdown: capped.text,
      truncated: capped.truncated,
      wordCount: wordCount,
      clippedAt: clippedAt,
      previewText: (previewPlain || meta.description || meta.sourceUrl).slice(0, 260)
    };
  };

  T.collectReaderMarkdown = async function (opts) {
    opts = opts || {};
    const tr = T.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };
    if (!T.enabled) return { ok: false, off: true, error: tr('errCollectorDisabled', 'Collector is turned off') };
    try {
      const doc = T.extractReaderMarkdown(opts);
      if (!doc || !doc.ok || !doc.markdown) {
        const err = (doc && doc.error) || tr('errReaderEmpty', 'Unable to extract readable article content from this page');
        if (T.toast) T.toast(err);
        return { ok: false, error: err };
      }

      // Optional above-the-fold screenshot preview (<= 4 MiB server cap)
      let previewBase64 = '';
      try {
        const cap = await T.send({ type: 'captureVisibleRaw' });
        if (cap && cap.ok && cap.dataUrl) previewBase64 = cap.dataUrl;
      } catch (e) {}

      const annotationParts = [];
      if (doc.author) annotationParts.push('Author: ' + doc.author);
      if (doc.publishedAt) annotationParts.push('Published: ' + doc.publishedAt);
      if (doc.siteName) annotationParts.push('Site: ' + doc.siteName);
      annotationParts.push('Words: ' + doc.wordCount);

      const r = await T.send({
        type: 'collectReaderMarkdown',
        title: doc.title,
        pageUrl: doc.sourceUrl,
        url: doc.sourceUrl,
        bodyText: doc.markdown,
        bodyJson: {
          mode: 'reader_markdown',
          title: doc.title,
          sourceUrl: doc.sourceUrl,
          author: doc.author,
          publishedAt: doc.publishedAt,
          siteName: doc.siteName,
          wordCount: doc.wordCount,
          truncated: doc.truncated,
          clippedAt: doc.clippedAt
        },
        previewText: doc.previewText,
        previewDataBase64: previewBase64,
        annotation: annotationParts.join(' · '),
        codeLang: 'markdown',
        folderId: opts.folderId !== undefined ? opts.folderId : undefined,
        tags: Array.isArray(opts.tags) ? opts.tags : undefined
      });

      if (r && r.ok) {
        if (T.toast) T.toast(tr('toastReaderSaved', 'Saved clean Markdown ($1 words)', [doc.wordCount]));
      } else if (r && r.queued) {
        if (T.toast) T.toast(r.error);
      } else if (r && r.error) {
        if (T.toast) T.toast(tr('toastReaderFailed', 'Reader Markdown failed: $1', [r.error]));
      }
      return r || { ok: false, error: tr('errReaderSendFailed', 'Failed to send Reader Markdown') };
    } catch (e) {
      const msg = String((e && e.message) || e);
      if (T.toast) T.toast(tr('toastReaderFailed', 'Reader Markdown failed: $1', [msg]));
      return { ok: false, error: msg };
    }
  };

  // ---------------- W3C Web Annotation Data Model (oa: JSON-LD) ----------------

  function buildStableCssSelector(el) {
    if (!el || el.nodeType !== 1) return '';
    const parts = [];
    let cur = el;
    let depth = 0;
    while (cur && cur.nodeType === 1 && depth < 6) {
      const tag = (cur.tagName || '').toLowerCase();
      if (!tag || tag === 'html') break;
      if (cur.id && /^[A-Za-z_][A-Za-z0-9_-]{0,48}$/.test(cur.id)) {
        parts.unshift(tag + '#' + cur.id);
        break;
      }
      let idx = 1;
      let sib = cur.previousElementSibling;
      while (sib) {
        if ((sib.tagName || '').toLowerCase() === tag) idx++;
        sib = sib.previousElementSibling;
      }
      parts.unshift(tag + (idx > 1 ? (':nth-of-type(' + idx + ')') : ''));
      cur = cur.parentElement;
      depth++;
    }
    return parts.join(' > ');
  }

  function extractTextQuoteContext(selection) {
    if (!selection || selection.rangeCount === 0) {
      return { exact: '', prefix: '', suffix: '', cssSelector: '' };
    }
    const exact = String(selection.toString() || '').trim();
    if (!exact) return { exact: '', prefix: '', suffix: '', cssSelector: '' };

    let prefix = '';
    let suffix = '';
    let cssSelector = '';
    try {
      const range = selection.getRangeAt(0);
      const container = range.commonAncestorContainer;
      const anchorEl = container.nodeType === 1 ? container : container.parentElement;
      cssSelector = buildStableCssSelector(anchorEl);
      const blockText = String((anchorEl && (anchorEl.innerText || anchorEl.textContent)) || '');
      const pos = blockText.indexOf(exact);
      if (pos >= 0) {
        prefix = cleanText(blockText.slice(Math.max(0, pos - 48), pos));
        suffix = cleanText(blockText.slice(pos + exact.length, pos + exact.length + 48));
      }
    } catch (e) {}
    return { exact: exact, prefix: prefix, suffix: suffix, cssSelector: cssSelector };
  }

  T.extractWebAnnotation = function (opts) {
    opts = opts || {};
    const meta = extractArticleMeta();
    const sel = typeof window.getSelection === 'function' ? window.getSelection() : null;
    const quoteCtx = extractTextQuoteContext(sel);
    let exact = quoteCtx.exact || cleanText(opts.selectionText || '');
    let motivation = 'highlighting';

    if (!exact) {
      const doc = T.extractReaderMarkdown(opts);
      exact = (doc && doc.ok && doc.previewText) ? doc.previewText : (meta.description || meta.title);
      motivation = 'bookmarking';
    }
    if (!exact) {
      return { ok: false, error: T.t('errAnnotationEmpty', 'Select text or open an article page to create a Web Annotation') };
    }

    const created = new Date().toISOString();
    const selectors = [
      {
        type: 'TextQuoteSelector',
        exact: exact.slice(0, 4000),
        prefix: quoteCtx.prefix,
        suffix: quoteCtx.suffix
      }
    ];
    if (quoteCtx.cssSelector) {
      selectors.push({
        type: 'CssSelector',
        value: quoteCtx.cssSelector
      });
    }

    const annotationJsonLd = {
      '@context': 'http://www.w3.org/ns/anno.jsonld',
      type: 'Annotation',
      motivation: motivation,
      created: created,
      body: {
        type: 'TextualBody',
        value: exact.slice(0, 8000),
        format: 'text/markdown',
        purpose: motivation
      },
      target: {
        source: meta.sourceUrl,
        title: meta.title,
        selector: selectors
      }
    };

    const quoteLines = exact.split(/\r?\n/).map(function (ln) { return '> ' + ln; }).join('\n');
    const mdLines = [
      '# ' + meta.title,
      '',
      quoteLines,
      '',
      '- **Source**: ' + meta.sourceUrl,
      '- **Standard**: W3C Web Annotation (`oa:Annotation`)'
    ];
    if (meta.author) mdLines.push('- **Author**: ' + meta.author);
    if (quoteCtx.cssSelector) mdLines.push('- **Selector**: `' + quoteCtx.cssSelector + '`');
    mdLines.push('- **Captured**: ' + created.slice(0, 16).replace('T', ' ') + ' UTC');

    return {
      ok: true,
      title: (exact.slice(0, 56).replace(/\s+/g, ' ') + (exact.length > 56 ? '…' : '')) || meta.title,
      sourceUrl: meta.sourceUrl,
      pageTitle: meta.title,
      markdown: mdLines.join('\n'),
      previewText: exact.replace(/\s+/g, ' ').slice(0, 240),
      annotationJsonLd: annotationJsonLd
    };
  };

  T.collectWebAnnotation = async function (opts) {
    opts = opts || {};
    const tr = T.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };
    if (!T.enabled) return { ok: false, off: true, error: tr('errCollectorDisabled', 'Collector is turned off') };
    try {
      const anno = T.extractWebAnnotation(opts);
      if (!anno || !anno.ok) {
        const err = (anno && anno.error) || tr('errAnnotationEmpty', 'Select text or open an article page to create a Web Annotation');
        if (T.toast) T.toast(err);
        return { ok: false, error: err };
      }

      const r = await T.send({
        type: 'collectWebAnnotation',
        title: anno.title,
        pageUrl: anno.sourceUrl,
        url: anno.sourceUrl,
        bodyText: anno.markdown,
        bodyJson: anno.annotationJsonLd,
        previewText: anno.previewText,
        annotation: 'W3C Web Annotation · ' + anno.pageTitle,
        codeLang: 'markdown',
        folderId: opts.folderId !== undefined ? opts.folderId : undefined,
        tags: Array.isArray(opts.tags) ? opts.tags : undefined
      });

      if (r && r.ok) {
        const msg = r.canonicalUri
          ? tr('toastAnnotationSavedUri', 'Saved W3C Web Annotation · Canonical URI ready')
          : tr('toastAnnotationSaved', 'Saved W3C Web Annotation to Trove');
        if (T.toast) T.toast(msg);
      } else if (r && r.queued) {
        if (T.toast) T.toast(r.error);
      } else if (r && r.error) {
        if (T.toast) T.toast(tr('toastAnnotationFailed', 'Web Annotation failed: $1', [r.error]));
      }
      return r || { ok: false, error: tr('errAnnotationNoResponse', 'No response from Web Annotation') };
    } catch (e) {
      const msg = String((e && e.message) || e);
      if (T.toast) T.toast(tr('toastAnnotationFailed', 'Web Annotation failed: $1', [msg]));
      return { ok: false, error: msg };
    }
  };
})();
