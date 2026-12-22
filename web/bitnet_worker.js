/**
 * bitnet_worker.js — runs the BitNet WASM module inside a Web Worker so model
 * loading and token generation never block the browser's main (UI) thread.
 * This mirrors the dedicated Dart isolate used by the native engine.
 *
 * Protocol (postMessage): the main thread (bitnet_glue.js) sends
 *   { op, id, ... } and this worker replies with
 *   { type: 'result', id, value } | { type: 'error', id, error }.
 * Download progress is pushed as { type: 'progress', frac }. When the module
 * has instantiated, the worker emits { type: 'ready' } once.
 *
 * A plain Web Worker (not a SharedArrayBuffer/pthread worker) needs no COOP/
 * COEP headers — the module is single-threaded.
 */
/* global importScripts, createBitNetModule, postMessage, caches, fetch */
'use strict';

// Defines createBitNetModule. If the file is missing this throws, which ends
// the worker; bitnet_glue.js reports it.
importScripts('bitnet_bridge.js');

var CACHE_NAME = 'bitnet-models-v1';
var Module = null;

createBitNetModule().then(function (m) {
  Module = m;
  postMessage({ type: 'ready' });
}).catch(function (e) {
  postMessage({ type: 'fatal', error: String(e) });
});

function mkdirTree(FS, dir) {
  var parts = dir.split('/').filter(Boolean);
  var path = '';
  for (var i = 0; i < parts.length; i++) {
    path += '/' + parts[i];
    try { FS.mkdir(path); } catch (e) { /* exists */ }
  }
}

// Streaming SHA-256 (crypto.subtle only takes a whole file in one buffer).
function Sha256() {
  this.h = new Int32Array([
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]);
  this.w = new Int32Array(64);
  this.tail = new Uint8Array(64); // bytes not yet hashed
  this.tailLength = 0;
  this.length = 0;
}

Sha256.K = (function () {
  // Fractional parts of the cube roots of the first 64 primes.
  var k = new Int32Array(64);
  for (var n = 2, i = 0; i < 64; n++) {
    var prime = true;
    for (var d = 2; d * d <= n; d++) if (n % d === 0) { prime = false; break; }
    if (prime) { var c = Math.cbrt(n); k[i++] = (c - Math.floor(c)) * 4294967296; }
  }
  return k;
})();

Sha256.prototype.blocks = function (data, from, to) {
  var K = Sha256.K, w = this.w, h = this.h;
  var h0 = h[0], h1 = h[1], h2 = h[2], h3 = h[3];
  var h4 = h[4], h5 = h[5], h6 = h[6], h7 = h[7];
  for (var p = from; p < to; p += 64) {
    var i, x, y;
    for (i = 0; i < 16; i++) {
      w[i] = (data[p + 4 * i] << 24) | (data[p + 4 * i + 1] << 16) |
             (data[p + 4 * i + 2] << 8) | data[p + 4 * i + 3];
    }
    for (; i < 64; i++) {
      x = w[i - 15]; y = w[i - 2];
      w[i] = (w[i - 16] + w[i - 7] +
        (((x >>> 7) | (x << 25)) ^ ((x >>> 18) | (x << 14)) ^ (x >>> 3)) +
        (((y >>> 17) | (y << 15)) ^ ((y >>> 19) | (y << 13)) ^ (y >>> 10))) | 0;
    }
    var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, hh = h7;
    for (i = 0; i < 64; i++) {
      var t1 = (hh + (((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7))) +
        ((e & f) ^ (~e & g)) + K[i] + w[i]) | 0;
      var t2 = ((((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10))) +
        ((a & b) ^ (a & c) ^ (b & c))) | 0;
      hh = g; g = f; f = e; e = (d + t1) | 0;
      d = c; c = b; b = a; a = (t1 + t2) | 0;
    }
    h0 = (h0 + a) | 0; h1 = (h1 + b) | 0; h2 = (h2 + c) | 0; h3 = (h3 + d) | 0;
    h4 = (h4 + e) | 0; h5 = (h5 + f) | 0; h6 = (h6 + g) | 0; h7 = (h7 + hh) | 0;
  }
  h[0] = h0; h[1] = h1; h[2] = h2; h[3] = h3;
  h[4] = h4; h[5] = h5; h[6] = h6; h[7] = h7;
};

