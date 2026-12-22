// Tests web/bitnet_worker.js and web/bitnet_glue.js without a browser.
// Run: node --test test/web_js/
import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import vm from 'node:vm';

const root = new URL('../../web/', import.meta.url);
const source = (f) => readFileSync(new URL(f, root), 'utf8');
const sha = (b) => createHash('sha256').update(b).digest('hex');

// The worker in a sandbox with an in-memory FS, network and Cache API.
function startWorker({ file, quota = Infinity, stored = new Map(), chunk = 65537 }) {
  const messages = [];
  const fs = new Map();
  const net = { fetches: 0 };
  const FS = {
    mkdir() {},
    stat(p) { if (!fs.has(p)) throw new Error('ENOENT'); return { size: fs.get(p).length }; },
    open(p) { fs.set(p, Buffer.alloc(0)); return { p }; },
    write(s, data, off, len, pos) {
      assert.equal(pos, fs.get(s.p).length);
      fs.set(s.p, Buffer.concat([fs.get(s.p), Buffer.from(data.subarray(off, off + len))]));
    },
    close() {},
    unlink(p) { fs.delete(p); },
  };
  const body = (buf) => {
    let pos = 0;
    return new ReadableStream({
      pull(c) {
        if (pos >= buf.length) return c.close();
        c.enqueue(new Uint8Array(buf.subarray(pos, pos += chunk)));
      },
    });
  };
  const cache = {
    async match(u) { return stored.has(u) ? new Response(body(stored.get(u))) : undefined; },
    async put(u, r) {
      const parts = [];
      let n = 0;
      const reader = r.body.getReader();
      for (;;) {
        const { done, value } = await reader.read(); // throws if aborted
        if (done) break;
        n += value.length;
        if (n > quota) { await reader.cancel(); throw new Error('QuotaExceededError'); }
        parts.push(Buffer.from(value));
      }
      stored.set(u, Buffer.concat(parts));
    },
    async delete(u) { return stored.delete(u); },
  };
  const ctx = {
    importScripts() {}, console: { warn() {}, error() {}, log() {} },
    createBitNetModule: async () => ({ FS }),
    postMessage: (m) => messages.push(m),
    fetch: async () => { net.fetches++; return new Response(body(file)); },
    caches: { open: async () => cache },
    Response, ReadableStream, Uint8Array, Int32Array, DataView, Math, Promise,
  };
  ctx.self = ctx;
  vm.runInNewContext(source('bitnet_worker.js'), ctx);
  return {
    messages, fs, net, stored,
    async provision(args) {
      await new Promise(setImmediate); // module ready
      await ctx.onmessage({ data: { op: 'provision', id: 1, url: 'u', fsPath: '/models/m', ...args } });
      return messages.find((m) => m.id === 1);
    },
  };
}

test('downloads once, checks, stores, and reports progress', async () => {
  const file = randomBytes(5_000_003);
  const w = startWorker({ file });
  const r = await w.provision({ sizeBytes: file.length, sha256: sha(file) });
  assert.equal(r.type, 'result', r.error);
  assert.ok(w.fs.get('/models/m').equals(file));
  assert.ok(w.stored.get('u').equals(file));
  assert.equal(w.net.fetches, 1);
  const progress = w.messages.filter((m) => m.type === 'progress').map((m) => m.frac);
  assert.ok(progress.length > 20, `only ${progress.length} progress messages`);
  assert.deepEqual(progress, [...progress].sort((a, b) => a - b));
  assert.equal(progress.at(-1), 1);

  // The next visit reads the stored copy.
  const again = startWorker({ file: Buffer.alloc(0), stored: w.stored });
  assert.equal((await again.provision({ sizeBytes: file.length, sha256: sha(file) })).type, 'result');
  assert.equal(again.net.fetches, 0);
  assert.ok(again.fs.get('/models/m').equals(file));
});

test('no room to store: still loads, from the same single download', async () => {
  const file = randomBytes(3_000_000);
  const w = startWorker({ file, quota: 1_000_000 });
  const r = await w.provision({ sizeBytes: file.length, sha256: sha(file) });
  assert.equal(r.type, 'result', r.error);
  assert.equal(w.net.fetches, 1);
  assert.equal(w.stored.size, 0);
  assert.ok(w.fs.get('/models/m').equals(file));
});

test('a wrong or cut-off file is refused and not kept', async () => {
  const file = randomBytes(300_000);
  for (const args of [
    { sizeBytes: file.length, sha256: sha(randomBytes(8)) },
    { sizeBytes: file.length + 1, sha256: sha(file) },
  ]) {
    const w = startWorker({ file });
    const r = await w.provision(args);
    assert.equal(r.type, 'error');
    assert.match(r.error, /SHA-256 mismatch|incomplete/);
    assert.equal(w.stored.size, 0);
    assert.equal(w.fs.size, 0);
  }
});

test('the hash matches node:crypto for every block boundary', async () => {
  for (const n of [1, 55, 56, 63, 64, 65, 119, 120, 128, 1000]) {
    const file = randomBytes(n);
    const w = startWorker({ file, chunk: 7 });
    const r = await w.provision({ sizeBytes: n, sha256: sha(file) });
    assert.equal(r.type, 'result', `${n} bytes: ${r.error}`);
  }
});

function startGlue() {
  let worker;
  const ctx = {
    console: { log() {}, error() {} }, Map, Promise, Error,
    Worker: class { constructor() { worker = this; this.sent = []; } postMessage(m) { this.sent.push(m); } },
  };
  ctx.window = ctx;
  vm.runInNewContext(source('bitnet_glue.js'), ctx);
  return { ctx, worker };
}

test('glue: a worker that cannot start rejects instead of hanging', async () => {
  for (const kill of [
    (w) => w.onerror({}), // bitnet_worker.js missing
    (w) => w.onmessage({ data: { type: 'fatal', error: 'no wasm' } }),
  ]) {
    const { ctx, worker } = startGlue();
    kill(worker);
    await assert.rejects(ctx.BitNetWasmReady);
  }
});

test('glue: calls in flight reject when the worker dies', async () => {
  const { ctx, worker } = startGlue();
  worker.onmessage({ data: { type: 'ready' } });
  const api = await ctx.BitNetWasmReady;
  const call = api.bn_next_token(1);
  worker.onerror({ message: 'out of memory' });
  await assert.rejects(call, /out of memory/);
  await assert.rejects(api.bn_next_token(1), /out of memory/);
});
