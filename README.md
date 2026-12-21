___In January 2023, [GCDWebServer](https://github.com/swisspol/GCDWebServer) was archived by its author. Since I was planning to eventually use this library in my own side projects, I've decided to fork it and continue development of it under the name WebServerKit. I plan to slowly add updates to this repo as I get the time. -Tim___

Overview
========

[![CI](https://github.com/TimOliver/WebServerKit/actions/workflows/ci.yml/badge.svg)](https://github.com/TimOliver/WebServerKit/actions/workflows/ci.yml)
[![SPM compatible](https://img.shields.io/badge/SPM-compatible-orange.svg?style=flat)](https://swift.org/package-manager/)
![Platform](https://img.shields.io/badge/platform-iOS%20%7C%20macOS%20%7C%20tvOS-lightgrey.svg?style=flat)
[![License](https://img.shields.io/badge/license-BSD-blue.svg?style=flat)](LICENSE)

WebServerKit is a modern and lightweight GCD based HTTP 1.1 server designed to be embedded in iOS, macOS & tvOS apps. It was written from scratch with the following goals in mind:
* Elegant and easy to use architecture with only 4 core classes: server, connection, request and response (see "Understanding WebServerKit's Architecture" below)
* Well designed API with fully documented headers for easy integration and customization
* Entirely built with an event-driven design using [Grand Central Dispatch](http://en.wikipedia.org/wiki/Grand_Central_Dispatch) for best performance and concurrency
* No dependencies on third-party source code
* Available under a friendly [New BSD License](LICENSE)

Extra built-in features:
* Allow implementation of fully asynchronous handlers of incoming HTTP requests
* Minimize memory usage with disk streaming of large HTTP request or response bodies
* Parser for [web forms](http://www.w3.org/TR/html401/interact/forms.html#h-17.13.4) submitted using "application/x-www-form-urlencoded" or "multipart/form-data" encodings (including file uploads)
* [JSON](http://www.json.org/) parsing and serialization for request and response HTTP bodies
* [Chunked transfer encoding](https://en.wikipedia.org/wiki/Chunked_transfer_encoding) for request and response HTTP bodies
* [HTTP compression](https://en.wikipedia.org/wiki/HTTP_compression) with gzip for request and response HTTP bodies
* [HTTP range](https://en.wikipedia.org/wiki/Byte_serving) support for requests of local files
* Optional HTTP/1.1 keep-alive for requests without bodies
* [Basic](https://en.wikipedia.org/wiki/Basic_access_authentication) and [Digest Access](https://en.wikipedia.org/wiki/Digest_access_authentication) authentications for password protection
* Automatically handle transitions between foreground, background and suspended modes in iOS apps
* Full support for both IPv4 and IPv6
* NAT port mapping (IPv4 only)

Included extensions:
* [WSKWebUploader](Sources/WebServerKitUploader/WSKWebUploader.h): subclass of ```WSKWebServer``` that implements an interface for uploading and downloading files using a web browser
* [WSKWebDAVServer](Sources/WebServerKitDAV/WSKWebDAVServer.h): subclass of ```WSKWebServer``` that implements a class 1 [WebDAV](https://en.wikipedia.org/wiki/WebDAV) server (with partial class 2 support for macOS Finder)

What's not supported (but not really required from an embedded HTTP server):
* HTTPS

Requirements:
* macOS 12.0 or later (x86_64, arm64)
* iOS 15.0 or later (arm64)
* tvOS 15.0 or later (arm64)
* ARC memory management only (if you need MRC support, use GCDWebServer 3.1 or earlier)

Getting Started
===============

### Swift Package Manager

In Xcode, choose **File > Add Package Dependencies…** and enter:

```
https://github.com/TimOliver/WebServerKit.git
```

Or add it to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/TimOliver/WebServerKit.git", from: "4.0.0")
]
```

The `WebServerKit` product provides everything. If you would rather not link libxml2 or ship the uploader's web assets, depend on `WebServerKitCore`, `WebServerKitDAV` or `WebServerKitUploader` individually.

Then import it with `import WebServerKit` in Swift, or `@import WebServerKit;` in Objective-C. The uploader and WebDAV server are in their own modules, `WebServerKitUploader` and `WebServerKitDAV`.

### Carthage

Add this line to your Cartfile:
```
github "TimOliver/WebServerKit" ~> 4.0
```

Then run `carthage update` and add the generated framework to your Xcode project (see the [Carthage instructions](https://github.com/Carthage/Carthage#adding-frameworks-to-an-application)).

### Manual Installation

Download or check out the [latest release](https://github.com/TimOliver/WebServerKit/releases), then add the `Sources/WebServerKit` folder to your Xcode project. If you intend to use WSKWebDAVServer or WSKWebUploader, add `Sources/WebServerKitDAV` or `Sources/WebServerKitUploader` as well. Finally, link `libz` (via Target > Build Phases > Link Binary With Libraries), plus `libxml2` if you use WSKWebDAVServer.

Help & Support
==============

For bug reports and enhancement requests, please use [issues](https://github.com/TimOliver/WebServerKit/issues) in this project.

Be sure to read this entire README first though!

Hello World
===========

These code snippets show how to implement a custom HTTP server that runs on port 8080 and returns a "Hello World" HTML page to any request. Since WebServerKit uses GCD blocks to handle requests, no subclassing or delegates are needed, which results in very clean code.

**IMPORTANT:** If you added the sources to your project manually, be sure to link the `libz` shared system library to your app's target. Swift Package Manager and Carthage handle this for you.

**macOS version (command line tool):**
```objectivec
#import "WSKWebServer.h"
#import "WSKDataResponse.h"

int main(int argc, const char* argv[]) {
  @autoreleasepool {
    
    // Create server
    WSKWebServer* webServer = [[WSKWebServer alloc] init];
    
    // Add a handler to respond to GET requests on any URL
    [webServer addDefaultHandlerForMethod:@"GET"
                             requestClass:[WSKRequest class]
                             processBlock:^WSKResponse *(WSKRequest* request) {
      
      return [WSKDataResponse responseWithHTML:@"<html><body><p>Hello World</p></body></html>"];
      
    }];
    
    // Use convenience method that runs server on port 8080
    // until SIGINT (Ctrl-C in Terminal) or SIGTERM is received
    [webServer runWithPort:8080 bonjourName:nil];
    NSLog(@"Visit %@ in your web browser", webServer.serverURL);
    
  }
  return 0;
}
```

**iOS version:**
```objectivec
#import "WSKWebServer.h"
#import "WSKDataResponse.h"

@interface AppDelegate : NSObject <UIApplicationDelegate> {
  WSKWebServer* _webServer;
}
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)launchOptions {
  
  // Create server
  _webServer = [[WSKWebServer alloc] init];
  
  // Add a handler to respond to GET requests on any URL
  [_webServer addDefaultHandlerForMethod:@"GET"
                            requestClass:[WSKRequest class]
                            processBlock:^WSKResponse *(WSKRequest* request) {
    
    return [WSKDataResponse responseWithHTML:@"<html><body><p>Hello World</p></body></html>"];
    
  }];
  
  // Start server on port 8080
  [_webServer startWithPort:8080 bonjourName:nil];
  NSLog(@"Visit %@ in your web browser", _webServer.serverURL);
  
  return YES;
}

@end
```

**macOS Swift version (command line tool):**

***webServer.swift***
```swift
import Foundation
import WebServerKit

func initWebServer() {

    let webServer = WSKWebServer()

    webServer.addDefaultHandler(forMethod: "GET", request: WSKRequest.self, processBlock: {request in
            return WSKDataResponse(html:"<html><body><p>Hello World</p></body></html>")
            
        })
        
    webServer.start(withPort: 8080, bonjourName: "GCD Web Server")
    
    print("Visit \(webServer.serverURL) in your web browser")
}
```

***WebServer-Bridging-Header.h***
```objectivec
#import <WebServerKit/WSKWebServer.h>
#import <WebServerKit/WSKDataResponse.h>
```

Web Based Uploads in iOS Apps
=============================

WSKWebUploader is a subclass of ```WSKWebServer``` that provides a ready-to-use HTML 5 file uploader & downloader. This lets users upload, download, delete files and create directories from a directory inside your iOS app's sandbox using a clean user interface in their web browser.

Once the destination folder has loaded, select or drop one or more files. If a drop includes a folder, the browser rejects the entire drop before uploading anything. Create the folders in the web interface and add their files separately.

Each browser tab uploads up to four files concurrently and queues additional files. Uploads use chunks of up to 1 MiB, adapt to smaller server limits and reconnect after interruptions. After reloading the page, select the same file in the same folder to resume. The browser verifies its SHA-256 hash first. Use **Manage saved uploads** to discard interrupted transfers without reselecting the files. You can also cancel individual uploads while queued or in progress.

Resumable sessions default to a private cache outside the share and expire after 24 hours without progress. Completed files are published atomically. Hosts can configure `resumableUploadDirectory` and `resumableUploadTimeout` before starting. See the [resumable upload documentation](Scripts/ResumableUploads/README.md) for limits, protocol details, cleanup, and validation. Cancellation sends DELETE directly. It never retries creation or removes a file that has already been published. The browser retries failed receipt cleanup separately from the active upload queue.

Simply instantiate and run a ```WSKWebUploader``` instance then visit ```http://{YOUR-IOS-DEVICE-IP-ADDRESS}/``` from your web browser:

```objectivec
#import "WSKWebUploader.h"

@interface AppDelegate : NSObject <UIApplicationDelegate> {
  WSKWebUploader* _webUploader;
}
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)launchOptions {
  NSString* documentsPath = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
  _webUploader = [[WSKWebUploader alloc] initWithUploadDirectory:documentsPath];
  [_webUploader start];
  NSLog(@"Visit %@ in your web browser", _webUploader.serverURL);
  return YES;
}

@end
```

WebDAV Server in iOS Apps
=========================

WSKWebDAVServer is a subclass of ```WSKWebServer``` that provides a class 1 compliant [WebDAV](https://en.wikipedia.org/wiki/WebDAV) server. This lets users upload, download, delete files and create directories from a directory inside your iOS app's sandbox using any WebDAV client like [Transmit](https://panic.com/transmit/) (Mac), [ForkLift](http://binarynights.com/forklift/) (Mac) or [CyberDuck](http://cyberduck.io/) (Mac / Windows).

COPY and MOVE refuse to replace a parent of the source. MOVE requires both paths to be on the same filesystem. Replacing a nonempty directory requires support for atomic exchange. On filesystems without that support, the server refuses the replacement and preserves the existing directory.

Both the WebDAV server and web uploader report a download to the delegate after the server finishes sending the body of a successful GET. Each completed range request counts once. HEAD, cache validation without a body, rejected requests and interrupted transfers do not count.

Finder can acquire, refresh and release exclusive depth-zero write locks on existing resources. All DAV clients must supply matching lock tokens when modifying those resources. Locks last up to 600 seconds per grant and apply to one server instance. Direct filesystem edits, a separate uploader and other server instances do not participate. This is partial class 2 support.

PROPFIND supports depths 0 and 1. Depth 0 reads only the target. A depth 1 listing over 32,768 entries or 8 MiB of XML returns 507. XML request bodies are limited to 256 KiB after decoding. PROPPATCH preserves structured properties and rejects malformed updates without rewriting existing metadata. The stored property limit is 64 KiB per item.

For COPY and MOVE, use a local path or a destination with the same scheme, host and effective port. Configure an external origin explicitly for a reverse proxy. Send `Overwrite: T` to allow MOVE to replace a destination. COPY allows replacement by default. Both methods reject invalid Overwrite values.

Simply instantiate and run a ```WSKWebDAVServer``` instance then connect to ```http://{YOUR-IOS-DEVICE-IP-ADDRESS}/``` using a WebDAV client:

```objectivec
#import "WSKWebDAVServer.h"

@interface AppDelegate : NSObject <UIApplicationDelegate> {
  WSKWebDAVServer* _davServer;
}
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)launchOptions {
  NSString* documentsPath = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
  _davServer = [[WSKWebDAVServer alloc] initWithUploadDirectory:documentsPath];
  [_davServer start];
  NSLog(@"Visit %@ in your WebDAV client", _davServer.serverURL);
  return YES;
}

@end
```

Serving a Static Website
========================

WebServerKit includes a built-in handler that can recursively serve a directory and set [Cache-Control](http://www.w3.org/Protocols/rfc2616/rfc2616-sec14.html#sec14.9). Its URL prefix matches case-insensitively. Filenames follow the filesystem's case rules. Directory requests without a trailing slash receive a 307 redirect that preserves the query so relative links resolve in the right folder.

**macOS version (command line tool):**
```objectivec
#import "WSKWebServer.h"

int main(int argc, const char* argv[]) {
  @autoreleasepool {
    
    WSKWebServer* webServer = [[WSKWebServer alloc] init];
    [webServer addGETHandlerForBasePath:@"/" directoryPath:NSHomeDirectory() indexFilename:nil cacheAge:3600 allowRangeRequests:YES];
    [webServer runWithPort:8080 bonjourName:nil];
    
  }
  return 0;
}
```

LAN Sharing and Long-Lived File Serving
=======================================

WebServerKit is intended for trusted local networks. For short sharing sessions, start and stop the uploader and WebDAV server together, and handle startup errors from either server. Their ports and lifetimes are independent. Test background transitions and local-network permissions on a real iOS device; simulator results do not cover those conditions.

Stopping a listener closes idle sockets and discards queued requests. Requests whose headers were admitted before shutdown can finish. HTTP/1.1 clients must send one nonempty `Host` header. HTTP/1.0 clients may omit it.

### Choosing LAN settings

* For an on-device proxy, set `WSKOption_BindToLocalhost` to `@YES`. To listen on a specific interface, use `WSKOption_BindToInterface` with the BSD name selected by your app. Startup fails if that interface is unavailable. Both IPv4 and IPv6 listening sockets are scoped to it. Bonjour announcements are independent.
* By default the server listens on all interfaces without authentication, and automatic NAT port mapping is off. Keep port mapping off for local sharing. For writable shares, consider a fresh credential for each session. HTTP authentication does not encrypt file contents.
* `WSKOption_AllowedHostNames` controls which destination names the server accepts. It cannot restrict the client's network. If a trusted proxy changes the scheme or port, add the external origin to `WSKOption_AllowedOrigins`, for example `@[@"https://files.local:8443"]`. This applies to uploader browser checks and absolute WebDAV destinations. The library ignores forwarded headers.
* `WSKOption_MaxUploadSize` caps decoded file bytes per request, summed across multipart files, and the declared length of a resumable upload. `WSKOption_MaxInFlightUploadSize` caps the combined file bytes staged on one listener. Both are integer byte counts and default to zero for unlimited transfers within the existing protocol limits. Known oversized requests receive 413 before 100 Continue. Streamed bodies are checked as decoded file bytes arrive. When other uploads temporarily occupy the required space, the server returns 503 with `Retry-After` and the browser retries automatically.
* Each file request, including a resumable PATCH chunk, holds its reservation until released. A multipart file holds its own reservation as long as your app retains the file object, even after the request ends. Persisted sessions have their own limits. Published files continue to consume space after the request ends. Apps that need a total storage quota should enforce it when publishing files.

### File serving

For a long-lived binary server, use these settings.

* Register read-only GET handlers with Range support for interrupted downloads. Prefer immutable, versioned filenames. Publish completed files with an atomic rename on the same filesystem; never overwrite a file in place while it is being served. Retain older versions while clients may still be downloading them.
* Set `WSKOption_ConnectionKeepAliveTimeout` to a positive value such as `@5.0` to reuse eligible connections. It defaults to zero. Its deadline runs independently of the idle timeout and ends at the first byte of the next request. Reuse requires a request without `Content-Length` or `Transfer-Encoding`, an HTTP/1.1 client, and a response with a known length; uploads still close their connection after the response.
* Keep a finite `WSKOption_ConnectionIdleTimeout` (the default is 30 seconds). Both timeout options reject negative, non-finite, and excessively large values through `startWithOptions:error:`.
* Positive cache ages default to private caching when HTTP authentication is enabled or an Authorization header is present. An explicit Cache-Control header overrides this choice.
* Custom write handlers must check preconditions against the old state before mutating it, under the same lock used for the change. The server automatically evaluates response validators only for GET and HEAD. Only GET applies byte ranges. The serializer suppresses content for HEAD, 204, 205 and 304 and controls all connection and length headers.
* Handlers must return a final HTTP response. Returning an informational 1xx status produces a closing 500 response. The server handles `100 Continue` separately before reading the request body.
* Monitor `+[WSKWebServer reservedInMemoryByteCount]`. It should return to zero after requests and any retained request or multipart objects are released. This is the library's shared reservation budget, not total process memory; there is deliberately no reset API.

Bonjour discovery failures can be handled through the optional delegate method below. The error identifies registration or resolution in `userInfo[@"BonjourOperation"]` and preserves the underlying error code/domain. It does not mean HTTP startup failed: the server can continue serving through its direct address. Notifications run on the main thread, at most once per listener start, and queued notifications from a stopped or restarted listener are discarded. An immediate discovery failure may arrive before `webServerDidStart:`.

```objectivec
- (void)webServer:(WSKWebServer *)server didFailBonjourRegistrationWithError:(NSError *)error {
    NSLog(@"Discovery unavailable: %@; direct address: %@", error, server.serverURL);
}
```

Run `./Run-Tests.sh` for the validation gate, including a short concurrent-transfer check. The [endurance runner](Scripts/Endurance/README.md) supports longer continuous runs, checks upload/download hashes and cancellation cleanup, and records connections, descriptors, memory reservations, and process footprint.

The [native iPhone smoke test](Scripts/DeviceSmoke/README.md) installs a separate synthetic-data host to check concurrent HTTP/WebDAV transfers, cancellation cleanup, advertised hostname access, and background/resume on a physical device over Wi-Fi.

Using WebServerKit
==================

You start by creating an instance of the ```WSKWebServer``` class. Note that you can have multiple web servers running in the same app as long as they listen on different ports.

Then you add one or more "handlers" to the server: each handler gets a chance to handle an incoming web request and provide a response. Handlers are called in a LIFO queue, so the latest added handler overrides any previously added ones.

Finally you start the server on a given port.

Understanding WebServerKit's Architecture
=========================================

WebServerKit's architecture consists of only 4 core classes:
* [WSKWebServer](Sources/WebServerKit/Core/WSKWebServer.h) manages the socket that listens for new HTTP connections and the list of handlers used by the server.
* [WSKConnection](Sources/WebServerKit/Core/WSKConnection.h) is instantiated by ```WSKWebServer``` to handle each new HTTP connection. Each instance stays alive until the connection is closed. You cannot use this class directly, but it is exposed so you can subclass it to override some hooks.
* [WSKRequest](Sources/WebServerKit/Core/WSKRequest.h) is created by the ```WSKConnection``` instance after HTTP headers have been received. It wraps the request and handles the HTTP body if any. WebServerKit comes with [several subclasses](Sources/WebServerKit/Requests) of ```WSKRequest``` to handle common cases like storing the body in memory or stream it to a file on disk.
* [WSKResponse](Sources/WebServerKit/Core/WSKResponse.h) is created by the request handler and wraps the response HTTP headers and optional body. WebServerKit comes with [several subclasses](Sources/WebServerKit/Responses) of ```WSKResponse``` to handle common cases like HTML text in memory or streaming a file from disk.

Implementing Handlers
=====================

WebServerKit relies on "handlers" to process incoming web requests and generating responses. Handlers are implemented with GCD blocks which makes it very easy to provide your own. However, they are executed on arbitrary threads within GCD so __special attention must be paid to thread-safety and re-entrancy__.

Handlers require 2 GCD blocks:
* The ```WSKMatchBlock``` is called on every handler added to the ```WSKWebServer``` instance whenever a web request has started (i.e. HTTP headers have been received). It is passed the basic info for the web request (HTTP method, URL, headers...) and must decide if it wants to handle it or not. If yes, it must return a new ```WSKRequest``` instance (see above) created with this info. Otherwise, it simply returns nil.
* The ```WSKProcessBlock``` or ```WSKAsyncProcessBlock``` is called after the web request has been fully received and is passed the ```WSKRequest``` instance created at the previous step. It must return synchronously (if using ```WSKProcessBlock```) or asynchronously (if using ```WSKAsyncProcessBlock```) a ```WSKResponse``` instance (see above) or nil on error, which will result in a 500 HTTP status code returned to the client. It's however recommended to return an instance of [WSKErrorResponse](Sources/WebServerKit/Responses/WSKErrorResponse.h) on error so more useful information can be returned to the client.

Note that most methods on ```WSKWebServer``` to add handlers only require the ```WSKProcessBlock``` or ```WSKAsyncProcessBlock``` as they already provide a built-in ```WSKMatchBlock``` e.g. to match a URL path with a Regex.

Asynchronous HTTP Responses
===========================

WebServerKit can process HTTP requests asynchronously, i.e. you can add handlers to the server which generate their ```WSKResponse``` asynchronously. This is achieved by adding handlers that use a ```WSKAsyncProcessBlock``` instead of a ```WSKProcessBlock```. Here's an example:

**(Synchronous version)** The handler blocks while generating the HTTP response:
```objectivec
[webServer addDefaultHandlerForMethod:@"GET"
                         requestClass:[WSKRequest class]
                         processBlock:^WSKResponse *(WSKRequest* request) {
  
  WSKDataResponse* response = [WSKDataResponse responseWithHTML:@"<html><body><p>Hello World</p></body></html>"];
  return response;
  
}];
```

**(Asynchronous version)** The handler returns immediately and calls back WebServerKit later with the generated HTTP response:
```objectivec
[webServer addDefaultHandlerForMethod:@"GET"
                         requestClass:[WSKRequest class]
                    asyncProcessBlock:^(WSKRequest* request, WSKCompletionBlock completionBlock) {
  
  // Do some async operation like network access or file I/O (simulated here using dispatch_after())
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
    WSKDataResponse* response = [WSKDataResponse responseWithHTML:@"<html><body><p>Hello World</p></body></html>"];
    completionBlock(response);
  });

}];
```

**(Advanced asynchronous version)** The handler returns immediately a streamed HTTP response which itself generates its contents asynchronously:
```objectivec
[webServer addDefaultHandlerForMethod:@"GET"
                         requestClass:[WSKRequest class]
                         processBlock:^WSKResponse *(WSKRequest* request) {
  
  NSMutableArray* contents = [NSMutableArray arrayWithObjects:@"<html><body><p>\n", @"Hello World!\n", @"</p></body></html>\n", nil];  // Fake data source we are reading from
  WSKStreamedResponse* response = [WSKStreamedResponse responseWithContentType:@"text/html" asyncStreamBlock:^(WSKBodyReaderCompletionBlock completionBlock) {
    
    // Simulate a delay reading from the fake data source
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
      NSString* string = contents.firstObject;
      if (string) {
        [contents removeObjectAtIndex:0];
        completionBlock([string dataUsingEncoding:NSUTF8StringEncoding], nil);  // Generate the 2nd part of the stream data
      } else {
        completionBlock([NSData data], nil);  // Must pass an empty NSData to signal the end of the stream
      }
    });
    
  }];
  return response;
  
}];
```

*Note that you can even combine both the asynchronous and advanced asynchronous versions to return asynchronously an asynchronous HTTP response!*

WebServerKit & Background Mode for iOS Apps
===========================================

When doing networking operations in iOS apps, you must handle carefully [what happens when iOS puts the app in the background](https://developer.apple.com/library/ios/technotes/tn2277/_index.html). Typically you must stop any network servers while the app is in the background and restart them when the app comes back to the foreground. This can become quite complex considering servers might have ongoing connections when they need to be stopped.

WebServerKit handles these transitions automatically:

- When the app enters the background with active connections, the server requests a background task to give transfers time to finish. It does not acquire that task merely because a foreground connection opens.
- The system controls the available background time. New requests do not grant indefinite runtime; apps must handle expiration and interrupted transfers.
- With the default `WSKOption_AutomaticallySuspendInBackground: @YES`, the server stops listening when it becomes idle in the background, or immediately if it was already idle. It resumes when the app returns to the foreground.
- Setting that option to `@NO` disables the library's automatic suspension; it does not prevent the operating system from suspending the app. Keep the default on tvOS.

HTTP connections are often initiated in batches (or bursts), for instance when loading a web page with multiple resources. This makes it difficult to accurately detect when the *very last* HTTP connection has been closed: it's possible 2 consecutive HTTP connections part of the same batch would be separated by a small delay instead of overlapping. It would be bad for the client if WebServerKit suspended itself right in between. The ```WSKOption_ConnectedStateCoalescingInterval``` option solves this problem elegantly by forcing WebServerKit to wait some extra delay before performing any action after the last HTTP connection has been closed, just in case a new HTTP connection is initiated within this delay.

Logging in WebServerKit
=======================

Both for debugging and informational purpose, WebServerKit logs messages extensively whenever something happens. Furthermore, when building WebServerKit in "Debug" mode versus "Release" mode, it logs even more information but also performs a number of internal consistency checks. To enable this behavior, define the preprocessor constant ```DEBUG=1``` when compiling WebServerKit. In Xcode target settings, this can be done by adding ```DEBUG=1``` to the build setting ```GCC_PREPROCESSOR_DEFINITIONS``` when building in "Debug" configuration. Finally, you can also control the logging verbosity at run time by calling ```+[WSKWebServer setLogLevel:]```.

By default, all messages logged by WebServerKit are sent to its built-in logging facility, which simply outputs to ```stderr``` (assuming a terminal type device is connected). In order to better integrate with the rest of your app or because of the amount of information logged, you might want to use another logging facility.

WebServerKit has automatic support for [XLFacility](https://github.com/swisspol/XLFacility) (by the author of GCDWebServer and also open-source): if it is in the same Xcode project, WebServerKit should use it automatically instead of the built-in logging facility (see [WSKPrivate.h](Sources/WebServerKit/Internal/WSKPrivate.h) for the implementation details).

It's also possible to use a custom logging facility - see [WSKWebServer.h](Sources/WebServerKit/Core/WSKWebServer.h) for more information.

Advanced Example 1: Implementing HTTP Redirects
===============================================

Here's an example handler that redirects "/" to "/index.html" using the convenience method on ```WSKResponse``` (it sets the HTTP status code and "Location" header automatically):

```objectivec
[self addHandlerForMethod:@"GET"
                     path:@"/"
             requestClass:[WSKRequest class]
             processBlock:^WSKResponse *(WSKRequest* request) {
    
  return [WSKResponse responseWithRedirect:[NSURL URLWithString:@"index.html" relativeToURL:request.URL]
                                          permanent:NO];
    
}];
```

Advanced Example 2: Implementing Forms
======================================

To implement an HTTP form, you need a pair of handlers:
* The GET handler does not expect any body in the HTTP request and therefore uses the ```WSKRequest``` class. The handler generates a response containing a simple HTML form.
* The POST handler expects the form values to be in the body of the HTTP request and percent-encoded. Fortunately, WebServerKit provides the request class ```WSKURLEncodedFormRequest``` which can automatically parse such bodies. The handler simply echoes back the value from the user submitted form.

```objectivec
[webServer addHandlerForMethod:@"GET"
                          path:@"/"
                  requestClass:[WSKRequest class]
                  processBlock:^WSKResponse *(WSKRequest* request) {
  
  NSString* html = @" \
    <html><body> \
      <form name=\"input\" action=\"/\" method=\"post\" enctype=\"application/x-www-form-urlencoded\"> \
      Value: <input type=\"text\" name=\"value\"> \
      <input type=\"submit\" value=\"Submit\"> \
      </form> \
    </body></html> \
  ";
  return [WSKDataResponse responseWithHTML:html];
  
}];

[webServer addHandlerForMethod:@"POST"
                          path:@"/"
                  requestClass:[WSKURLEncodedFormRequest class]
                  processBlock:^WSKResponse *(WSKRequest* request) {
  
  NSString* value = [[(WSKURLEncodedFormRequest*)request arguments] objectForKey:@"value"];
  NSString* html = [NSString stringWithFormat:@"<html><body><p>%@</p></body></html>", value];
  return [WSKDataResponse responseWithHTML:html];
  
}];
```

Advanced Example 3: Serving a Dynamic Website
=============================================

WebServerKit provides an extension to the ```WSKDataResponse``` class that can return HTML content generated from a template and a set of variables (using the format ```%variable%```). It is a very basic template system and is really intended as a starting point to building more advanced template systems by subclassing ```WSKResponse```.

Assuming you have a website directory in your app containing HTML template files along with the corresponding CSS, scripts and images, it's pretty easy to turn it into a dynamic website:

```objectivec
// Get the path to the website directory
NSString* websitePath = [[NSBundle mainBundle] pathForResource:@"Website" ofType:nil];

// Add a default handler to serve static files (i.e. anything other than HTML files)
[self addGETHandlerForBasePath:@"/" directoryPath:websitePath indexFilename:nil cacheAge:3600 allowRangeRequests:YES];

// Add an override handler for all requests to "*.html" URLs to do the special HTML templatization
[self addHandlerForMethod:@"GET"
                pathRegex:@"/.*\.html"
             requestClass:[WSKRequest class]
             processBlock:^WSKResponse *(WSKRequest* request) {
    
    NSDictionary* variables = [NSDictionary dictionaryWithObjectsAndKeys:@"value", @"variable", nil];
    return [WSKDataResponse responseWithHTMLTemplate:[websitePath stringByAppendingPathComponent:request.path]
                                                    variables:variables];
    
}];

// Add an override handler to redirect "/" URL to "/index.html"
[self addHandlerForMethod:@"GET"
                     path:@"/"
             requestClass:[WSKRequest class]
             processBlock:^WSKResponse *(WSKRequest* request) {
    
    return [WSKResponse responseWithRedirect:[NSURL URLWithString:@"index.html" relativeToURL:request.URL]
                                            permanent:NO];
    
];

```

Final Example: File Downloads and Uploads From iOS App
======================================================

GCDWebServer was originally written for the ComicFlow comic reader app for iPad. It allow users to connect to their iPad with their web browser over WiFi and then upload, download and organize comic files inside the app.

ComicFlow is [entirely open-source](https://github.com/swisspol/ComicFlow) and you can see how it uses GCDWebServer in the [WebServer.h](https://github.com/swisspol/ComicFlow/blob/master/Classes/WebServer.h) and [WebServer.m](https://github.com/swisspol/ComicFlow/blob/master/Classes/WebServer.m) files.
