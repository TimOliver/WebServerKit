# CHANGELOG
All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](http://keepachangelog.com/en/1.0.0/)
and this project adheres to [Semantic Versioning](http://semver.org/spec/v2.0.0.html).

## 4.1.0 - 2026-12-29

### Added
- `requiresDeletionConfirmation` on `WSKWebUploader`, which refuses any deletion that doesn't say it was confirmed. Turn it on if your app has ever shipped a version older than 4.0.1. A browser can still be showing the old page after your app is updated, and that page deletes on a single click.

### Fixed
- For up to an hour after an update from a version older than 4.0, browsers could run the old script in the new page. It deleted items without asking, and left Upload Files and Create Folder greyed out.
- Confirming a deletion in the uploader could also delete files that arrived while the prompt was open, or a different file that had taken the item's name. It's now refused if the file, or anything directly inside the folder, has changed.

## 4.0.1 - 2026-12-28

### Changed
- The uploader asks for confirmation before deleting anything. The prompt names the item, and deleting a folder also requires entering its name.

### Fixed
- Double-clicking a delete button in the uploader could also delete the next item in the list.

## 4.0.0 - 2026-12-21

### Breaking
- Renamed everything to match the library's name. The module is now `WebServerKit` (it was `GCDWebServers`), and the classes use the `WSK` prefix:
  - `GCDWebServer` is now `WSKWebServer`, and `GCDWebServerDelegate` is now `WSKDelegate`.
  - `GCDWebServerConnection`, `GCDWebServerRequest` and `GCDWebServerResponse` are now `WSKConnection`, `WSKRequest` and `WSKResponse`. Their subclasses follow the same pattern (eg, `WSKDataResponse`).
  - `GCDWebUploader` and `GCDWebDAVServer` are now `WSKWebUploader` and `WSKWebDAVServer`.
  - Options and constants lose the `GCDWebServer` prefix: `GCDWebServerOption_Port` is now `WSKOption_Port`, and `GCDWebServerAuthenticationMethod_Basic` is now `WSKAuthenticationMethod_Basic`.
- The minimum deployment target is now iOS 15.0, tvOS 15.0 and macOS 12.0.
- Removed CocoaPods support. Use Swift Package Manager or Carthage instead.
- Authentication now fails closed when `WSKOption_AuthenticationMethod` isn't recognized.
- Requests are refused with 421 unless their `Host` header is an IP address, `localhost`, this machine's host name or the advertised Bonjour name. This guards against DNS rebinding. If the server is reached under another name (eg, behind a reverse proxy), add it to `WSKOption_AllowedHostNames`.
- `WSKFileResponse`'s `contentType`, `lastModifiedDate` and `eTag` are now nullable.

### Added
- Swift Package Manager support, with a `WebServerKit` product, plus `WebServerKitCore`, `WebServerKitDAV` and `WebServerKitUploader` for apps that only need part of it.
- Server-sent events. The uploader uses them to refresh its listing live when files change.
- Resumable uploads in the uploader. Interrupted uploads continue after a reconnect or page reload, and each browser tab uploads up to four files at once. See `resumableUploadDirectory` and `resumableUploadTimeout`.
- Inline previews and `Range` support for downloads in the uploader.
- `PROPPATCH`, which completes WebDAV class 1 support.
- `qop` support for Digest authentication.
- New options: `WSKOption_AllowedHostNames`, `WSKOption_AllowedOrigins`, `WSKOption_BindToInterface`, `WSKOption_ConnectionIdleTimeout`, `WSKOption_ConnectionKeepAliveTimeout` (keep-alive for requests without bodies, off by default), `WSKOption_MaxUploadSize` and `WSKOption_MaxInFlightUploadSize`.
- `+[WSKWebServer reservedInMemoryByteCount]`, for checking that in-memory request data is released.
- `-webServer:didFailBonjourRegistrationWithError:` on `WSKDelegate`.
- `WSKPathContainsNULByte()` and `WSKServerErrorStatusCodeForError()`.
- Unit tests, recorded-trace tests and CI on GitHub Actions.

### Changed
- The server keeps the same port across a background and resume cycle, and `isRunning` reflects whether it is actually listening.
- Request bodies are refused based on their headers, before the body is read. Refusals return a proper status code (eg, 413 or 507) instead of a blanket 500.
- Updated jQuery and Bootstrap in the uploader.
- Modernized the Objective-C and replaced deprecated APIs.

### Fixed
- Many security issues, including path traversal through symlinks, NUL bytes and the base path; stored XSS from user files served inline; and several ways a single request could crash the process or exhaust memory or disk.
- Data races when several requests create, move or upload files at the same time.
- WebDAV `COPY`, `MOVE`, `PUT` and `DELETE` destroying or leaking files when they failed partway.
- Conditional and ranged `GET` requests, gzip framing, and several wrong status codes and reason phrases.
- Many WebDAV conformance issues found by external clients, including Finder.
- CORS preflight requests being refused when authentication is enabled.
- Listening sockets not being rebuilt on returning to the foreground.
