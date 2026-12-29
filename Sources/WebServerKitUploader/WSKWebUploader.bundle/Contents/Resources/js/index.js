/*
 Copyright (c) 2012-2019, Pierre-Olivier Latour
 All rights reserved.
 
 Redistribution and use in source and binary forms, with or without
 modification, are permitted provided that the following conditions are met:
 * Redistributions of source code must retain the above copyright
 notice, this list of conditions and the following disclaimer.
 * Redistributions in binary form must reproduce the above copyright
 notice, this list of conditions and the following disclaimer in the
 documentation and/or other materials provided with the distribution.
 * The name of Pierre-Olivier Latour may not be used to endorse
 or promote products derived from this software without specific
 prior written permission.
 
 THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
 ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
 WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
 DISCLAIMED. IN NO EVENT SHALL PIERRE-OLIVIER LATOUR BE LIABLE FOR ANY
 DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
 (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
 LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
 ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
 SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

var ENTER_KEYCODE = 13;

// Only a successful listing confirms a destination. Refreshes always follow the
// most recent navigation, even when an earlier request or a rename is pending.
var _path = null;
var _requestedPath = "/";
var _reloadPending = false;
// Owned only by _reload() and cleared in its .always(). Editor state is read
// separately from the DOM so losing an editor cannot wedge navigation.
var _reloadInFlight = false;

// Escape server-provided strings (file/folder names, device name) before they are
// concatenated into HTML, to prevent stored XSS via crafted names.
function _escapeHTML(s) {
  return String(s)
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
}

function formatFileSize(bytes) {
  if (bytes >= 1000000000) {
    return (bytes / 1000000000).toFixed(2) + ' GB';
  }
  if (bytes >= 1000000) {
    return (bytes / 1000000).toFixed(2) + ' MB';
  }
  return (bytes / 1000).toFixed(2) + ' KB';
}

function _showError(message, textStatus, errorThrown) {
  $("#alerts").prepend(tmpl("template-alert", {
    level: "danger",
    title: (errorThrown != "" ? errorThrown : textStatus) + ": ",
    description: message
  }));
}

// Whether a rename box is open is DERIVED from the DOM rather than remembered, so there is no
// pairing to get wrong and nothing to leak: if the box is destroyed by a listing, the next question
// simply answers "no". That is what makes this self-healing where the counter was not — a missed
// flush leaves a stale listing until the next reload, not a permanently frozen page.
function _editorIsOpen() {
  return $("#listing").find("form input[name=value]").length > 0;
}

function _directoryPath(path) {
  if (!path || path.charAt(0) !== '/') return '/';
  return path.replace(/\/+$/, '') + '/';
}

function _destinationReady() {
  return _path === _requestedPath;
}

function _canWrite(directory) {
  if (_destinationReady() && directory === _path) return true;
  _showError('Wait for the destination folder to load, then try again.', 'Folder unavailable', '');
  return false;
}

// The item named in the delete prompt, or null when there is nothing to confirm. Captured when the
// prompt opens, because the listing can refresh behind it and put another row under the pointer.
var _itemToDelete = null;

// Compare names the way people type them. A device may store accents decomposed, the page shows a run
// of spaces as one, and some keyboards insert curly quotes.
function _comparableName(name) {
  name = String(name);
  if (name.normalize) name = name.normalize('NFKC');
  return name.replace(/[\u2018\u2019]/g, "'").replace(/[\u201c\u201d]/g, '"')
    .replace(/\s+/g, ' ').trim().toLowerCase();
}

// Deleting a folder takes everything inside it, so its name must be entered as well.
function _deleteIsConfirmed() {
  var item = _itemToDelete;
  if (!item || !item.ready) return false;
  var entered = _comparableName($('#delete-input').val());
  return !item.isFolder || (entered !== '' && entered === _comparableName(item.name));
}

function _updateDeleteButton() {
  $('#delete-confirm').prop('disabled', !_deleteIsConfirmed());
}

function _askToDelete(item) {
  _itemToDelete = item;
  $('#delete-name').text(item.name);
  $('#delete-device').text(_device);
  $('#delete-contents').text(item.isFolder ? 'the folder and everything inside it' : 'the file');
  $('#delete-confirm').text(item.isFolder ? 'Delete Folder' : 'Delete File');
  $('#delete-form').toggle(item.isFolder);
  $('#delete-input').val('');
  _updateDeleteButton();
  $('#delete-modal').modal('show');
  if (!item.isFolder) return;

  // Only a detail, so the prompt neither waits for it nor reports a failure.
  $.getJSON('list', {path: item.path}).done(function(contents) {
    // Sent back with the deletion, so that nothing which arrives while the prompt is open goes too.
    item.contents = JSON.stringify(contents.map(function(entry) { return entry.name + '/' + (entry.size == null ? '' : entry.size); }));
    if (item !== _itemToDelete || !contents.length) return;
    $('#delete-contents').append(document.createTextNode(' (' + contents.length + (contents.length === 1 ? ' item)' : ' items)')));
  });
}

function _updateControls() {
  $('#upload-file, #fileupload, #create-folder, .button-move, .button-delete').prop('disabled', !_destinationReady());
}

function _flushPendingReloads() {
  if (_reloadPending && !_reloadInFlight && !_editorIsOpen()) {
    _reload(_requestedPath);
  }
}

function _reload(path, background) {
  // A periodic refresh is expendable. Never queue it behind a navigation or rename, and never
  // let a hidden tab compete with the tab being used for the browser's finite connection pool.
  if (background && (document.hidden || _reloadInFlight || _editorIsOpen())) {
    return;
  }

  path = _requestedPath = _directoryPath(path);
  _updateControls();

  if (_reloadInFlight || _editorIsOpen()) {
    _reloadPending = true;
    return;
  }

  _reloadPending = false;
  _reloadInFlight = true;
  $.ajax({
    url: 'list',
    type: 'GET',
    data: {path: path},
    dataType: 'json',
    // A stalled listing must release the guard so navigation can resume.
    timeout: background ? 10000 : 30000
  }).fail(function(jqXHR, textStatus, errorThrown) {
    if (!background && path === _requestedPath) {
      _showError("Failed retrieving contents of \"" + path + "\"", textStatus, errorThrown);
    }
  }).done(function(data, textStatus, jqXHR) {
    if (path !== _requestedPath) return;
    if (_editorIsOpen()) {
      _reloadPending = true;
      return;
    }
    var scrollPosition = $(document).scrollTop();
    
    if (path !== _path) {
      $("#path").empty();
      if (path == "/") {
        $("#path").append('<li class="active">' + _escapeHTML(_device) + '</li>');
      } else {
        $("#path").append('<li data-path="/"><a>' + _escapeHTML(_device) + '</a></li>');
        var components = path.split("/").slice(1, -1);
        for (var i = 0; i < components.length - 1; ++i) {
          var subpath = "/" + components.slice(0, i + 1).join("/") + "/";
          $("#path").append('<li data-path="' + _escapeHTML(subpath) + '"><a>' + _escapeHTML(components[i]) + '</a></li>');
        }
        $("#path > li").click(function(event) {
          _reload($(this).data("path"));
          event.preventDefault();
        });
        $("#path").append('<li class="active">' + _escapeHTML(components[components.length - 1]) + '</li>');
      }
      _path = path;

      // Update URL hash to preserve path on refresh
      if (path == "/") {
        history.replaceState(null, '', window.location.pathname);
      } else {
        history.replaceState(null, '', '#' + encodeURIComponent(path));
      }
    }
    
    $("#listing").empty();
    for (var i = 0, file; file = data[i]; ++i) {
      $(tmpl("template-listing", file)).data(file).appendTo("#listing");
    }
    
    $(".edit").editable(function(value, settings) { 
      var name = $(this).parent().parent().data("name");
      // <input> in the Text state applies the "strip newlines" value sanitization algorithm, so the
      // box can never hold a CR or LF even when the real name contains one. Comparing against the
      // raw name was therefore unconditionally true for such a file, and opening the rename box and
      // pressing Enter — with nothing typed — silently renamed it on disk. Same shape as the "&"
      // seeding fix below, one layer further down: there the mangling was jeditable's and seeding
      // cured it, here it is the browser's own and no seeding can. Compare against what the box can
      // hold, so "unchanged" means unchanged.
      var comparable = String(name).replace(/[\r\n]/g, "");
      if (!_destinationReady()) return _escapeHTML(name);
      if (value != comparable) {
        var path = $(this).parent().parent().data("path");
        var destination = _path + value;
        $.ajax({
          url: 'move',
          type: 'POST',
          data: {oldPath: path, newPath: destination},
          dataType: 'json'
        }).fail(function(jqXHR, textStatus, errorThrown) {
          _showError("Failed moving \"" + path + "\" to \"" + destination + "\"", textStatus, errorThrown);
        }).always(function() {
          _reload(_requestedPath);
        });
      } else return _escapeHTML(name);
      // jeditable puts the returned string back with .html(), so escape it — the input
      // now holds the real name, and a "<" in it would otherwise be parsed as markup.
      return _escapeHTML(value);
    }, {
      // Seed the edit box with the real name from /list. jeditable otherwise pre-fills it
      // from the element's *serialized HTML*, so "A & B.txt" arrives as "A &amp; B.txt",
      // which never equals the name compared against above: pressing Enter without typing
      // anything fired a move and renamed the file on disk to the escaped text — then to
      // "A &amp;amp; B.txt" on the next pass. Silent corruption of a common character.
      data: function(revert, settings) {
        var name = $(this).parent().parent().data("name");
        return (name === undefined || name === null) ? revert : String(name);
      },
      onedit: _destinationReady,
      // _editorIsOpen() sees the box itself. These only
      // flush, and do it after the current turn so jeditable has removed the form first; asking
      // while it is still in the DOM would answer "still editing" and skip the flush.
      onsubmit: function(settings, original) {
        setTimeout(_flushPendingReloads, 0);
      },
      onreset: function(settings, original) {
        setTimeout(_flushPendingReloads, 0);
      },
      tooltip: 'Click to rename...'
    });
    
    $(".button-download").click(function(event) {
      var path = $(this).parent().parent().data("path");
      setTimeout(function() {
        window.location = "download?path=" + encodeURIComponent(path);
      }, 0);
    });
    
    $(".button-open").click(function(event) {
      var path = $(this).parent().parent().data("path");
      _reload(path);
    });
    
    $(".button-move").click(function(event) {
      var path = $(this).parent().parent().data("path");
      if (path[path.length - 1] == "/") {
        path = path.slice(0, path.length - 1);
      }
      // A single-line input strips CR/LF even before the user edits it.
      var input = $("#move-input").data("path", path).val(path);
      input.data("initialValue", input.val()).data("directory", _path);
      $("#move-modal").modal("show");
    });
    
    $(".button-delete").click(function(event) {
      var row = $(this).parent().parent();
      _askToDelete({
        name: row.data("name"),
        path: row.data("path"),
        size: row.data("size"),
        isFolder: row.data("size") == null,
        directory: _path
      });
    });
    
    _updateControls();
    $(document).scrollTop(scrollPosition);
  }).always(function() {
    _reloadInFlight = false;
    _flushPendingReloads();
  });
}

$(document).ready(function() {
  
  // Workaround Firefox and IE not showing file selection dialog when clicking on "upload-file" <button>
  // Making it a <div> instead also works but then it the button doesn't work anymore with tab selection or accessibility
  $("#upload-file").click(function(event) {
    $("#fileupload").click();
  });
  
  // A file picker can stay open across navigation.
  var pickerDirectory;
  $("#fileupload").click(function(event) {
    pickerDirectory = _path;
    event.stopPropagation();
  });
  
  function refreshSavedUploads() {
    var records = uploadQueue.interruptedRecords();
    var list = $('#saved-uploads').empty();
    $('#upload-resume-hint').prop('hidden', records.length === 0);
    records.forEach(function(record) {
      var path = record.path + record.name;
      var row = $('<li>').appendTo(list);
      $('<button type="button" class="btn btn-default btn-xs">Discard</button>').click(function() {
        if (window.confirm('Discard saved progress for "' + path + '"? This also cancels the upload if it is open in another tab.')) {
          uploadQueue.discardSaved(record.key);
          refreshSavedUploads();
        }
      }).appendTo(row);
      $('<span>').text(' ' + path).appendTo(row);
    });
  }

  var uploadQueue = new WSKUploadQueue({
    onclaim: refreshSavedUploads,
    onstate: function(job) {
      job.context.find('.upload-status').text(job.label);
      job.context.find('.button-retry').prop('hidden', !job.paused).toggle(!!job.paused);
      var progress = Math.max(0, Math.min(100, Math.floor(job.progress || 0)));
      job.context.find('.progress-bar').css('width', progress + '%').attr('aria-valuenow', progress);
    },
    ondone: function(job) {
      _reload(_requestedPath);
    },
    onfinish: function(job, error) {
      job.context.remove();
      $('.uploading').toggle($('#uploads').children().length !== 0);
      refreshSavedUploads();
      if (error) _showError('Failed uploading "' + job.file.name + '" to "' + job.path + '"', 'Upload failed', error);
    }
  });
  refreshSavedUploads();
  window.addEventListener('pagehide', function() { uploadQueue.suspend(); });
  window.addEventListener('pageshow', function(event) {
    if (event.persisted) { uploadQueue.resume(); refreshSavedUploads(); }
  });

  function rejectFolder() {
    _showError('No files were added. Select individual files instead.', 'Folder uploads are unsupported', '');
    return false;
  }

  // Inspect the top level before blueimp starts enumerating a tree. Its
  // directory reader may return only the first batch, even for a mixed drop.
  document.addEventListener('drop', function(event) {
    var items = event.dataTransfer && event.dataTransfer.items;
    for (var i = 0; items && i < items.length; i++) {
      var item = items[i];
      var getEntry = item.webkitGetAsEntry || item.getAsEntry;
      var entry = getEntry && getEntry.call(item);
      if (entry && entry.isDirectory) {
        event.preventDefault();
        event.stopImmediatePropagation();
        rejectFolder();
        return;
      }
    }
  }, true);

  // Validate the entire selection before blueimp splits it into single files.
  function acceptFiles(data, directory) {
    for (var i = 0; i < data.files.length; i++) {
      var file = data.files[i];
      if (file.relativePath || file.webkitRelativePath || file.entry) return rejectFolder();
    }
    if (!_canWrite(directory)) return false;
    data.destination = directory;
    return true;
  }

  $("#fileupload").fileupload({
    dropZone: $(document),
    pasteZone: null,
    autoUpload: false,
    change: function(e, data) {
      var directory = pickerDirectory || _path;
      pickerDirectory = null;
      return acceptFiles(data, directory);
    },
    drop: function(e, data) {
      return acceptFiles(data, _path);
    },
    add: function(e, data) {
      var file = data.files[0];
      // Capture the destination before hashing or a later navigation can move it.
      var destination = data.destination || _path;
      if (!_canWrite(destination)) return false;
      if (!WSKUploadQueue.supported()) {
        _showError('This browser does not support resumable file uploads.', 'Upload unavailable', 'Please use a current browser');
        return;
      }
      var context = $(tmpl('template-uploads', { path: destination + file.name })).appendTo('#uploads');
      $('.uploading').show();
      try {
        var job = uploadQueue.add(file, destination, context);
        context.find('.button-cancel').click(function() { job.cancel(); });
        context.find('.button-retry').click(function() { job.retry(); });
      } catch (error) {
        context.remove();
        $('.uploading').toggle($('#uploads').children().length !== 0);
        _showError('Failed adding "' + file.name + '"', 'Upload failed', error.message);
      }
    }
  });
  
  $("#create-input").keypress(function(event) {
    if (event.keyCode == ENTER_KEYCODE) {
      $("#create-confirm").click();
    };
  });
  
  $("#create-modal").on("shown.bs.modal", function(event) {
    $("#create-input").focus();
    $("#create-input").select();
  });
  
  $("#create-folder").click(function(event) {
    $("#create-input").data("directory", _path).val("Untitled folder");
    $("#create-modal").modal("show");
  });
  
  $("#create-confirm").click(function(event) {
    $("#create-modal").modal("hide");
    var name = $("#create-input").val();
    var directory = $("#create-input").data("directory");
    if (name != "" && _canWrite(directory)) {
      $.ajax({
        url: 'create',
        type: 'POST',
        data: {path: directory + name},
        dataType: 'json'
      }).fail(function(jqXHR, textStatus, errorThrown) {
        _showError("Failed creating folder \"" + name + "\" in \"" + directory + "\"", textStatus, errorThrown);
      }).always(function() {
        _reload(_requestedPath);
      });
    }
  });
  
  $("#move-input").keypress(function(event) {
    if (event.keyCode == ENTER_KEYCODE) {
      $("#move-confirm").click();
    };
  });
  
  $("#move-modal").on("shown.bs.modal", function(event) {
    $("#move-input").focus();
    $("#move-input").select();
  })
  
  $("#move-confirm").click(function(event) {
    $("#move-modal").modal("hide");
    var oldPath = $("#move-input").data("path");
    var newPath = $("#move-input").val();
    if (newPath && newPath[0] === "/" && newPath !== $("#move-input").data("initialValue") &&
        _canWrite($("#move-input").data("directory"))) {
      $.ajax({
        url: 'move',
        type: 'POST',
        data: {oldPath: oldPath, newPath: newPath},
        dataType: 'json'
      }).fail(function(jqXHR, textStatus, errorThrown) {
        _showError("Failed moving \"" + oldPath + "\" to \"" + newPath + "\"", textStatus, errorThrown);
      }).always(function() {
        _reload(_requestedPath);
      });
    }
  });
  
  $("#delete-modal").on("shown.bs.modal", function(event) {
    var item = _itemToDelete;
    if (!item) return;  // Dismissed while it was still opening.
    $(item.isFolder ? "#delete-input" : "#delete-cancel").focus();
    // The prompt can open with this button right over the one that was clicked, so give a
    // double-click time to finish before enabling it.
    setTimeout(function() {
      item.ready = true;
      _updateDeleteButton();
    }, 500);
  }).on("hide.bs.modal", function(event) {
    _itemToDelete = null;
    _updateDeleteButton();
  });
  
  $("#delete-input").on("input", _updateDeleteButton).keypress(function(event) {
    if (event.keyCode == ENTER_KEYCODE) {
      $("#delete-confirm").click();
    }
  });
  
  $("#delete-confirm").click(function(event) {
    // jQuery runs this even while the button is disabled, so never rely on that alone.
    if (!_deleteIsConfirmed()) return;
    var item = _itemToDelete;
    $("#delete-modal").modal("hide");
    if (!_canWrite(item.directory)) return;
    $.ajax({
      url: 'delete',
      type: 'POST',
      // Only sent from here, so a server can refuse older pages, which never asked.
      data: {path: item.path, confirmed: 1, size: item.size, contents: item.contents},
      dataType: 'json'
    }).fail(function(jqXHR, textStatus, errorThrown) {
      _showError("Failed deleting \"" + item.path + "\"", textStatus, errorThrown);
    }).always(function() {
      _reload(_requestedPath);
    });
  });
  
  $("#reload").click(function(event) {
    _reload(_requestedPath);
  });

  // Read the current path out of the URL hash, defaulting to the root. The hash is
  // whatever the user typed, so decodeURIComponent throws URIError on a malformed
  // escape such as "/#%" — uncaught here it would abort $(document).ready before the
  // first _reload(), leaving the page permanently empty.
  function _pathFromHash() {
    if (!window.location.hash) {
      return "/";
    }
    var hashPath;
    try {
      hashPath = decodeURIComponent(window.location.hash.substring(1));
    } catch (e) {
      return "/";
    }
    return _directoryPath(hashPath);
  }

  // Restore path from URL hash on page load, or start at root
  _reload(_pathFromHash());

  // Handle browser back/forward navigation
  $(window).on('hashchange', function() {
    var hashPath = _pathFromHash();
    if (hashPath !== _requestedPath) {
      _reload(hashPath);
    }
  });

  // Server-Sent Events for live updates.
  //
  // ONE stream per browser, not one per tab. A browser allows six HTTP/1.1 connections per origin
  // and an EventSource never completes, so six open tabs consumed all six and the UI deadlocked in
  // every tab at once — /list, /upload, /delete, and even a seventh tab's initial document, had no
  // socket left. Measured: tabs 1-5 answered in 2 ms, the sixth timed out, a seventh rendered
  // nothing for 13 minutes. The server was idle throughout with 122 free connection slots and 10
  // free SSE channels, so kMaxSSEChannels (16) sits above the bound that actually binds: a single
  // browser deadlocks itself at 6 and can never reach 16.
  //
  // The obvious fix — close the stream while the tab is hidden — was measured and is WORSE. The
  // server only reclaims a browser-closed channel when a heartbeat write fails, 20-33 s later, so
  // ordinary tab switching leaves zombies: 25 of 40 reconnects were refused and the tab actually
  // being looked at stopped receiving updates. It also does nothing for six SIMULTANEOUSLY VISIBLE
  // tabs (split view, a tiled window manager), where nothing is ever hidden.
  //
  // So exactly one tab holds the stream and relays what it receives to the rest. Leadership is a
  // Web Lock, which the browser releases by itself when the holding tab goes away, so there is no
  // heartbeat, no timeout, and no way to end up with the stream unheld or held twice. Web Locks
  // requires a secure context, so ordinary HTTP LAN addresses cannot share a stream this way.
  // Use bounded, visible-tab polling whenever sharing is unavailable instead of allocating an
  // indefinite connection per tab. User-triggered refreshes retain their normal error messages;
  // background failures stay silent and retry without accumulating alerts or queued reloads.
  var _pollingStarted = false;
  var _startPolling = function() {
    if (_pollingStarted) {
      return;
    }
    _pollingStarted = true;
    var timer = null;
    var poll = function() {
      if (timer !== null) {
        _reload(_requestedPath, true);
      }
    };
    var resume = function() {
      if (timer === null) {
        timer = setInterval(poll, 5000);
      }
      poll();
    };
    document.addEventListener('visibilitychange', poll);
    window.addEventListener('pagehide', function() {
      clearInterval(timer);
      timer = null;
    });
    window.addEventListener('pageshow', function(event) {
      if (event.persisted) {
        resume();
      }
    });
    resume();
  };

  var _eventChannel = null;
  if (typeof(EventSource) !== "undefined" && typeof(BroadcastChannel) !== "undefined" &&
      navigator.locks && navigator.locks.request) {
    try {
      _eventChannel = new BroadcastChannel('wsk-uploader-events');
    } catch (e) {
      // Some browser privacy settings expose the API but refuse its use.
    }
  }

  if (_eventChannel) {

    var _applyChangeEvent = function(data) {
      var eventPath = data.path || data.oldPath || '';

      // For external changes, path is the changed directory
      // For internal changes, path is the file path - get its directory
      var eventDir;
      if (data.type === 'external') {
        eventDir = eventPath;
      } else {
        // Strip a trailing slash first: folder create/delete events carry the
        // folder's own path (e.g. "/Docs/New/"), and we want its PARENT dir so
        // clients viewing "/Docs/" reload.
        var p = eventPath.replace(/\/+$/, '');
        eventDir = p.substring(0, p.lastIndexOf('/') + 1) || '/';
      }

      // Reload only if the changed directory IS the currently-viewed directory.
      // For a move, the destination's directory may be the current path too.
      // (Compare directories, not a path prefix, so moving into a subdirectory
      // of the current folder doesn't trigger a spurious reload.)
      var newDir = null;
      if (data.newPath) {
        var np = data.newPath.replace(/\/+$/, '');
        newDir = np.substring(0, np.lastIndexOf('/') + 1) || '/';
      }
      if (eventDir === _requestedPath || newDir === _requestedPath) {
        _reload(_requestedPath);
      }
    };

    // A follower tab holds no socket of its own and learns about changes from the leader.
    _eventChannel.onmessage = function(event) {
      if (event.data.type === 'resync') _reload(_requestedPath);
      else _applyChangeEvent(event.data);
    };

    var _openEventStream = function() {
      var eventSource = new EventSource('/events');

      eventSource.addEventListener('change', function(event) {
        var data = JSON.parse(event.data);

        if (_eventChannel) {
          _eventChannel.postMessage(data);  // Relay before acting, so no tab is served later than this one.
        }

        _applyChangeEvent(data);
      });

      eventSource.onopen = function() {
        // Every tab may have missed changes in its own folder.
        _eventChannel.postMessage({ type: 'resync' });
        _reload(_requestedPath);
      };

      eventSource.onerror = function() {
        console.log('SSE connection error, will auto-reconnect');
      };
    };

    var _sharedEventsUnavailable = function() {
      _eventChannel.close();
      _startPolling();
    };
    try {
      // The promise never settles, so this tab holds the lock for as long as it lives. When it goes
      // away the browser releases the lock and whichever tab is next in the queue opens the stream.
      navigator.locks.request('wsk-uploader-events', function() {
        _openEventStream();
        return new Promise(function() {});
      }).catch(_sharedEventsUnavailable);
    } catch (e) {
      _sharedEventsUnavailable();
    }
  } else {
    _startPolling();
  }

});
