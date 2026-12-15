/* Resumable uploader: bounded file reads, four files, and authoritative offsets. */
(function(root) {
  'use strict';

  var PREFIX = 'wsk-upload-v1:';
  var UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
  var CHUNK = 1024 * 1024;
  var MAX_CLEANUP = 128;
  var MAX_FILE = 8 * 1024 * 1024 * 1024;
  var LIFETIME = 24 * 60 * 60 * 1000;
  var REQUEST_TIMEOUT = 30000;

  function uuid() {
    var bytes = new Uint8Array(16);
    // getRandomValues is available on HTTP origins, unlike crypto.subtle.
    root.crypto.getRandomValues(bytes);
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    var hex = Array.prototype.map.call(bytes, function(b) { return ('0' + b.toString(16)).slice(-2); }).join('');
    return hex.slice(0, 8) + '-' + hex.slice(8, 12) + '-' + hex.slice(12, 16) + '-' + hex.slice(16, 20) + '-' + hex.slice(20);
  }

  function integer(value) {
    if (!/^(0|[1-9][0-9]*)$/.test(value || '')) return null;
    var result = Number(value);
    return result <= 9007199254740991 ? result : null;
  }

  function metadata(record) {
    function value(text) { return root.btoa(unescape(encodeURIComponent(text))); }
    return 'filename ' + value(record.name) + ',path ' + value(record.path) + ',sha256 ' + value(record.sha256);
  }

  function Queue(options) {
    this.options = options || {};
    this.jobs = [];
    this.active = 0;
    this.suspended = false;
    this.memory = {};
    this.storage = null;
    try { this.storage = root.localStorage; } catch (e) { /* Private mode may refuse storage. */ }
    var self = this;
    this.retryCleanup();
    if (root.addEventListener) root.addEventListener('online', function() { self.retryCleanup(); });
  }

  Queue.supported = function() {
    return !!(root.FileReader && root.Blob && root.Blob.prototype.slice && root.Uint8Array &&
      root.crypto && root.crypto.getRandomValues && root.WSKSHA256);
  };

  Queue.prototype.records = function() {
    var self = this;
    var records = {};
    try {
      if (this.storage) {
        // Never inspect, clear, or replace another feature's storage keys.
        for (var i = 0; i < this.storage.length; i++) {
          var key = this.storage.key(i);
          if (key && key.indexOf(PREFIX) === 0) {
            try { records[key.slice(PREFIX.length)] = JSON.parse(this.storage.getItem(key)); } catch (e) { /* Ignore invalid records. */ }
          }
        }
      }
    } catch (e) { /* In-memory recovery remains available. */ }
    // An update refused by storage (quota/private mode) must still take effect
    // in this page, particularly a cancellation that must never upload again.
    Object.keys(this.memory).forEach(function(key) { records[key] = self.memory[key]; });
    return Object.keys(records).map(function(key) {
      var record = records[key];
      if (!record || record.key !== key || !UUID.test(key) || typeof record.name !== 'string' ||
          typeof record.path !== 'string' || record.path.charAt(0) !== '/' ||
          !/^[0-9a-f]{64}$/.test(record.sha256) || !Number.isSafeInteger(record.size) ||
          record.size < 0 || record.size > MAX_FILE || !Number.isFinite(record.expires)) return null;
      if (record.expires <= Date.now()) {
        self.forget(record);
        return null;
      }
      // A stored Location is never trusted as a request destination. URLs are
      // always constructed from the validated UUID under this same origin.
      return record;
    }).filter(function(record) { return record !== null; });
  };

  Queue.prototype.save = function(record) {
    this.memory[record.key] = record;
    try { if (this.storage) this.storage.setItem(PREFIX + record.key, JSON.stringify(record)); } catch (e) { /* Quota/private mode. */ }
  };

  Queue.prototype.forget = function(record) {
    delete this.memory[record.key];
    try { if (this.storage) this.storage.removeItem(PREFIX + record.key); } catch (e) { /* In-memory recovery. */ }
  };

  Queue.prototype.pendingCount = function() {
    return this.records().filter(function(record) { return !record.cancelled; }).length;
  };

  // Only offer records without a row in this page. A reselected file can
  // acquire its record while the user is looking at the saved uploads list.
  Queue.prototype.interruptedRecords = function() {
    var jobs = this.jobs;
    return this.records().filter(function(record) {
      return !record.cancelled && !jobs.some(function(job) {
        return job.record && job.record.key === record.key;
      });
    });
  };

  Queue.prototype.discardSaved = function(key) {
    var record = this.interruptedRecords().find(function(item) { return item.key === key; });
    if (!record) return;
    if (record.started || record.created) {
      this.saveCleanup(record);
      this.cleanup(record);
    } else this.forget(record);
  };

  Queue.prototype.state = function(job, label, progress) {
    job.label = label;
    if (progress !== undefined) job.progress = progress;
    if (!job.hidden && this.options.onstate) this.options.onstate(job);
  };

  Queue.prototype.add = function(file, path, context) {
    if (this.jobs.filter(function(job) { return !job.hidden; }).length >= 128) throw new Error('Please finish or cancel some uploads before adding more files.');
    if (!Number.isSafeInteger(file.size) || file.size < 0 || file.size > MAX_FILE) throw new Error('Each file must be 8 GiB or smaller.');
    try { encodeURIComponent(file.name); encodeURIComponent(path); } catch (e) {
      throw new Error('The file or folder name contains an unsupported character.');
    }
    var self = this;
    var job = { file: file, path: path, context: context, progress: 0, generation: 0, failures: 0, record: null };
    job.cancel = function() { self.cancel(job); };
    job.retry = function() {
      if (!job.paused || job.finished) return;
      job.paused = false;
      job.failures = 0;
      job.failureSince = null;
      job.needHead = !!(job.record && job.record.created);
      self.state(job, 'Queued');
      self.pump();
    };
    this.jobs.push(job);
    this.state(job, 'Queued');
    this.pump();
    return job;
  };

  Queue.prototype.pump = function() {
    if (this.suspended) return;
    var self = this;
    // A backlog of unreachable cleanup requests must leave slots for uploads.
    var cleaning = this.jobs.some(function(job) { return job.hidden && job.active; });
    this.jobs.slice().some(function(job) {
      if (self.active >= 4) return true;
      if (!job.active && !job.paused && !job.finished && !(job.hidden && cleaning)) {
        if (job.hidden) cleaning = true;
        job.active = true;
        self.active++;
        self.advance(job);
      }
      return false;
    });
  };

  Queue.prototype.stopWork = function(job) {
    job.generation++;
    root.clearTimeout(job.timer);
    job.timer = null;
    if (job.xhr) { job.xhr.abort(); job.xhr = null; }
    if (job.reader) { if (job.reader.readyState === 1) job.reader.abort(); job.reader = null; }
  };

  Queue.prototype.release = function(job) {
    if (job.active) { job.active = false; this.active--; }
  };

  Queue.prototype.finish = function(job, error) {
    this.stopWork(job);
    job.finished = true;
    this.release(job);
    this.jobs = this.jobs.filter(function(item) { return item !== job; });
    if (!job.hidden && this.options.onfinish) this.options.onfinish(job, error);
    this.pump();
  };

  Queue.prototype.pause = function(job, message) {
    this.stopWork(job);
    job.paused = true;
    this.release(job);
    this.state(job, message + ' — click Retry');
    this.pump();
  };

  Queue.prototype.request = function(job, method, url, headers, body, callback) {
    var self = this;
    var generation = job.generation;
    var xhr = new root.XMLHttpRequest();
    job.xhr = xhr;
    var settled = false;
    function resetDeadline() {
      if (settled || generation !== job.generation) return;
      root.clearTimeout(job.timer);
      job.timer = root.setTimeout(function() {
        if (settled || generation !== job.generation) return;
        xhr.abort();
        finish();
      }, REQUEST_TIMEOUT);
    }
    function finish() {
      if (settled || generation !== job.generation) return;
      settled = true;
      root.clearTimeout(job.timer);
      job.timer = null;
      job.xhr = null;
      callback(xhr);
    }
    try {
      xhr.open(method, url, true);
      xhr.setRequestHeader('Tus-Resumable', '1.0.0');
      Object.keys(headers || {}).forEach(function(name) { xhr.setRequestHeader(name, headers[name]); });
      xhr.onload = finish;
      xhr.onerror = finish;
      xhr.ontimeout = finish;
      xhr.onabort = finish;
      if (body && body.size && xhr.upload) {
        // XHR.timeout covers the whole transfer. Give slow uploads a fresh
        // inactivity window on forward progress and on entering response wait.
        var sent = 0;
        resetDeadline();
        xhr.upload.onprogress = function(event) {
          if (!settled && generation === job.generation && event.loaded > sent) {
            sent = event.loaded;
            resetDeadline();
            self.state(job, 'Uploading', Math.min(99, (job.offset + event.loaded) / job.file.size * 100));
          }
        };
        xhr.upload.onload = resetDeadline;
      } else xhr.timeout = REQUEST_TIMEOUT;
      xhr.send(body || null);
    } catch (e) {
      // Includes requests refused by the browser before they reach the network.
      finish();
    }
  };

  Queue.prototype.hash = function(job) {
    var self = this;
    var generation = job.generation;
    var hash = new root.WSKSHA256();
    var at = 0;
    this.state(job, 'Checking file 0%', 0);
    function next() {
      if (generation !== job.generation) return;
      if (at === job.file.size) {
        job.sha256 = hash.hex();
        self.advance(job);
        return;
      }
      var reader = new root.FileReader();
      job.reader = reader;
      reader.onload = function() {
        if (generation !== job.generation) return;
        job.reader = null;
        var bytes = new Uint8Array(reader.result);
        if (!bytes.length) { self.finish(job, 'The selected file could not be read.'); return; }
        hash.update(bytes);
        at += bytes.length;
        self.state(job, 'Checking file ' + Math.floor(at / job.file.size * 100) + '%', 0);
        // A separate turn per slice keeps navigation and cancellation responsive.
        job.timer = root.setTimeout(next, 0);
      };
      reader.onerror = function() { if (generation === job.generation) self.finish(job, 'The selected file could not be read.'); };
      try {
        reader.readAsArrayBuffer(job.file.slice(at, Math.min(at + CHUNK, job.file.size)));
      } catch (e) {
        self.finish(job, 'The selected file could not be read.');
      }
    }
    next();
  };

  Queue.prototype.advance = function(job) {
    if (this.suspended || job.finished || job.paused) return;
    if (job.cancelling) { this.removeSession(job); return; }
    if (!job.sha256) { this.hash(job); return; }
    if (!job.record) {
      var records = this.records().filter(function(record) { return !record.cancelled; });
      var match = records.filter(function(record) {
        return record.path === job.path && record.name === job.file.name &&
          record.size === job.file.size && record.sha256 === job.sha256;
      })[0];
      if (match && this.jobs.some(function(other) { return other !== job && other.record && other.record.key === match.key; })) {
        this.finish(job, 'This file is already queued for this folder.');
        return;
      }
      if (!match && records.length >= 32) {
        this.pause(job, 'Too many saved uploads; finish or cancel an interrupted upload');
        return;
      }
      job.record = match || { key: uuid(), path: job.path, name: job.file.name, size: job.file.size,
        sha256: job.sha256, expires: Date.now() + LIFETIME, created: false, started: false, createUncertain: false };
      // Persist the idempotency key BEFORE starting creation, including for a
      // response lost during pagehide or an abrupt device suspension.
      this.save(job.record);
      job.needHead = !!job.record.created;
      if (match && this.options.onclaim) this.options.onclaim();
    }
    if (!job.record.created) this.create(job);
    else if (job.needHead) this.head(job);
    else this.patch(job);
  };

  Queue.prototype.acceptOffset = function(job, xhr, requireLength) {
    var offset = integer(xhr.getResponseHeader('Upload-Offset'));
    var length = integer(xhr.getResponseHeader('Upload-Length'));
    var limit = xhr.getResponseHeader('Upload-Max-Chunk-Size');
    if (limit !== null) {
      var size = integer(limit);
      if (!size) return false;
      job.chunkSize = Math.min(size, CHUNK);
    }
    if (offset === null || offset > job.record.size || ((requireLength || length !== null) && length !== job.record.size) ||
        xhr.getResponseHeader('Tus-Resumable') !== '1.0.0') return false;
    job.offset = offset;
    var expiry = Date.parse(xhr.getResponseHeader('Upload-Expires'));
    if (Number.isFinite(expiry)) job.record.expires = Math.min(expiry, Date.now() + LIFETIME);
    this.save(job.record);
    return true;
  };

  Queue.prototype.create = function(job) {
    var self = this;
    // Older stored records with a started creation are conservatively ambiguous.
    // Persist uncertainty before sending: a reload can interrupt any callback.
    var previouslyUncertain = job.record.createUncertain === true ||
      (job.record.createUncertain === undefined && job.record.started);
    // POST itself publishes an empty file. The key stops being idempotent
    // once its receipt expires, so only inspect the existing session.
    if (previouslyUncertain && job.record.size === 0) {
      this.head(job);
      return;
    }
    // Even after this attempt succeeds, the original request may still arrive.
    if (previouslyUncertain) job.record.lateCreatePossible = true;
    job.record.started = true;
    job.record.createUncertain = true;
    this.save(job.record);
    this.state(job, 'Connecting');
    if (job.cancelling || job.finished || this.suspended) return;
    this.request(job, 'POST', '/uploads', {
      'Upload-Key': job.record.key,
      'Upload-Length': String(job.record.size),
      'Upload-Metadata': metadata(job.record)
    }, null, function(xhr) {
      if (xhr.status === 201) {
        var location = xhr.getResponseHeader('Location');
        var expected = '/uploads/' + job.record.key;
        var parsed;
        try { parsed = new root.URL(location, root.location.href); } catch (e) { /* Refuse malformed destinations. */ }
        if (!location || !parsed || parsed.origin !== root.location.origin || parsed.pathname !== expected ||
            parsed.search || parsed.hash || !self.acceptOffset(job, xhr, true)) {
          self.pause(job, 'The server returned an invalid upload session');
          return;
        }
        job.record.created = true;
        job.record.createUncertain = false;
        self.save(job.record);
        job.needHead = false;
        self.patch(job);
      } else {
        // A first, definitive refusal needs no saved slot or DELETE. Retry will
        // go through normal admission. A timeout or gateway error can precede
        // delivery of the original POST, even if a later attempt is refused.
        var refused = (xhr.status >= 400 && xhr.status < 500 && xhr.status !== 408 &&
          xhr.status !== 409 && xhr.status !== 429) || xhr.status === 501;
        if (refused && !previouslyUncertain) {
          self.forget(job.record);
          job.record = null;
        }
        if (xhr.status === 409) self.pause(job, 'The saved upload does not match the server session');
        else self.failedRequest(job, xhr);
      }
    });
  };

  Queue.prototype.head = function(job, rejectedSize) {
    var self = this;
    this.state(job, 'Checking saved progress');
    this.request(job, 'HEAD', '/uploads/' + job.record.key, {}, null, function(xhr) {
      if (xhr.status === 200 && self.acceptOffset(job, xhr, true)) {
        if (rejectedSize && job.offset < job.file.size && (job.chunkSize || CHUNK) >= rejectedSize) {
          self.pause(job, 'The server has reached its upload size or storage limit.');
          return;
        }
        job.needHead = false;
        self.patch(job);
      } else if (xhr.status === 409 && job.record.size === 0) {
        // An existing empty session may still be awaiting publication. PATCH
        // can finish that session but can never create a replacement.
        self.patch(job, true);
      } else if (xhr.status === 404 || xhr.status === 410) {
        self.missingSession(job);
      } else if (xhr.status === 200) self.pause(job, 'The server returned invalid saved progress');
      else self.failedRequest(job, xhr);
    });
  };

  Queue.prototype.missingSession = function(job) {
    var record = job.record;
    // A delayed original POST could still arrive after a missing HEAD.
    var needsCleanup = !record.created || record.lateCreatePossible;
    if (needsCleanup) this.saveCleanup(record);
    else this.forget(record);
    this.finish(job, 'Could not confirm completion. Check the destination before selecting the file again to start a new upload.');
    if (needsCleanup) this.cleanup(record);
  };

  Queue.prototype.patch = function(job, finishEmpty) {
    if (job.offset === job.file.size && !finishEmpty) { this.complete(job); return; }
    var self = this;
    var offset = finishEmpty ? 0 : job.offset;
    var end = Math.min(offset + (job.chunkSize || CHUNK), job.file.size);
    this.state(job, 'Uploading', job.file.size ? offset / job.file.size * 100 : 0);
    this.request(job, 'PATCH', '/uploads/' + job.record.key, {
      'Content-Type': 'application/offset+octet-stream', 'Upload-Offset': String(offset)
    }, job.file.slice(offset, end), function(xhr) {
      if (xhr.status === 204 && self.acceptOffset(job, xhr, finishEmpty) && job.offset === end) {
        job.failures = 0;
        job.failureSince = null;
        self.patch(job);
      } else if (xhr.status === 404 || xhr.status === 410) {
        self.missingSession(job);
      } else if (xhr.status === 413 && !finishEmpty) {
        // A restarted listener may have a smaller staging budget. Retry only
        // if HEAD confirms a smaller slice will fit.
        self.head(job, end - offset);
      } else if (xhr.status === 204) self.pause(job, 'The server returned an unexpected upload offset');
      else self.failedRequest(job, xhr);
    });
  };

  Queue.prototype.failedRequest = function(job, xhr) {
    var self = this;
    if (xhr.status === 401 || xhr.status === 403) {
      this.pause(job, 'Authentication or permission is required');
      return;
    }
    if (xhr.status === 501) {
      this.pause(job, 'The destination filesystem does not support atomic resumable uploads');
      return;
    }
    if (xhr.status !== 0 && xhr.status !== 409 && xhr.status !== 408 && xhr.status !== 429 && xhr.status < 500) {
      var explanation = xhr.status === 422 ? 'The completed file did not match its checksum.' :
        xhr.status === 413 ? 'The server has reached its upload size or storage limit.' :
        'The server refused the upload (HTTP ' + xhr.status + ').';
      this.pause(job, explanation);
      return;
    }
    job.failures++;
    if (!job.failureSince) job.failureSince = Date.now();
    if (job.failures >= 120 || Date.now() - job.failureSince >= 60 * 60 * 1000) {
      this.pause(job, 'The server is still unavailable; progress is saved');
      return;
    }
    job.needHead = !!job.record.created;
    this.state(job, 'Waiting for server — progress saved', job.file.size ? job.offset / job.file.size * 100 : 0);
    var delay = Math.min(30000, 1000 * Math.pow(2, Math.min(job.failures - 1, 5)));
    var retryAfter = integer(xhr.getResponseHeader('Retry-After'));
    if (retryAfter) delay = Math.max(delay, Math.min(30, retryAfter) * 1000);
    // Four disconnected uploads should not continually reconnect in lockstep.
    delay += Math.floor(Math.random() * 250);
    job.timer = root.setTimeout(function() { self.advance(job); }, delay);
  };

  Queue.prototype.complete = function(job) {
    var record = job.record;
    this.state(job, 'Complete', 100);
    // First record completion as cleanup-only. A reload must never re-submit a
    // fully published file merely because its final receipt DELETE was lost.
    this.saveCleanup(record);
    if (this.options.ondone) this.options.ondone(job);
    this.finish(job);
    this.cleanup(record);
  };

  Queue.prototype.saveCleanup = function(record) {
    record.cancelled = true;
    record.cleanupSince = Date.now();
    this.save(record);
    this.cleanupRecords();
  };

  Queue.prototype.cleanupRecords = function() {
    var self = this;
    var records = this.records().filter(function(record) { return record.cancelled; });
    // Server expiry handles the oldest failed DELETEs. Never make these records
    // resumable or evict a live upload to free space for a receipt.
    if (records.length > MAX_CLEANUP) {
      records.sort(function(a, b) { return (a.cleanupSince || 0) - (b.cleanupSince || 0); });
      records.splice(0, records.length - MAX_CLEANUP).forEach(function(record) {
        self.forget(record);
        self.jobs = self.jobs.filter(function(job) {
          return !job.hidden || job.active || job.record.key !== record.key;
        });
      });
    }
    return records;
  };

  Queue.prototype.retryCleanup = function() {
    var self = this;
    this.cleanupRecords().forEach(function(record) { self.cleanup(record); });
  };

  Queue.prototype.cleanup = function(record) {
    if (this.jobs.some(function(job) { return job.record && job.record.key === record.key; })) return;
    this.jobs.unshift({ record: record, generation: 0, cancelling: true, hidden: true });
    this.pump();
  };

  Queue.prototype.cancel = function(job) {
    if (job.finished || job.cancelling) return;
    this.stopWork(job);
    job.paused = false;
    job.cancelling = true;
    if (!job.record || !job.record.started) {
      if (job.record) this.forget(job.record);
      this.finish(job);
      return;
    }
    this.saveCleanup(job.record);
    this.state(job, 'Cancelling');
    if (job.active) this.removeSession(job);
    else this.pump();
  };

  Queue.prototype.removeSession = function(job) {
    var self = this;
    // Never repeat creation to discover a session. POST publishes empty files.
    // If DELETE wins the race, ask the server to reject the delayed POST.
    var uncertain = job.record.lateCreatePossible || (!job.record.created && job.record.createUncertain !== false);
    var headers = uncertain ? { 'Upload-Cancel': '1' } : {};
    this.request(job, 'DELETE', '/uploads/' + job.record.key, headers, null, function(xhr) {
      if (xhr.status === 204 || xhr.status === 404 || xhr.status === 410) self.forget(job.record);
      self.finish(job);
    });
  };

  Queue.prototype.suspend = function() {
    this.suspended = true;
    var self = this;
    this.jobs.forEach(function(job) {
      self.stopWork(job);
      self.release(job);
      job.needHead = !!(job.record && job.record.created);
    });
  };

  Queue.prototype.resume = function() {
    this.suspended = false;
    this.retryCleanup();
    this.pump();
  };

  root.WSKUploadQueue = Queue;
})(typeof window !== 'undefined' ? window : this);
