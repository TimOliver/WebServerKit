/* Run with: node Scripts/test_resumable_upload.js */
'use strict';

const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const SHA256 = require('../Sources/WebServerKitUploader/WSKWebUploader.bundle/Contents/Resources/js/sha256.js');

// Independent platform oracle, including padding boundaries and arbitrary input
// partitioning. File reads and upload chunks need not align to SHA-256 blocks.
for (const length of [0, 1, 55, 56, 63, 64, 65, 119, 120, 127, 128, 129, 1000000]) {
  const input = Buffer.alloc(length);
  for (let i = 0; i < length; i++) input[i] = (i * 13 + (i >>> 8)) & 255;
  const expected = crypto.createHash('sha256').update(input).digest('hex');
  for (const chunkSize of [1, 7, 55, 64, 65, 4093, 1024 * 1024]) {
    const hash = new SHA256();
    for (let at = 0; at < length; at += chunkSize) hash.update(input.subarray(at, at + chunkSize));
    assert.equal(hash.hex(), expected, `length=${length}, partition=${chunkSize}`);
    assert.equal(hash.hex(), expected, 'digest reads are stable');
    assert.throws(() => hash.update(new Uint8Array(0)), /finished/);
  }
}
assert.equal(new SHA256().update(Buffer.from('abc')).hex(),
  'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
console.log('Incremental SHA-256 matches the platform oracle across file and block boundaries.');

const fs = require('node:fs');
const vm = require('node:vm');
const clientSource = fs.readFileSync(require.resolve('../Sources/WebServerKitUploader/WSKWebUploader.bundle/Contents/Resources/js/resumable-upload.js'), 'utf8');
const CHUNK = 1024 * 1024;

class Storage {
  constructor() { this.items = new Map(); }
  get length() { return this.items.size; }
  key(i) { return [...this.items.keys()][i]; }
  getItem(key) { return this.items.get(key) || null; }
  setItem(key, value) { this.items.set(key, value); }
  removeItem(key) { this.items.delete(key); }
}

function file(name, length, fill = 37) {
  const bytes = Buffer.alloc(length, fill);
  return { name, size: length, bytes, slice: (start, end) => ({ bytes: bytes.subarray(start, end), size: end - start }) };
}

class Server {
  constructor() { this.sessions = new Map(); this.cancelled = new Set(); this.requests = []; this.completed = []; this.created = 0; }
  respond(request) {
    this.requests.push(request);
    const id = request.url.split('/').pop();
    let session = this.sessions.get(id);
    let status;
    let headers = { 'Tus-Resumable': '1.0.0' };
    if (request.method === 'POST') {
      const key = request.headers['Upload-Key'];
      if (this.cancelled.has(key)) return { status: 410, headers };
      session = this.sessions.get(key);
      if (!session) {
        this.created++;
        session = { key, offset: 0, length: Number(request.headers['Upload-Length']), data: [], metadata: request.headers['Upload-Metadata'] };
        this.sessions.set(key, session);
      }
      status = session.metadata === request.headers['Upload-Metadata'] ? 201 : 409;
      headers.Location = '/uploads/' + key;
      if (session.length === 0 && !session.published) { this.completed.push(Buffer.alloc(0)); session.published = true; }
    } else if (request.method === 'DELETE' && request.headers['Upload-Cancel'] === '1') {
      this.cancelled.add(id);
      this.sessions.delete(id);
      status = 204;
    } else if (!session) status = 404;
    else if (request.method === 'DELETE') { this.sessions.delete(id); status = 204; }
    else if (request.method === 'HEAD') status = 200;
    else if (request.method === 'PATCH') {
      if (Number(request.headers['Upload-Offset']) !== session.offset) status = 409;
      else {
        assert.ok(request.body.size <= CHUNK);
        session.data.push(request.body.bytes);
        session.offset += request.body.bytes.length;
        status = 204;
        if (session.offset === session.length) {
          assert.equal(session.published, undefined, 'publish happens only once');
          const bytes = Buffer.concat(session.data);
          const expectedHash = Buffer.from(session.metadata.match(/sha256 ([^,]+)/)[1], 'base64').toString();
          assert.equal(crypto.createHash('sha256').update(bytes).digest('hex'), expectedHash);
          session.published = true;
          this.completed.push(bytes);
        }
      }
    } else throw new Error('Unexpected method: ' + request.method);
    if (session) {
      headers['Upload-Offset'] = String(session.offset);
      headers['Upload-Length'] = String(session.length);
      headers['Upload-Expires'] = new Date(Date.now() + 23 * 60 * 60 * 1000).toUTCString();
    }
    return { status, headers };
  }
}

function browser(server, storage = new Storage(), intercept, timing) {
  let clock = 0, nextId = 0, active = 0, maximum = 0;
  const timers = new Map();
  const states = [], errors = [], done = [];
  function schedule(callback, delay) { const id = ++nextId; timers.set(id, { at: clock + delay, callback }); return id; }
  function step() {
    if (!timers.size) return false;
    const [id, timer] = [...timers.entries()].sort((a, b) => a[1].at - b[1].at || a[0] - b[0])[0];
    timers.delete(id);
    clock = timer.at;
    timer.callback();
    return true;
  }
  class XHR {
    constructor() { this.headers = {}; this.responseHeaders = {}; this.upload = {}; this.status = 0; this.live = false; }
    open(method, url) { this.method = method; this.url = url; }
    setRequestHeader(name, value) { this.headers[name] = value; }
    getResponseHeader(name) { return this.responseHeaders[name] || null; }
    send(body) {
      this.live = true;
      active++;
      maximum = Math.max(maximum, active);
      const request = { method: this.method, url: this.url, headers: this.headers, body };
      const delay = timing && timing(this, request, schedule);
      this.timer = schedule(() => {
        if (!this.live) return;
        const response = intercept ? intercept(request, server) : server.respond(request);
        this.status = response.status;
        this.responseHeaders = response.headers || {};
        this.live = false;
        active--;
        if (response.status === 0) this.onerror(); else this.onload();
      }, delay || 1);
    }
    abort() { if (this.live) { this.live = false; active--; timers.delete(this.timer); if (this.onabort) this.onabort(); } }
  }
  class Reader {
    constructor() { this.readyState = 0; }
    readAsArrayBuffer(blob) {
      this.readyState = 1;
      this.timer = schedule(() => { this.readyState = 2; this.result = Uint8Array.from(blob.bytes).buffer; this.onload(); }, 1);
    }
    abort() { this.readyState = 2; timers.delete(this.timer); }
  }
  const root = {
    FileReader: Reader, Blob: function() {}, Uint8Array, WSKSHA256: SHA256,
    crypto: crypto.webcrypto, btoa, XMLHttpRequest: XHR, URL,
    location: { href: 'http://192.0.2.1:8080/', origin: 'http://192.0.2.1:8080' },
    localStorage: storage, setTimeout: schedule, clearTimeout: id => timers.delete(id),
    addEventListener(name, callback) { this['on' + name] = callback; }
  };
  root.Blob.prototype.slice = function() {};
  vm.runInNewContext(clientSource, { window: root, Uint8Array, Number, Date, Math, Object, Array, String, JSON, encodeURIComponent, unescape });
  const queue = new root.WSKUploadQueue({
    onstate: job => states.push({ label: job.label, progress: job.progress }),
    onfinish: (job, error) => { if (error) errors.push(error); },
    ondone: job => done.push(job)
  });
  return {
    queue, root, storage, states, errors, done,
    get now() { return clock; },
    get active() { return active; }, get maximum() { return maximum; }, get pendingTimers() { return timers.size; },
    step,
    run(until = () => false, limit = 10000) {
      let count = 0;
      while (!until() && step()) if (++count > limit) throw new Error('Client did not settle');
    }
  };
}

// Independent files overlap, but file reads and cleanup requests obey the same
// four-slot budget. File bytes round-trip, including empty files and Unicode.
{
  const server = new Server(), b = browser(server);
  for (let i = 0; i < 7; i++) b.queue.add(file('選択-' + i + '.bin', i === 6 ? 0 : CHUNK + 31, i), '/Folder/');
  b.run();
  assert.equal(b.done.length, 7);
  assert.equal(server.completed.length, 7);
  assert.equal(b.maximum, 4);
  assert.equal(b.active, 0);
  assert.equal(b.pendingTimers, 0);
  assert.equal(b.storage.length, 0);
  assert.equal(server.sessions.size, 0);
  assert.equal(b.errors.length, 0);
}

// A lost creation response cannot create a second session, and ambiguous PATCH
// completion must be reconciled by HEAD before another body is sent.
for (const lostMethod of ['POST', 'PATCH']) {
  const server = new Server();
  let lost = false;
  const b = browser(server, undefined, (request, actual) => {
    const response = actual.respond(request);
    if (!lost && request.method === lostMethod) { lost = true; return { status: 0 }; }
    return response;
  });
  b.queue.add(file('recover.bin', CHUNK * 2 + 5), '/');
  b.run();
  assert.equal(server.created, 1);
  assert.equal(b.done.length, 1);
  const patchOffsets = server.requests.filter(r => r.method === 'PATCH').map(r => Number(r.headers['Upload-Offset']));
  assert.deepEqual(patchOffsets, [0, CHUNK, CHUNK * 2]);
  if (lostMethod === 'PATCH') assert.ok(server.requests.some(r => r.method === 'HEAD'));
  assert.equal(b.active, 0);
}

// A slow body and a slow response each have their own inactivity window.
// Repeated notifications of the same byte count cannot keep a stall alive.
for (const mode of ['slow', 'body stall', 'response stall']) {
  const server = new Server();
  const sent = [];
  const b = browser(server, undefined, undefined, (xhr, request, schedule) => {
    sent.push(request.method);
    if (request.method !== 'PATCH' || sent.length > 2) return;
    assert.ok(!xhr.timeout, 'a PATCH cannot have an absolute deadline while sending');
    const progress = (at, loaded) => schedule(() => xhr.upload.onprogress({ loaded, lengthComputable: true }), at);
    progress(10000, 250000);
    if (mode === 'body stall') {
      progress(35000, 250000);
      return 50000;
    }
    progress(20000, 500000);
    progress(30000, 750000);
    progress(40000, 1000000);
    schedule(() => xhr.upload.onload(), 42000);
    return mode === 'slow' ? 71000 : 73000;
  });
  const item = file('slow.bin', CHUNK);
  b.queue.add(item, '/');
  b.run();
  assert.deepEqual(sent, mode === 'slow' ? ['POST', 'PATCH', 'DELETE'] : ['POST', 'PATCH', 'HEAD', 'PATCH', 'DELETE']);
  assert.deepEqual(server.completed, [item.bytes]);
  assert.equal(b.done.length, 1);
  assert.equal(b.active, 0);
  assert.equal(b.pendingTimers, 0);
}

// Losing the final publication response is also recovery, never a duplicate file.
{
  const server = new Server();
  let lost = false;
  const b = browser(server, undefined, (request, actual) => {
    const result = actual.respond(request);
    if (!lost && request.method === 'PATCH') { lost = true; return { status: 0 }; }
    return result;
  });
  b.queue.add(file('final-response.bin', 200), '/'); b.run();
  assert.equal(server.completed.length, 1);
  assert.equal(server.requests.filter(r => r.method === 'PATCH').length, 1);
  assert.equal(b.done.length, 1);
}

// Reload/reselection recomputes whole-file identity. Same name and length with
// different bytes must create a new session, never append to the saved file.
{
  const server = new Server(), storage = new Storage(), first = browser(server, storage);
  const original = file('same-name.bin', CHUNK * 2 + 1, 21);
  first.queue.add(original, '/');
  first.run(() => [...server.sessions.values()].some(s => s.offset === CHUNK));
  first.queue.suspend();
  assert.equal(first.active, 0);
  assert.equal(first.pendingTimers, 0);
  const second = browser(server, storage);
  second.queue.add(file('same-name.bin', original.size, 22), '/'); second.run();
  assert.equal(server.created, 2);
  assert.equal([...server.sessions.values()][0].offset, CHUNK);
  second.queue.add(original, '/'); second.run();
  assert.equal(server.created, 2);
  assert.equal(server.completed.length, 2);
  assert.equal(second.storage.length, 0);
}

// BFCache-style pagehide closes in-flight requests and drops all timers; restore
// reconciles the retained file session before continuing.
{
  const server = new Server(), b = browser(server);
  b.queue.add(file('bfcache.bin', CHUNK * 2 + 7), '/');
  b.run(() => [...server.sessions.values()].some(s => s.offset === CHUNK));
  b.queue.suspend();
  assert.equal(b.active, 0); assert.equal(b.pendingTimers, 0);
  b.queue.resume(); b.run();
  assert.equal(b.done.length, 1);
  assert.ok(server.requests.some(r => r.method === 'HEAD'));
}

// Cancelling before a creation reaches the server must never send a POST,
// even for an empty file. A delayed original POST cannot undo cancellation.
for (const size of [0, 1]) {
  const server = new Server(), b = browser(server);
  const job = b.queue.add(file('cancel.bin', size), '/');
  b.run(() => job.xhr && job.xhr.method === 'POST');
  const original = { method: 'POST', url: job.xhr.url, headers: job.xhr.headers };
  job.cancel(); b.run();
  assert.deepEqual(server.requests.map(r => r.method), ['DELETE']);
  assert.equal(server.requests[0].url, '/uploads/' + original.headers['Upload-Key']);
  assert.equal(server.respond(original).status, 410);
  assert.equal(server.completed.length, 0);
  assert.equal(server.sessions.size, 0);
  assert.equal(b.storage.length, 0);
}

// Cancel after an ambiguous create deletes the key directly. A failed
// cancellation persists only cleanup work and cannot send file bytes.
{
  const server = new Server();
  const b = browser(server, undefined, (request, actual) => {
    if (request.method === 'POST') actual.respond(request);
    return { status: 0 };
  });
  const job = b.queue.add(file('cancel.bin', CHUNK + 7), '/');
  b.run(() => server.created === 1);
  job.cancel(); b.run();
  assert.equal(b.storage.length, 1);
  assert.equal(server.requests.filter(r => r.method === 'PATCH').length, 0);
  assert.equal(server.requests.filter(r => r.method === 'POST').length, 1);
  const restored = browser(server, b.storage); restored.run();
  assert.equal(restored.storage.length, 0);
  assert.equal(server.sessions.size, 0);
  assert.equal(server.created, 1);
}

// Authentication pauses after one request; retries are explicit. Repeated
// disconnects eventually stop rather than retaining sockets/timers forever.
for (const status of [0, 401, 403, 413, 501]) {
  const server = new Server();
  let count = 0;
  const b = browser(server, undefined, () => { count++; return { status }; });
  const job = b.queue.add(file('paused.bin', 5), '/'); b.run();
  assert.equal(job.paused, true);
  assert.equal(count, status === 0 ? 120 : 1);
  if (status === 501) assert.match(job.label, /destination filesystem/);
  assert.equal(b.active, 0); assert.equal(b.pendingTimers, 0);
  job.cancel(); b.run();
  assert.equal(b.queue.jobs.length, 0);
}

// A definitely refused creation needs neither a saved record nor a DELETE.
for (const status of [400, 401, 403, 413, 501]) {
  const server = new Server();
  let posts = 0, deletes = 0;
  const b = browser(server, undefined, (request, actual) => {
    if (request.method === 'POST') { posts++; return { status }; }
    if (request.method === 'DELETE') deletes++;
    return actual.respond(request);
  });
  const job = b.queue.add(file('refused.bin', 5), '/'); b.run();
  assert.equal(job.paused, true);
  assert.equal(b.storage.length, 0);
  job.cancel(); b.run();
  assert.equal(posts, 1);
  assert.equal(deletes, 0);
  assert.equal(b.storage.length, 0);
  assert.equal(b.queue.jobs.length, 0);
}

// A whole batch of refused files cannot exclude a permitted upload. A paused
// row still supports explicit retry after the user fixes the permission.
{
  const server = new Server(), storage = new Storage();
  let refused = true;
  const b = browser(server, storage, (request, actual) => refused ? { status: 403 } : actual.respond(request));
  const jobs = Array.from({length: 32}, (_, i) => b.queue.add(file('refused-' + i, 5), '/'));
  b.run();
  assert.ok(jobs.every(job => job.paused));
  assert.equal(b.queue.pendingCount(), 0);
  assert.equal(server.created, 0);
  refused = false;
  jobs[0].retry(); b.run();
  assert.equal(b.done.length, 1);
  const restored = browser(server, storage);
  restored.queue.add(file('allowed.bin', 6), '/'); restored.run();
  assert.equal(restored.done.length, 1);
  assert.equal(storage.length, 0);
}

// Discard an interrupted upload without reselecting the original. A stale
// action for a record that was just claimed cannot cancel an active transfer.
{
  const server = new Server(), storage = new Storage(), first = browser(server, storage);
  const original = file('resume.bin', 4);
  const resumed = first.queue.add(original, '/');
  const discarded = first.queue.add(file('discard.bin', 5), '/');
  first.run(() => server.created === 2);
  first.queue.suspend();
  const next = browser(server, storage);
  assert.equal(next.queue.interruptedRecords().length, 2);
  next.queue.add(original, '/');
  next.run(() => next.queue.interruptedRecords().length === 1);
  next.queue.discardSaved(resumed.record.key);
  next.queue.discardSaved(discarded.record.key);
  next.run();
  assert.equal(next.done.length, 1);
  assert.deepEqual(server.completed, [original.bytes]);
  assert.equal(server.sessions.size, 0);
  assert.equal(server.created, 2);
  assert.equal(storage.length, 0);
}

// A later definite refusal must not erase an earlier lost creation response.
// Cancellation still records the UUID without repeating the refused creation.
{
  const server = new Server();
  let posts = 0, deletes = 0;
  const b = browser(server, undefined, (request, actual) => {
    if (request.method === 'POST') {
      posts++;
      if (posts === 1) { actual.respond(request); return { status: 0 }; }
      return { status: 501 };
    }
    if (request.method === 'DELETE') deletes++;
    return actual.respond(request);
  });
  const job = b.queue.add(file('previously-uncertain.bin', 5), '/'); b.run();
  assert.equal(job.paused, true);
  job.cancel(); b.run();
  assert.equal(posts, 2);
  assert.equal(deletes, 1);
  assert.ok(server.cancelled.has(job.record.key));
  assert.equal(b.storage.length, 0);
  assert.equal(server.created, 1);
  assert.equal(server.sessions.size, 0);
  assert.equal(server.requests.filter(request => request.method === 'PATCH').length, 0);
}

// Empty POSTs publish immediately. After a lost response, only a retained
// receipt can establish success. Never replay creation on an expired key.
for (const status of [200, 404, 410]) for (const reload of [false, true]) {
  const server = new Server(), storage = new Storage();
  const item = file('receipt.txt', 0);
  let lost = false;
  function respond(request, actual) {
    const result = actual.respond(request);
    if (!lost && request.method === 'POST') {
      lost = true;
      if (status !== 200) actual.sessions.clear();
      return { status: 0 };
    }
    if (request.method === 'HEAD' && status === 410) return { status: 410 };
    return result;
  }
  let b = browser(server, storage, respond);
  const original = b.queue.add(item, '/Inbox/');
  b.run(() => lost);
  if (reload) {
    b.queue.suspend();
    b = browser(server, storage, respond);
    b.queue.add(item, '/Inbox/');
  }
  b.run();
  assert.deepEqual(server.requests.map(r => r.method), ['POST', 'HEAD', 'DELETE']);
  assert.equal(server.completed.length, 1);
  assert.equal(b.done.length, status === 200 ? 1 : 0);
  assert.ok(server.cancelled.has(original.record.key));
  assert.equal(storage.length, 0);
  if (status !== 200) {
    assert.match(b.errors[0], /Check the destination/);
    const retry = b.queue.add(item, '/Inbox/');
    b.run();
    assert.notEqual(retry.record.key, original.record.key);
    assert.equal(server.completed.length, 2, 'only explicit reselection starts over');
  }
}

// A pending empty session (HEAD 409) can be finished without creating a
// replacement, even if the server loses that session before PATCH arrives.
for (const expire of [false, true]) {
  const server = new Server();
  const b = browser(server, undefined, (request, actual) => {
    const result = actual.respond(request);
    if (request.method === 'POST') {
      actual.completed.pop();
      delete actual.sessions.get(request.headers['Upload-Key']).published;
      return { status: 0 };
    }
    if (request.method === 'HEAD') {
      if (expire) actual.sessions.clear();
      return { status: 409 };
    }
    return result;
  });
  b.queue.add(file('pending.txt', 0), '/'); b.run();
  assert.deepEqual(server.requests.map(r => r.method), ['POST', 'HEAD', 'PATCH', 'DELETE']);
  assert.equal(server.completed.length, expire ? 0 : 1);
  assert.equal(b.done.length, expire ? 0 : 1);
  if (expire) assert.match(b.errors[0], /Check the destination/);
}

// A lost first POST may arrive even after retry or cancellation. A missing
// empty-file receipt also needs a marker, in case the first POST is delayed.
for (const size of [0, 1]) for (const status of [0, 408, 502, 503, 504]) for (const cancel of [true, false]) {
  const server = new Server();
  let delayed;
  const b = browser(server, undefined, (request, actual) => {
    if (!delayed && request.method === 'POST') { delayed = request; return { status }; }
    return actual.respond(request);
  });
  const job = b.queue.add(file('once.txt', size), '/');
  b.run(() => !!delayed);
  if (cancel) job.cancel();
  b.run();
  const expected = !cancel && size ? 1 : 0;
  assert.equal(server.completed.length, expected);
  if (!cancel && !size) assert.match(b.errors[0], /Check the destination/);
  assert.equal(server.respond(delayed).status, 410);
  assert.equal(server.completed.length, expected);
  assert.equal(b.storage.length, 0);
}

// Follow a smaller ceiling, back off for contention, then reconcile with HEAD.
// The shared budget does not change how much data was already acknowledged.
{
  const server = new Server(), sizes = [];
  const b = browser(server, undefined, (request, actual) => {
    if (request.method === 'PATCH') {
      sizes.push(request.body.size);
      if (sizes.length === 2) return { status: 503, headers: { 'Retry-After': '3' } };
    }
    const result = actual.respond(request);
    if (request.method === 'POST' || request.method === 'HEAD') result.headers['Upload-Max-Chunk-Size'] = String(CHUNK / 2);
    return result;
  });
  const item = file('small-budget.bin', CHUNK * 2);
  b.queue.add(item, '/'); b.run();
  assert.deepEqual(sizes, Array(5).fill(CHUNK / 2));
  assert.ok(b.now >= 3000);
  assert.equal(server.requests.filter(r => r.method === 'HEAD').length, 1);
  assert.deepEqual(server.completed, [item.bytes]);
}

// A restart can lower the limit between PATCHes. A permanent 413 with no
// smaller advertised size must pause rather than retrying the same chunk.
for (const shrunk of [false, true]) {
  const server = new Server(), sizes = [];
  const b = browser(server, undefined, (request, actual) => {
    if (request.method === 'PATCH') {
      sizes.push(request.body.size);
      if (sizes.length === 2) return { status: 413 };
    }
    const result = actual.respond(request);
    if (request.method === 'HEAD' && shrunk) result.headers['Upload-Max-Chunk-Size'] = '3';
    return result;
  });
  const job = b.queue.add(file('changed-limit.bin', CHUNK + 5), '/'); b.run();
  assert.deepEqual(sizes, shrunk ? [CHUNK, 5, 3, 2] : [CHUNK, 5]);
  assert.equal(server.completed.length, shrunk ? 1 : 0);
  if (!shrunk) assert.equal(job.paused, true);
}

// Failed receipt cleanup uses a separate bounded budget. Restoring connectivity
// retries DELETE only, preserving the four-slot limit and admission of new jobs.
{
  const server = new Server();
  let offline = true;
  const b = browser(server, undefined, (request, actual) => {
    if (offline && request.method === 'DELETE') return { status: 0 };
    return actual.respond(request);
  });
  for (let i = 0; i < 130; ++i) {
    b.queue.add(file('receipt-' + i, 1), '/'); b.run();
    assert.equal(b.queue.pendingCount(), 0);
    assert.equal(b.done.length, i + 1);
    assert.equal(b.storage.length, Math.min(i + 1, 128));
  }
  assert.ok(b.queue.records().every(record => record.cancelled));
  offline = false;
  b.root.ononline();
  b.root.ononline();
  b.queue.add(file('new-file', 1), '/'); b.run();
  assert.equal(b.storage.length, 0);
  assert.equal(server.created, 131);
  assert.equal(server.completed.length, 131);
  assert.equal(server.sessions.size, 2); // Oldest receipts expire on the server.
  assert.equal(server.requests.filter(r => r.method === 'DELETE').length, 129);
  assert.ok(b.maximum <= 4);
}

// If a volume could not report its capability during creation, a definitive
// unsupported publication result must still pause immediately at the last PATCH.
{
  const server = new Server();
  let patchCount = 0;
  const b = browser(server, undefined, (request, actual) => {
    if (request.method === 'PATCH') { patchCount++; return { status: 501 }; }
    return actual.respond(request);
  });
  const job = b.queue.add(file('unsupported-volume.bin', 5), '/'); b.run();
  assert.equal(job.paused, true);
  assert.match(job.label, /destination filesystem/);
  assert.equal(patchCount, 1);
  assert.equal(b.active, 0); assert.equal(b.pendingTimers, 0);
  job.cancel(); b.run();
  assert.equal(server.sessions.size, 0);
  assert.equal(server.completed.length, 0);
}

// Even a corrupt/stale stored URL cannot redirect file bytes away from the
// current origin and validated upload UUID.
{
  const server = new Server(), storage = new Storage(), first = browser(server, storage);
  const original = file('origin.bin', CHUNK + 1);
  first.queue.add(original, '/');
  first.run(() => server.created === 1); first.queue.suspend();
  const key = storage.key(0), record = JSON.parse(storage.getItem(key));
  record.url = 'https://example.invalid/collect'; storage.setItem(key, JSON.stringify(record));
  const second = browser(server, storage); second.queue.add(original, '/'); second.run();
  assert.ok(server.requests.every(request => /^\/uploads(?:\/[0-9a-f-]+)?$/.test(request.url)));
  assert.equal(second.done.length, 1);
}

// Other tabs can race the local admission limit. Never hide their saved records
// when looking up an exact file; only admission of a new session is capped.
{
  const server = new Server(), storage = new Storage();
  const original = file('last-record.bin', 200);
  const digest = crypto.createHash('sha256').update(original.bytes).digest('hex');
  let last;
  for (let i = 0; i < 33; i++) {
    const record = { key: crypto.randomUUID(), name: i === 32 ? original.name : 'other-' + i,
      path: '/', size: original.size, sha256: digest, expires: Date.now() + 600000,
      created: true, started: true };
    storage.setItem('wsk-upload-v1:' + record.key, JSON.stringify(record));
    last = record;
  }
  server.sessions.set(last.key, { key: last.key, offset: 0, length: original.size, data: [],
    metadata: 'sha256 ' + Buffer.from(digest).toString('base64') });
  const b = browser(server, storage);
  b.queue.add(original, '/'); b.run();
  assert.equal(b.done.length, 1);
  assert.equal(server.created, 0);
  const newJob = b.queue.add(file('new-file.bin', 1), '/'); b.run();
  assert.equal(newJob.paused, true);
  assert.equal(server.created, 0);
  newJob.cancel();
}

console.log('Resumable client recovery, identity, cancellation, concurrency, and lifecycle tests passed.');
