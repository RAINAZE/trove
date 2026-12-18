import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { buildCanonicalAssetUri, clipTextViaTrove, collectUrlViaTrove, searchTroveAssets } from '../integrations/raycast/src/lib/trove.ts';

test('Raycast builds canonical asset links shared with the collector and native app', () => {
  const samples = JSON.parse(readFileSync(new URL('./fixtures/canonical-uri.json', import.meta.url), 'utf8'));
  for (const sample of samples) assert.equal(buildCanonicalAssetUri(sample), sample.uri, sample.id);
});

test('Raycast invokes the privacy-safe CLI for keyword and semantic search', async t => {
  const stateDir = mkdtempSync(join(tmpdir(), 'trove-raycast-'));
  t.after(() => rmSync(stateDir, { recursive: true, force: true }));
  const troveCliPath = join(stateDir, 'trove');
  writeFileSync(troveCliPath, [
    '#!/bin/sh',
    'printf "%s\\n" "$TROVE_PRIVACY_SAFE" "$@" > "$TROVE_STATE_DIR/args"',
    "echo '{\"items\":[]}'",
  ].join('\n'), { mode: 0o700 });

  for (const mode of ['keyword', 'semantic']) {
    const query = 'winter blue';
    await searchTroveAssets({ query, mode, prefs: { stateDir, troveCliPath } });
    const [privacy, option, command, ...args] = readFileSync(join(stateDir, 'args'), 'utf8').trim().split('\n');
    assert.equal(privacy, '1');
    assert.equal(option, '--privacy-safe');
    assert.equal(command, mode === 'keyword' ? 'search' : 'semantic');
    if (mode === 'keyword') assert.ok(args.includes('--q'));
    assert.equal(mode === 'keyword' ? args[args.indexOf('--q') + 1] : args[0], query);
    assert.ok(args.includes('--json'));
  }
});

test('Raycast only confirms a saved text clip when a real asset ID is returned', async t => {
  const { createServer } = await import('node:http');
  const stateDir = mkdtempSync(join(tmpdir(), 'trove-raycast-clip-'));
  const requests = [];
  const server = createServer((req, res) => {
    let payload = '';
    req.on('data', chunk => { payload += chunk; });
    req.on('end', () => {
      requests.push([req.url, JSON.parse(payload)]);
      res.end(JSON.stringify({ status: 'success', data: requests.length === 1 ? { id: 'note-42' } : {} }));
    });
  });
  t.after(() => { server.close(); rmSync(stateDir, { recursive: true, force: true }); });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  writeFileSync(join(stateDir, 'ingest-runtime.json'), JSON.stringify({ port: server.address().port }));
  const options = { text: ' hello ', folderId: 'focus', tags: [' photo '], prefs: { stateDir } };
  assert.deepEqual(await clipTextViaTrove(options), { mode: 'loopback', id: 'note-42' });
  assert.deepEqual(requests[0], ['/api/collect/asset', {
    kind: 'markdown_note', title: 'hello', bodyText: 'hello', folderId: 'focus', tags: ['photo'],
  }]);
  await assert.rejects(clipTextViaTrove(options), /No asset ID/);
  await assert.rejects(clipTextViaTrove({ ...options, text: ' ' }), /empty/);
  assert.equal(requests.length, 2);
});

test('Raycast refuses to replay committed captures when only the refresh failed', async t => {
  const { createServer } = await import('node:http');
  const stateDir = mkdtempSync(join(tmpdir(), 'trove-raycast-committed-'));
  const requests = [];
  const server = createServer((req, res) => {
    requests.push(req.url);
    res.statusCode = 500;
    res.end(JSON.stringify({
      status: 'error', code: 'committed_refresh_failed', committed: true, refreshFailed: true,
      message: 'Saved. Refresh the library.',
    }));
  });
  t.after(() => { server.close(); rmSync(stateDir, { recursive: true, force: true }); });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  writeFileSync(join(stateDir, 'ingest-runtime.json'), JSON.stringify({ port: server.address().port }));
  const troveCliPath = join(stateDir, 'trove');
  writeFileSync(troveCliPath, '#!/bin/sh\necho \'{"ok":true}\'\n', { mode: 0o700 });
  const prefs = { stateDir, troveCliPath };
  const url = 'https://example.invalid/test.jpg';
  await assert.rejects(collectUrlViaTrove({ url, prefs, bookmark: true }), /Saved\. Refresh/);
  await assert.rejects(clipTextViaTrove({ text: 'note', prefs }), /Saved\. Refresh/);
  assert.deepEqual(requests, ['/api/collect/asset', '/api/collect/asset']);
});