Sha256.prototype.update = function (data) {
  this.length += data.length;
  var pos = 0;
  if (this.tailLength > 0) {
    pos = Math.min(64 - this.tailLength, data.length);
    this.tail.set(data.subarray(0, pos), this.tailLength);
    this.tailLength += pos;
    if (this.tailLength < 64) return;
    this.blocks(this.tail, 0, 64);
    this.tailLength = 0;
  }
  var end = pos + ((data.length - pos) & ~63);
  this.blocks(data, pos, end);
  this.tail.set(data.subarray(end), 0);
  this.tailLength = data.length - end;
};

Sha256.prototype.hex = function () {
  var end = new Uint8Array(this.tailLength < 56 ? 64 : 128);
  end.set(this.tail.subarray(0, this.tailLength));
  end[this.tailLength] = 0x80;
  var view = new DataView(end.buffer);
  view.setUint32(end.length - 8, Math.floor(this.length / 536870912));
  view.setUint32(end.length - 4, (this.length % 536870912) * 8);
  this.blocks(end, 0, end.length);
  return Array.from(this.h, function (x) {
    return (x >>> 0).toString(16).padStart(8, '0');
  }).join('');
};

// Copies a download into the Cache API while it is being read, so that the
// file is fetched once. Failing to store it (no space left, private window)
// only means the next visit downloads it again.
function cacheWriter(cache, url, headers) {
  var controller = null, wake = null, open = true;
  var stream = new ReadableStream({
    start: function (c) { controller = c; },
    pull: function () { if (wake) { wake(); wake = null; } },
    cancel: function () { open = false; if (wake) { wake(); wake = null; } },
  }, { highWaterMark: 4 });
  var stored = cache.put(url, new Response(stream, { headers: headers })).then(
    function () { return true; },
    function (e) {
      console.warn('[bitnet] the model is not kept for the next visit:', e);
      open = false;
      if (wake) { wake(); wake = null; }
      return false;
    });
  return {
    write: async function (chunk) {
      if (!open) return;
      if (controller.desiredSize <= 0) {
        await new Promise(function (r) { wake = r; });
        if (!open) return;
      }
      controller.enqueue(chunk);
    },
    // Keep it: only once every byte has been checked.
    commit: function () { if (open) controller.close(); return stored; },
    // Drop it: an incomplete or wrong file is never stored.
    abort: function (e) { if (open) controller.error(e); return stored; },
  };
}

// Puts the model at `url` into the module's in-memory FS at `fsPath`: from the
// Cache API when an earlier visit stored it, else from the network, checking
// `sha256` (when given) on the way. Never holds the file in a JS buffer.
async function provisionModel(url, fsPath, sizeBytes, sha256) {
  var FS = Module.FS;
  try {
    if (FS.stat(fsPath).size === sizeBytes && sizeBytes > 0) {
      postMessage({ type: 'progress', frac: 1 });
      return;
    }
  } catch (e) { /* not present */ }

  var slash = fsPath.lastIndexOf('/');
  if (slash > 0) mkdirTree(FS, fsPath.substring(0, slash));

  var response = null;
  var cache = null;
  if (self.caches) {
    try {
      cache = await caches.open(CACHE_NAME);
      response = await cache.match(url);
    } catch (e) { cache = null; }
  }
  var download = !response;
  if (download) {
    response = await fetch(url, { credentials: 'same-origin' });
    if (!response.ok) throw new Error('model download failed: HTTP ' + response.status);
  }

  var total = sizeBytes || Number(response.headers.get('content-length')) || 0;
  // A stored copy was checked when it was downloaded.
  var hash = download && sha256 ? new Sha256() : null;
  var writer = download && cache
    ? cacheWriter(cache, url, { 'content-length': String(total) })
    : null;

  var received = 0;
  var reported = 0;
  var stream = FS.open(fsPath, 'w');
  try {
    var reader = response.body.getReader();
    for (;;) {
      var step = await reader.read();
      if (step.done) break;
      var data = step.value;
      FS.write(stream, data, 0, data.length, received);
      received += data.length;
      if (hash) hash.update(data);
      if (writer) await writer.write(data);
      // At most ~200 messages: each one can rebuild the page's progress bar.
      if (total && (received - reported) / total >= 0.005) {
        reported = received;
        postMessage({ type: 'progress', frac: Math.min(1, received / total) });
      }
    }
    if (sizeBytes && received !== sizeBytes) {
      throw new Error('model download incomplete: ' + received + ' of ' + sizeBytes + ' bytes');
    }
    if (hash) {
      var actual = hash.hex();
      if (actual !== sha256.toLowerCase()) {
        throw new Error('model SHA-256 mismatch: expected ' + sha256 + ', got ' + actual);
      }
    }
    if (writer) await writer.commit();
  } catch (e) {
    if (writer) await writer.abort(e);
    // A bad stored copy must not be used again.
    if (!download) await cache.delete(url);
    FS.close(stream);
    stream = null;
    try { FS.unlink(fsPath); } catch (_) { /* ignore */ }
    throw e;
  } finally {
    if (stream) FS.close(stream);
  }
  postMessage({ type: 'progress', frac: 1 });
}

onmessage = async function (ev) {
  var msg = ev.data;
  var id = msg.id;
  try {
    if (!Module) throw new Error('WASM module not ready');
    switch (msg.op) {
      case 'provision':
        await provisionModel(msg.url, msg.fsPath, msg.sizeBytes, msg.sha256);
        postMessage({ type: 'result', id: id, value: null });
        break;
      case 'init': {
        var h = Module.bn_init(msg.fsPath, msg.nCtx, msg.nThreads);
        // Reclaim the in-memory GGUF now that tensors are in llama's buffers.
        try { Module.FS.unlink(msg.fsPath); } catch (e) { /* ignore */ }
        postMessage({ type: 'result', id: id, value: (h === null || h === undefined) ? null : h });
        break;
      }
      case 'sampling': {
        var s = Module.bn_set_sampling(msg.ctx, msg.temperature, msg.topK, msg.topP,
                                       msg.repeatPenalty, msg.repeatLastN, msg.seed,
                                       msg.grammar || '');
        postMessage({ type: 'result', id: id, value: { ok: s.ok, error: s.error } });
        break;
      }
      case 'prompt': {
        var p = Module.bn_prompt(msg.ctx, msg.prompt, msg.addBos, msg.slot || 0);
        postMessage({ type: 'result', id: id, value: {
          rc: p.rc, error: p.error, promptTokens: p.promptTokens, reused: p.reused } });
        break;
      }
      case 'next': {
        // bytes: raw UTF-8 of the token piece (may be a partial character);
        // transferred, not copied.
        var r = Module.bn_next_token(msg.ctx);
        var value = { done: r.done, bytes: r.bytes, logprob: r.logprob, error: r.error };
        postMessage({ type: 'result', id: id, value: value },
                    r.bytes ? [r.bytes.buffer] : []);
        break;
      }
      case 'count': {
        var n = Module.bn_token_count(msg.ctx, msg.text, msg.addBos);
        postMessage({ type: 'result', id: id, value: n });
        break;
      }
      case 'free':
        Module.bn_free(msg.ctx);
        postMessage({ type: 'result', id: id, value: null });
        break;
      default:
        throw new Error('unknown op: ' + msg.op);
    }
  } catch (e) {
    postMessage({ type: 'error', id: id, error: String(e) });
  }
};
