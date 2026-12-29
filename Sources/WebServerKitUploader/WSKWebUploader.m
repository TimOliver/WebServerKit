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

#if !__has_feature(objc_arc)
#error WSKWebUploader requires ARC
#endif

#import <CommonCrypto/CommonDigest.h>
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif
#ifdef SWIFT_PACKAGE
// Both package generators emit an accessor for a target that declares resources, but they
// name it differently: command-line SwiftPM after the target alone
// (WebServerKitUploader_SWIFTPM_MODULE_BUNDLE), Xcode after the package AND the target
// (WebServerKit_WebServerKitUploader_SWIFTPM_MODULE_BUNDLE). Hard-coding the first meant an
// app that added the package in Xcode could not link this target at all. Each generator also
// writes a header defining SWIFTPM_MODULE_BUNDLE as a call to its own accessor; Xcode puts it
// on the include path, so prefer that, and fall back to the command-line spelling when it is
// not there. Neither name follows the class prefix, so neither follows a rename of the classes.
#if __has_include("resource_bundle_accessor.h")
#import "resource_bundle_accessor.h"
#else
FOUNDATION_EXPORT NSBundle *WebServerKitUploader_SWIFTPM_MODULE_BUNDLE(void);
#define SWIFTPM_MODULE_BUNDLE WebServerKitUploader_SWIFTPM_MODULE_BUNDLE()
#endif
#endif

#import "WSKDataRequest.h"
#import "WSKDataResponse.h"
#import "WSKErrorResponse.h"
#import "WSKFileResponse.h"
#import "WSKFunctions.h"
#import "WSKMultiPartFormRequest.h"
#import "WSKPrivate.h"
#import "WSKResumableUploadStore.h"
#import "WSKStreamedResponse.h"
#import "WSKURLEncodedFormRequest.h"
#import "WSKWebUploader.h"
#import "WSKWebUploaderSSEChannel.h"
#import "WSKWebUploaderSSEResponse.h"

NS_ASSUME_NONNULL_BEGIN

@interface WSKWebUploader (Methods)
- (nullable WSKResponse *)listDirectory:(WSKRequest *)request;
- (nullable WSKResponse *)downloadFile:(WSKRequest *)request;
- (nullable WSKResponse *)previewFile:(WSKRequest *)request;
- (nullable WSKResponse *)uploadFile:(WSKMultiPartFormRequest *)request;
- (nullable WSKResponse *)moveItem:(WSKURLEncodedFormRequest *)request;
- (nullable WSKResponse *)deleteItem:(WSKURLEncodedFormRequest *)request;
- (nullable WSKResponse *)createDirectory:(WSKURLEncodedFormRequest *)request;
// Declared here, with the rest of this category's methods, because the handler blocks in
// -initWithUploadDirectory: call it before its definition appears further down the file.
- (nullable WSKResponse *)_rejectIfCrossOrigin:(WSKRequest *)request;
- (nullable NSString *)_resolvedPathForRelativePath:(NSString *)relativePath hidden:(BOOL *)outHidden;
- (WSKResponse *)_resumableUpload:(WSKRequest *)request;
- (nullable WSKResponse *)_validateResumableUpload:(NSDictionary<NSString *, NSString *> *)metadata uploadRoot:(NSString *)uploadRoot completed:(BOOL)completed destination:(NSString *_Nullable *_Nullable)resultPath;
- (nullable WSKResponse *)_publishResumableFile:(NSString *)temporaryPath metadata:(NSDictionary<NSString *, NSString *> *)metadata uploadRoot:(NSString *)uploadRoot journal:(WSKResumableUploadJournalBlock)journal publishedPath:(NSString *_Nullable *_Nonnull)resultPath;
- (void)_didPublishUploadedFileAtPath:(NSString *)path;
@end

NS_ASSUME_NONNULL_END

@interface WSKWebUploader () <NSFilePresenter>
#if TARGET_OS_IPHONE
@property (atomic, copy) NSString *deviceName;
#endif
@end

// A version for the page's scripts and style sheets, which changes whenever any of them do.
//
// The page puts it in their addresses. Versions before 4.0 let browsers keep those files for an hour
// without asking again, so after an update a new page could run an old script, including the one that
// deleted on a single click. Derived from the contents, so a release cannot forget to change it.
static NSString *_AssetVersion(NSBundle *siteBundle) {
    static NSString *version;
    static dispatch_once_t onceToken;

    dispatch_once(&onceToken, ^{
        CC_SHA256_CTX context;
        CC_SHA256_Init(&context);

        for (NSString *const directory in @[@"css", @"js"]) {
            NSString *const path = [(NSString *)siteBundle.resourcePath stringByAppendingPathComponent:directory];
            NSArray<NSString *> *const names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:path error:NULL];

            for (NSString *const name in [names sortedArrayUsingSelector:@selector(compare:)]) {
                NSData *const data = [NSData dataWithContentsOfFile:[path stringByAppendingPathComponent:name]];
                CC_SHA256_Update(&context, data.bytes, (CC_LONG)data.length);
            }
        }

        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(digest, &context);
        NSMutableString *const string = [NSMutableString string];

        for (NSUInteger i = 0; i < 8; i++) {
            [string appendFormat:@"%02x", digest[i]];
        }

        version = [string copy];
    });

    return version;
}

// Render `string` as a complete JavaScript string literal, quotes included.
//
// -initWithHTMLTemplate:variables: substitutes raw text, and index.html places the
// device name inside a quoted JS string ("var _device = %device%;"). HTML escaping is
// the wrong context there: a name containing a quote would break the literal, and one
// containing "</script>" would end the whole block. JSON string syntax is a subset of
// JavaScript's, so let NSJSONSerialization do the escaping, then neutralise "<" as well
// since JSON leaves it alone and it is what makes "</script>" dangerous.
static NSString *_JavaScriptStringLiteral(NSString *string) {
    NSData *const data = [NSJSONSerialization dataWithJSONObject:@[string ? string : @""] options:0 error:NULL];
    NSString *const array = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;

    if (array.length < 2) {
        return @"\"\"";
    }

    NSString *const literal = [array substringWithRange:NSMakeRange(1, array.length - 2)];  // Strip the enclosing "[" and "]".
    return [literal stringByReplacingOccurrencesOfString:@"<" withString:@"\\u003c"];
}

// Require an explicit positive preference for this long-lived response. A
// wildcard or text inside a quoted parameter cannot opt in to a stream.
static BOOL _AcceptsEventStream(NSString *accept) {
    if (!accept.length) return NO;
    NSCharacterSet *const whitespace = NSCharacterSet.whitespaceCharacterSet;
    BOOL quoted = NO, mediaType = YES, matches = NO, weighted = NO;
    NSUInteger start = 0;
    for (NSUInteger index = 0; index <= accept.length; ++index) {
        unichar const c = index == accept.length ? ',' : [accept characterAtIndex:index];
        if (quoted && c == '\\') {
            ++index;
            continue;
        }
        if (c == '"') quoted = !quoted;
        if (quoted || (c != ';' && c != ',')) continue;
        NSString *const token = [[accept substringWithRange:NSMakeRange(start, index - start)] stringByTrimmingCharactersInSet:whitespace];
        if (mediaType) {
            matches = [token caseInsensitiveCompare:@"text/event-stream"] == NSOrderedSame;
            weighted = NO;
        } else if (matches) {
            NSRange const equals = [token rangeOfString:@"="];
            NSString *const name = equals.location == NSNotFound ? token : [[token substringToIndex:equals.location] stringByTrimmingCharactersInSet:whitespace];
            if ([name caseInsensitiveCompare:@"q"] == NSOrderedSame) {
                NSString *const value = equals.location == NSNotFound ? @"" : [[token substringFromIndex:NSMaxRange(equals)] stringByTrimmingCharactersInSet:whitespace];
                matches = !weighted && [value rangeOfString:@"^(0([.][0-9]{0,3})?|1([.]0{0,3})?)$" options:NSRegularExpressionSearch].location != NSNotFound && value.doubleValue > 0;
                weighted = YES;
            }
        }
        if (c == ',' && matches) return YES;
        mediaType = c == ',';
        start = index + 1;
    }
    return NO;
}

// An SSE stream never ends by itself: it pins one of WSKWebServer's 128 connection
// slots for as long as the browser keeps it open, and the 15s heartbeat keeps the
// connection idle timeout from ever reaping it. Unbounded, a handful of "GET /events"
// requests therefore denies service to the whole server, so cap concurrent streams
// well below the connection limit. A page only ever opens one.
static const NSUInteger kMaxSSEChannels = 16;

// Body returned to a client that arrives when every SSE slot is taken. It is a complete —
// if eventless — event stream: the "retry" field moves EventSource off its ~3 second
// default so a refused client backs off instead of hammering the endpoint (and the log)
// until a slot frees up.
static NSString *const kSSERefusedStreamBody = @"retry: 30000\n\n";

// First chunk of an accepted stream, restoring the prompt reconnect delay for a client
// that was refused earlier: EventSource remembers the last "retry" value it was given.
static NSString *const kSSEAcceptedStreamPreamble = @"retry: 3000\n\n";

// A refused EventSource retries forever, so warn about refusals at most this often
// rather than once per attempt per client.
static const NSTimeInterval kSSERefusalLogInterval = 60.0;

// Delivery of coalesced file-system changes is debounced by this much, but never
// postponed by more than the maximum below: without a ceiling, sustained file activity
// keeps pushing the deadline out and clients see no "external" event at all.
static const NSTimeInterval kChangeCoalescingInterval = 0.1;
static const NSTimeInterval kChangeCoalescingMaxDelay = 1.0;

@implementation WSKWebUploader {
    // The share as realpath(3) sees it. Immutable after -initWithUploadDirectory:. See
    // -_relativePathForAbsolutePath: for why the standardized spelling alone is not enough.
    NSString *_resolvedUploadDirectory;
    NSMutableArray<WSKWebUploaderSSEChannel *> *_sseChannels;  // One per connected /events client. Accessed only on _sseQueue.
    dispatch_queue_t _sseQueue;
    BOOL _listenerRunning;           // Serialized with the SSE toggle under @synchronized(self).
    BOOL _sseAcceptingChannels;      // Owned by _sseQueue. YES only between -start and -stop, while SSE is enabled.
    NSDate *_lastSSERefusalLogDate;  // Owned by _sseQueue. Rate-limits the "at capacity" warning.
    dispatch_source_t _heartbeatTimer;
    BOOL _heartbeatSuspended;  // Owned by _sseQueue (except in -dealloc). Keeps suspend/resume balanced.
    NSOperationQueue *_filePresenterQueue;
    NSMutableSet<NSString *> *_pendingChangedPaths;
    NSTimer *_changeCoalescingTimer;
    NSDate *_firstPendingChangeDate;  // Main thread only, alongside _changeCoalescingTimer.
    BOOL _filePresenterRegistered;
    NSObject *_fileOperationLock;  // Serializes "pick a unique path, then create it" against concurrent requests.
    NSObject *_resumableStoreLock;
    WSKResumableUploadStore *_resumableStore;
    NSString *_resumableStoreDirectory;
    NSString *_resumableStoreRoot;
    NSTimeInterval _resumableStoreTimeout;
    dev_t _resumableStoreRootDevice;
    ino_t _resumableStoreRootInode;
    dispatch_source_t _resumableCleanupTimer;
}

@dynamic delegate;

@synthesize serverSentEventsEnabled = _serverSentEventsEnabled;

- (instancetype)initWithUploadDirectory:(NSString *)path {
    if ((self = [super init])) {
        // SwiftPM copies the web assets into the package's own resource bundle rather than
        // into the consumer's main bundle, and for a statically linked target
        // +bundleForClass: returns the main bundle — so the generated accessor is the only
        // thing that finds them there. Every other distribution (the framework, or the sources
        // added by hand) keeps the bundle alongside the class.
#ifdef SWIFT_PACKAGE
        NSBundle *const ownerBundle = SWIFTPM_MODULE_BUNDLE;
#else
        NSBundle *const ownerBundle = [NSBundle bundleForClass:[WSKWebUploader class]];
#endif
        NSString *const bundlePath = [ownerBundle pathForResource:@"WSKWebUploader" ofType:@"bundle"];

        if (bundlePath == nil) {
            return nil;
        }

        NSBundle *const siteBundle = [NSBundle bundleWithPath:bundlePath];

        if (siteBundle == nil) {
            return nil;
        }

        // Standardize once, so the root has no trailing separator and no "." components:
        // client-facing relative paths are derived by chopping _uploadDirectory.length off
        // an absolute path, which silently produces the wrong answer for "/Docs/" and can
        // raise NSRangeException for a pathological run of separators.
        _uploadDirectory = [[path stringByStandardizingPath] copy];

        // Resolved once, here, because every path handed to -_relativePathForAbsolutePath: has
        // been through realpath(3) while this one has only been standardized, and the two
        // disagree far more often than "an unusual symlink" suggests — see that method.
        char resolvedBuffer[PATH_MAX];

        // -fileSystemRepresentation RAISES for an empty or NUL-bearing receiver, and this line was
        // added without that guard — re-opening, three files from the comment explaining it, the
        // exact class the WSKFileResponse fix had just closed. Fifth recurrence of this codebase's
        // most repeated defect. Leaving _resolvedUploadDirectory nil is already handled: the reader
        // falls back to _uploadDirectory.
        if ((_uploadDirectory.length > 0) && !WSKPathContainsNULByte(_uploadDirectory) &&
            (realpath([_uploadDirectory fileSystemRepresentation], resolvedBuffer) != NULL)) {
            _resolvedUploadDirectory = [[[NSFileManager defaultManager] stringWithFileSystemRepresentation:resolvedBuffer length:strlen(resolvedBuffer)] copy];
        }
        _serverSentEventsEnabled = YES;
        _sseChannels = [NSMutableArray array];
        _sseQueue = dispatch_queue_create("com.gcdwebuploader.sse", DISPATCH_QUEUE_SERIAL);
        _pendingChangedPaths = [NSMutableSet set];
        _fileOperationLock = [[NSObject alloc] init];
        _resumableStoreLock = [[NSObject alloc] init];
        _resumableUploadTimeout = 24 * 60 * 60;
        _filePresenterQueue = [[NSOperationQueue alloc] init];
        _filePresenterQueue.maxConcurrentOperationCount = 1;
        [self _createHeartbeatTimer];
#if TARGET_OS_IPHONE
        // Never wait on UIKit from an HTTP worker. Queue this before a
        // background caller can start the listener on the main thread.
        if (NSThread.isMainThread) {
            self.deviceName = UIDevice.currentDevice.name;
        } else {
            __weak WSKWebUploader *const weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                weakSelf.deviceName = UIDevice.currentDevice.name;
            });
        }
#endif
        WSKWebUploader *const __unsafe_unretained server = self;

        // Resource files. cacheAge:0 sends "Cache-Control: no-cache" so browsers
        // revalidate (via ETag/Last-Modified) on every load instead of caching for
        // an hour. Unchanged files still return a cheap 304, but after an app
        // update the rebuilt bundle changes each file's ETag, so the new assets
        // (e.g. index.js) are picked up immediately rather than served stale.
        // Registered FIRST so it is matched LAST (handlers insert at index 0, so registration order
        // is reverse match order). An unclaimed GET answers 404 rather than the 501 the server
        // gives when nothing matches at all — 501 is a statement about the METHOD, wrong for
        // "/favicon.ico". GET only, so no other method's status changes.
        [self
            addHandlerWithMatchBlock:^WSKRequest *(NSString *requestMethod, NSURL *requestURL, NSDictionary<NSString *, NSString *> *requestHeaders, NSString *urlPath, NSDictionary<NSString *, NSString *> *urlQuery) {
                if (![requestMethod isEqualToString:@"GET"]) {
                    return nil;
                }

                return [[WSKRequest alloc] initWithMethod:requestMethod url:requestURL headers:requestHeaders path:urlPath query:urlQuery];
            }
            processBlock:^WSKResponse *(WSKRequest *request) {
                return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"\"%@\" does not exist", request.path];
            }];

        // Only the three asset directories the page loads, never the bundle ROOT — that exposed
        // index.html raw, without the framing headers the page handler sets, so framing
        // "/index.html" defeated the clickjacking defence entirely. Excluding it by path does not
        // hold: the base-path handler normalizes, so "/./index.html" and "/x/../index.html" still
        // reached the raw file (both verified). An exact path is never a containment boundary;
        // serving only what the page asks for leaves no spelling to find.
        for (NSString *const assetDirectory in @[@"css", @"js", @"fonts"]) {
            [self addGETHandlerForBasePath:[NSString stringWithFormat:@"/%@/", assetDirectory]
                             directoryPath:[(NSString *)[siteBundle resourcePath] stringByAppendingPathComponent:assetDirectory]
                             indexFilename:nil
                                  cacheAge:0
                        allowRangeRequests:NO];
        }

        // Web page
        WSKProcessBlock const servePage = ^WSKResponse *(WSKRequest *request) {
#if TARGET_OS_IPHONE
            NSString *const device = server.deviceName;
#else
            NSString *const device = [[NSHost currentHost] localizedName];
#endif
            NSString *title = server.title;

            if (title == nil) {
                title = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleDisplayName"];

                if (title == nil) {
                    title = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleName"];
                }

#if !TARGET_OS_IPHONE

                if (title == nil) {
                    title = [[NSProcessInfo processInfo] processName];
                }

#endif
            }

            NSString *header = server.header;

            if (header == nil) {
                header = title;
            }

            NSString *prologue = server.prologue;

            if (prologue == nil) {
                prologue = [siteBundle localizedStringForKey:@"PROLOGUE" value:@"" table:nil];
            }

            NSString *epilogue = server.epilogue;

            if (epilogue == nil) {
                epilogue = [siteBundle localizedStringForKey:@"EPILOGUE" value:@"" table:nil];
            }

            NSString *footer = server.footer;

            if (footer == nil) {
                NSString *name = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleDisplayName"];

                if (name == nil) {
                    name = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleName"];
                }

                NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
#if !TARGET_OS_IPHONE

                if (!name && !version) {
                    name = @"OS X";
                    version = [[NSProcessInfo processInfo] operatingSystemVersionString];
                }

#endif
                footer = [NSString stringWithFormat:[siteBundle localizedStringForKey:@"FOOTER_FORMAT" value:@"" table:nil], name, version];
            }

            // Every value must be non-nil: a nil in a dictionary literal raises
            // NSInvalidArgumentException, which would abort the app on "GET /".
            // Both sources can legitimately be nil — -[NSHost localizedName] for a
            // host with no resolvable name, and the bundle keys for a bundle that
            // declares neither a display name nor a name.
            WSKDataResponse *const response =
                [WSKDataResponse responseWithHTMLTemplate:(NSString *)[siteBundle pathForResource:@"index" ofType:@"html"]
                                                variables:@{
                                                    @"device": _JavaScriptStringLiteral(device),  // Substituted into a JS string literal, which supplies its own quotes.
                                                    @"assets": _AssetVersion(siteBundle),
                                                    @"title": title ? title : @"",
                                                    @"header": header ? header : @"",
                                                    @"prologue": prologue ? prologue : @"",
                                                    @"epilogue": epilogue ? epilogue : @"",
                                                    @"footer": footer ? footer : @""
                                                }];

            // The UI's delete and move buttons are worth clickjacking —
            // and the "#/path" fragment even lets an attacker aim the framed page
            // at a chosen folder — so refuse to be framed at all. Only
            // "frame-ancestors" is set: a full CSP would have to allow
            // "unsafe-eval", because the bundled tmpl.min.js compiles its
            // templates with "new Function".
            [response setValue:@"DENY" forAdditionalHeader:@"X-Frame-Options"];
            [response setValue:@"frame-ancestors 'none'" forAdditionalHeader:@"Content-Security-Policy"];
            [response setValue:@"nosniff" forAdditionalHeader:@"X-Content-Type-Options"];
            return response;
        };

        [self addHandlerForMethod:@"GET" path:@"/" requestClass:[WSKRequest class] processBlock:servePage];
        // Convenience only — "/index.html" is the obvious thing to type. It is *not* what keeps
        // the raw template unreachable: that is the scoped asset handlers above, because an
        // exact path like this one is not a containment boundary ("/./index.html" does not
        // match it).
        [self addHandlerForMethod:@"GET" path:@"/index.html" requestClass:[WSKRequest class] processBlock:servePage];

        // File listing
        [self addHandlerForMethod:@"GET"
                             path:@"/list"
                     requestClass:[WSKRequest class]
                     processBlock:^WSKResponse *(WSKRequest *request) {
                         return [server listDirectory:request];
                     }];

        // File download
        [self addHandlerForMethod:@"GET"
                             path:@"/download"
                     requestClass:[WSKRequest class]
                     processBlock:^WSKResponse *(WSKRequest *request) {
                         return [server downloadFile:request];
                     }];

        // Inline media, for an interface that shows pictures rather than listing them. Separate
        // from /download rather than a flag on it: "always an attachment" and "always inert and
        // inline" are each defensible in one sentence, where one endpoint with a switch has a
        // wrong setting to reach.
        [self addHandlerForMethod:@"GET"
                             path:@"/preview"
                     requestClass:[WSKRequest class]
                     processBlock:^WSKResponse *(WSKRequest *request) {
                         return [server previewFile:request];
                     }];

        // File upload
        [self addHandlerForMethod:@"POST"
                             path:@"/upload"
                     requestClass:[WSKMultiPartFormRequest class]
                     processBlock:^WSKResponse *(WSKRequest *request) {
                         return [server uploadFile:(WSKMultiPartFormRequest *)request];
                     }];

        // Session HEAD requests are normally mapped to GET by the core. Preserve
        // that option for the rest of the uploader; the store checks isVirtualHEAD.
        [self
            addHandlerWithMatchBlock:^WSKRequest *(NSString *method, NSURL *URL, NSDictionary<NSString *, NSString *> *headers, NSString *requestPath, NSDictionary<NSString *, NSString *> *query) {
                if (![requestPath isEqualToString:@"/uploads"] && ![requestPath hasPrefix:@"/uploads/"]) {
                    return nil;
                }
                return [[WSKResumableFileRequest alloc] initWithMethod:method url:URL headers:headers path:requestPath query:query];
            }
            processBlock:^WSKResponse *(WSKRequest *request) {
                return [server _resumableUpload:request];
            }];

        // File and folder moving
        [self addHandlerForMethod:@"POST"
                             path:@"/move"
                     requestClass:[WSKURLEncodedFormRequest class]
                     processBlock:^WSKResponse *(WSKRequest *request) {
                         return [server moveItem:(WSKURLEncodedFormRequest *)request];
                     }];

        // File and folder deletion
        [self addHandlerForMethod:@"POST"
                             path:@"/delete"
                     requestClass:[WSKURLEncodedFormRequest class]
                     processBlock:^WSKResponse *(WSKRequest *request) {
                         return [server deleteItem:(WSKURLEncodedFormRequest *)request];
                     }];

        // Directory creation
        [self addHandlerForMethod:@"POST"
                             path:@"/create"
                     requestClass:[WSKURLEncodedFormRequest class]
                     processBlock:^WSKResponse *(WSKRequest *request) {
                         return [server createDirectory:(WSKURLEncodedFormRequest *)request];
                     }];

        // Server-Sent Events endpoint
        [self addHandlerForMethod:@"GET"
                             path:@"/events"
                     requestClass:[WSKRequest class]
                asyncProcessBlock:^(WSKRequest *request, WSKCompletionBlock completionBlock) {
                    if (!server.serverSentEventsEnabled) {
                        completionBlock([WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"SSE not enabled"]);
                        return;
                    }

                    // A mapped HEAD never reads the body, so registering a channel for one
                    // hands out a slot that no client will ever hold or release: it is only
                    // recovered by the heartbeat reaper, two ticks later. Sixteen HEADs — which
                    // cost the sender nothing, since each request *completes* and frees its
                    // connection slot immediately — therefore deny live updates to every real
                    // client for ~30s, and repeating them sustains that indefinitely. The
                    // Sec-Fetch-* checks below do not help: they are about which origin is
                    // asking, and this costs nothing to ask from anywhere on the network.
                    // A bodiless reply is the right answer to HEAD regardless.
                    if (request.isVirtualHEAD) {
                        completionBlock([WSKDataResponse responseWithData:[NSData data] contentType:@"text/event-stream"]);
                        return;
                    }

                    // The same rule the mutating endpoints use. Without it this endpoint is
                    // the one place a cross-origin page can still reach: the Sec-Fetch-*
                    // checks below fail *open* when the headers are absent, and they are
                    // absent on every browser predating them (Safari < 16.4, Firefox < 90).
                    // Such a browser can hold every channel from any origin.
                    WSKResponse *const crossOrigin = [server _rejectIfCrossOrigin:request];

                    if (crossOrigin) {
                        completionBlock(crossOrigin);
                        return;
                    }

                    // An SSE stream never ends by itself and there are only
                    // kMaxSSEChannels slots, so any page that can merely *open* this URL
                    // as a subresource — "new Image().src = 'http://host:port/events'",
                    // twenty times over, from any origin — pins every slot and silently
                    // kills live updates for the real user. EventSource always sends
                    // "Accept: text/event-stream", and browsers that send Sec-Fetch-Dest
                    // label it "empty"; both are forbidden header names, so page script
                    // cannot forge them onto an <img>/<script>/<link> load. Non-browser
                    // clients send no Sec-Fetch-* at all and are unaffected.
                    //
                    // "Accept" alone is not sufficient: fetch(url, {mode: 'no-cors'})
                    // may set it, so a page can request this URL cross-origin without a
                    // preflight and without ever reading the reply — which is all that
                    // is needed to hold the slot. Sec-Fetch-Mode and Sec-Fetch-Site
                    // close that: EventSource is always a cors-mode fetch, and the
                    // page's own EventSource is same-origin, whereas a no-cors fetch is
                    // labelled "no-cors" and cross-site by the browser itself.
                    NSString *const accept = request.headers[@"Accept"];
                    NSString *const fetchDest = request.headers[@"Sec-Fetch-Dest"];
                    NSString *const fetchMode = request.headers[@"Sec-Fetch-Mode"];
                    NSString *const fetchSite = request.headers[@"Sec-Fetch-Site"];

                    if (!_AcceptsEventStream(accept) ||
                        (fetchDest.length && ([fetchDest caseInsensitiveCompare:@"empty"] != NSOrderedSame)) ||
                        (fetchMode.length && ([fetchMode caseInsensitiveCompare:@"cors"] != NSOrderedSame)) ||
                        (fetchSite.length && ([fetchSite caseInsensitiveCompare:@"same-origin"] != NSOrderedSame))) {
                        completionBlock([WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotAcceptable message:@"This endpoint only serves \"text/event-stream\" requests"]);
                        return;
                    }

                    // Each connection gets its own channel, which buffers events so that
                    // nothing is dropped in the window between WSKWebServer consuming one
                    // reader and asking for the next (its streaming API is a ping-pong).
                    WSKWebUploaderSSEChannel *const channel = [[WSKWebUploaderSSEChannel alloc] init];
                    dispatch_async(server->_sseQueue, ^{
                        // Decide on the SSE queue, which owns _sseAcceptingChannels and
                        // _sseChannels: the server may have been stopped (or SSE disabled)
                        // between the check above and now, and a channel added after that
                        // cleanup would never be serviced or reaped again — the heartbeat
                        // that would reap it is gone too — stranding the connection on a
                        // parked reader forever. Answering here instead ends it cleanly.
                        if (!server->_sseAcceptingChannels) {
                            [channel close];
                            completionBlock([WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"SSE not enabled"]);
                            return;
                        }

                        if (server->_sseChannels.count >= kMaxSSEChannels) {
                            // At the cap: refuse rather than pin another connection slot. The
                            // browser's EventSource reconnects on its own, so a client that
                            // loses the race recovers once a slot frees up — but tell it to
                            // wait, and do not log once per attempt while it waits.
                            NSDate *const now = [NSDate date];

                            if ((server->_lastSSERefusalLogDate == nil) || ([now timeIntervalSinceDate:server->_lastSSERefusalLogDate] >= kSSERefusalLogInterval)) {
                                server->_lastSSERefusalLogDate = now;
                                [server logWarning:@"Refused a Server-Sent Events connection: already streaming to the maximum of %lu clients", (unsigned long)kMaxSSEChannels];
                            }

                            [channel close];
                            completionBlock([WSKDataResponse responseWithData:(NSData *)[kSSERefusedStreamBody dataUsingEncoding:NSUTF8StringEncoding] contentType:@"text/event-stream"]);
                            return;
                        }

                        [server->_sseChannels addObject:channel];
                        // Buffered now, delivered as the stream's first chunk: undoes the
                        // back-off above for a client that was refused on an earlier attempt.
                        [channel enqueueData:(NSData *)[kSSEAcceptedStreamPreamble dataUsingEncoding:NSUTF8StringEncoding]];

                        WSKWebUploaderSSEResponse *response =
                            [WSKWebUploaderSSEResponse responseWithContentType:@"text/event-stream"
                                                              asyncStreamBlock:^(WSKBodyReaderCompletionBlock dataBlock) {
                                                                  dispatch_async(server->_sseQueue, ^{
                                                                      [channel parkReader:^(NSData *data) {
                                                                          dataBlock(data, nil);
                                                                      }];
                                                                  });
                                                              }];
                        // Let the channel die with the connection rather than waiting for
                        // the reaper to notice. The reaper stays as the backstop for a
                        // client that is merely silent — this only fires when the body
                        // write chain has actually ended. Weak, because the response
                        // outlives nothing but must not keep the uploader alive; the
                        // handler's own capture is __unsafe_unretained.
                        __weak WSKWebUploader *const weakServer = server;
                        response.onClose = ^{
                            WSKWebUploader *const strongServer = weakServer;

                            if (strongServer == nil) {
                                return;
                            }

                            dispatch_async(strongServer->_sseQueue, ^{
                                [strongServer->_sseChannels removeObject:channel];
                                [channel close];  // Completes any parked reader; harmless if already closed.
                            });
                        };
                        response.cacheControlMaxAge = 0;
                        [response setValue:@"no-cache" forAdditionalHeader:@"Cache-Control"];
                        // No "Connection: keep-alive" here: it would overwrite the connection
                        // layer's "Connection: Close", and WSKWebServer never reads a second
                        // request off a connection, so advertising keep-alive is a lie.
                        completionBlock(response);
                    });
                }];
    }

    return self;
}

- (void)_createHeartbeatTimer {
    _heartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _sseQueue);
    dispatch_source_set_timer(_heartbeatTimer,
                              dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC),
                              15 * NSEC_PER_SEC,
                              1 * NSEC_PER_SEC);
    __weak WSKWebUploader *weakSelf = self;
    dispatch_source_set_event_handler(_heartbeatTimer, ^{
        [weakSelf _sendHeartbeat];
    });
    // Deliberately left suspended (the state a new dispatch source starts in). The
    // heartbeat only has work to do between -start and -stop; resuming it here would wake
    // the process every 15 seconds for the whole lifetime of an uploader that is merely
    // alive. -_updateLiveUpdates arms and disarms it.
    _heartbeatSuspended = YES;
}

// The NSFilePresenter registration participates in system-wide file coordination,
// so it is only installed while SSE is enabled. Guarded so add/remove stay balanced.
- (void)_registerFilePresenter {
    @synchronized(self) {
        if (!_filePresenterRegistered) {
            [NSFileCoordinator addFilePresenter:self];
            _filePresenterRegistered = YES;
        }
    }
}

- (void)_unregisterFilePresenter {
    @synchronized(self) {
        if (_filePresenterRegistered) {
            [NSFileCoordinator removeFilePresenter:self];
            _filePresenterRegistered = NO;
        }
    }
}

// Called under @synchronized(self) on a listener transition or SSE toggle.
// Never query -isRunning here: the listener already owns the server state queue.
- (void)_updateLiveUpdates {
    BOOL const enabled = _listenerRunning && _serverSentEventsEnabled;
    if (enabled) {
        [self _registerFilePresenter];
    } else {
        [self _unregisterFilePresenter];
    }
    dispatch_async(_sseQueue, ^{
        // Admission, draining and timer changes have a single ordering. Closing
        // wakes parked readers so a stopped listener doesn't retain connections.
        self->_sseAcceptingChannels = enabled;
        if (!enabled) {
            for (WSKWebUploaderSSEChannel *channel in self->_sseChannels) {
                [channel close];
            }
            [self->_sseChannels removeAllObjects];
        }
        if (self->_heartbeatSuspended == enabled) {
            self->_heartbeatSuspended = !enabled;
            if (enabled) {
                dispatch_resume(self->_heartbeatTimer);
            } else {
                dispatch_suspend(self->_heartbeatTimer);
            }
        }
    });
}

- (BOOL)serverSentEventsEnabled {
    @synchronized(self) {
        return _serverSentEventsEnabled;
    }
}

- (void)setServerSentEventsEnabled:(BOOL)enabled {
    @synchronized(self) {
        if (_serverSentEventsEnabled != enabled) {
            _serverSentEventsEnabled = enabled;
            [self _updateLiveUpdates];
        }
    }
}

- (BOOL)startWithOptions:(NSDictionary<NSString *, id> *)options error:(NSError **)error {
    if (!isfinite(_resumableUploadTimeout) || _resumableUploadTimeout <= 0) {
        if (error) {
            *error = [NSError errorWithDomain:kWSKErrorDomain code:-1 userInfo:@{NSLocalizedDescriptionKey: @"Resumable upload lifetime must be finite and positive"}];
        }
        return NO;
    }
    return [super startWithOptions:options error:error];
}

// Resolve the current root for each store selection. A retargeted share gets a
// different default store; partials for the previous root cannot publish into it.
- (nullable NSString *)_resumableStorageDirectoryForRoot:(NSString *)root {
    NSString *directory = self.resumableUploadDirectory;
    if (!directory && root) {
        NSString *const cache = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        NSData *const identity = [root dataUsingEncoding:NSUTF8StringEncoding];
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(identity.bytes, (CC_LONG)identity.length, digest);
        NSMutableString *const key = [NSMutableString string];
        for (NSUInteger i = 0; i < sizeof(digest); i++) {
            [key appendFormat:@"%02x", digest[i]];
        }
        directory = [[cache stringByAppendingPathComponent:@"WebServerKit/ResumableUploads"] stringByAppendingPathComponent:key];
        // A host may share its home/cache directory. Prefer the system temporary
        // directory in that case; the store still verifies canonical containment.
        if (WSKResolvedPathIsWithinDirectory(cache, root) || WSKResolvedPathIsWithinDirectory(directory, root)) {
            directory = [[NSTemporaryDirectory() stringByAppendingPathComponent:@"WebServerKit-ResumableUploads"] stringByAppendingPathComponent:key];
        }
    }
    return directory;
}

- (nullable WSKResumableUploadStore *)_uploadStoreCreatingIfNeeded:(BOOL)create uploadRoot:(NSString *_Nullable *_Nullable)uploadRoot {
    BOOL hidden = NO;
    NSString *const root = [self _resolvedPathForRelativePath:@"/" hidden:&hidden];
    NSString *const directory = [self _resumableStorageDirectoryForRoot:root];
    if (!root || !directory.length || WSKPathContainsNULByte(directory) || !isfinite(_resumableUploadTimeout) || _resumableUploadTimeout <= 0) {
        return nil;
    }
    struct stat rootInfo;
    if (lstat(root.fileSystemRepresentation, &rootInfo) != 0 || !S_ISDIR(rootInfo.st_mode)) {
        return nil;
    }
    @synchronized(_resumableStoreLock) {
        if (_resumableStoreRootDevice != rootInfo.st_dev || _resumableStoreRootInode != rootInfo.st_ino || ![_resumableStoreDirectory isEqualToString:directory] || ![_resumableStoreRoot isEqualToString:root] || islessgreater(_resumableStoreTimeout, _resumableUploadTimeout)) {
            _resumableStore = nil;
        }
        if (!_resumableStore && (create || [[NSFileManager defaultManager] fileExistsAtPath:directory])) {
            _resumableStore = [[WSKResumableUploadStore alloc] initWithDirectory:directory uploadDirectory:root expirationInterval:_resumableUploadTimeout];
            _resumableStoreDirectory = [directory copy];
            _resumableStoreRoot = [root copy];
            _resumableStoreTimeout = _resumableUploadTimeout;
            _resumableStoreRootDevice = rootInfo.st_dev;
            _resumableStoreRootInode = rootInfo.st_ino;
        }
        if (uploadRoot) {
            *uploadRoot = _resumableStoreRoot;
        }
        return _resumableStore;
    }
}

- (void)_startResumableCleanup {
    @synchronized(_resumableStoreLock) {
        if (_resumableCleanupTimer) {
            return;
        }
        // Weak capture avoids keeping an abandoned server alive. No file or socket
        // descriptor is retained by the store between operations. Access also reaps,
        // so suspension of this timer never grants an expired session more life.
        _resumableCleanupTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(_resumableCleanupTimer, DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC, NSEC_PER_SEC);
        __weak WSKWebUploader *const weakSelf = self;
        dispatch_source_set_event_handler(_resumableCleanupTimer, ^{
            WSKWebUploader *const strongSelf = weakSelf;
            if (!strongSelf) {
                return;
            }
            WSKResumableUploadStore *const store = [strongSelf _uploadStoreCreatingIfNeeded:NO uploadRoot:NULL];
            [store cleanupExpiredUploads];
        });
        dispatch_resume(_resumableCleanupTimer);
    }
}

- (void)listenerRunningDidChange:(BOOL)running {
    [super listenerRunningDidChange:running];
    @synchronized(self) {
        _listenerRunning = running;
        [self _updateLiveUpdates];
    }
    if (running) {
        [self _startResumableCleanup];
    } else {
        @synchronized(_resumableStoreLock) {
            if (_resumableCleanupTimer) {
                dispatch_source_cancel(_resumableCleanupTimer);
                _resumableCleanupTimer = nil;
            }
        }
    }
}

#pragma mark - NSFilePresenter

- (NSURL *)presentedItemURL {
    // The RESOLVED path, not the standardized one. NSFileCoordinator matches a presenter against
    // the canonical path of the item that changed, so registering under a spelling that reaches
    // the share through a symlink registers for a path no change is ever reported against: a
    // symlinked share received NOT FEWER events but ZERO, against 8 on an identical real-path
    // control in the same process. That is the uploader's entire external-change feature silently
    // absent for a deployment whose share is a link — which is an ordinary way to publish one.
    //
    // This is the SAME rule as -_relativePathForAbsolutePath: and -presentedSubitemDidChangeAtURL:
    // (compare resolved against resolved), at the third site that did not have it. Note the
    // asymmetry that hid it: those two are handed a realpath'd argument and had to resolve their
    // OWN root to match it, whereas this method is the one that hands a root OUT, so nothing
    // downstream could compensate.
    //
    // Stability matters here in a way it does not there: NSFilePresenter requires this URL not to
    // change while registered, so it deliberately reads the ONCE-captured _resolvedUploadDirectory
    // and must not re-resolve per call.
    return [NSURL fileURLWithPath:(_resolvedUploadDirectory ? _resolvedUploadDirectory : _uploadDirectory)];
}

- (NSOperationQueue *)presentedItemOperationQueue {
    return _filePresenterQueue;
}

- (void)presentedSubitemDidChangeAtURL:(NSURL *)url {
    if (!self.serverSentEventsEnabled) {
        return;
    }

    // Convert to a relative path. Resolve symlinks on both sides first: the URL
    // handed to us can be rooted at /private/var while _uploadDirectory is /var
    // (or vice-versa), and a raw hasPrefix: would then miss and report every
    // change as the root directory.
    NSString *base = [[[NSURL fileURLWithPath:_uploadDirectory] URLByResolvingSymlinksInPath] path];
    NSString *absolutePath = [[url URLByResolvingSymlinksInPath] path];
    NSString *relativePath = @"/";
    if ([absolutePath isEqualToString:base]) {
        relativePath = @"/";
    } else if ([absolutePath hasPrefix:[base stringByAppendingString:@"/"]]) {
        relativePath = [absolutePath substringFromIndex:base.length];
    }

    // Get the directory containing the changed item
    NSString *changedDirectory = [relativePath stringByDeletingLastPathComponent];
    if (changedDirectory.length == 0 || ![changedDirectory hasPrefix:@"/"]) {
        changedDirectory = @"/";
    }
    if (![changedDirectory hasSuffix:@"/"]) {
        changedDirectory = [changedDirectory stringByAppendingString:@"/"];
    }

    @synchronized(_pendingChangedPaths) {
        [_pendingChangedPaths addObject:changedDirectory];
    }

    // Coalesce rapid changes with a short timer. Use the block-based API capturing
    // a weak reference so the scheduled timer never retains self — a target:self
    // timer would keep self alive (and, under continuous file activity, perpetually
    // renew that retain), preventing deterministic teardown.
    __weak WSKWebUploader *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        WSKWebUploader *const strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        // Debouncing alone has no ceiling: sustained activity (a large copy, an app
        // rewriting files in a loop) pushes the deadline out on every callback, so
        // clients would never be told anything changed. Once the oldest pending change
        // has waited long enough, stop rescheduling and let the armed timer fire.
        NSDate *const now = [NSDate date];
        if (strongSelf->_firstPendingChangeDate == nil) {
            strongSelf->_firstPendingChangeDate = now;
        } else if ([now timeIntervalSinceDate:strongSelf->_firstPendingChangeDate] >= kChangeCoalescingMaxDelay) {
            return;
        }
        [strongSelf->_changeCoalescingTimer invalidate];
        strongSelf->_changeCoalescingTimer = [NSTimer scheduledTimerWithTimeInterval:kChangeCoalescingInterval
                                                                             repeats:NO
                                                                               block:^(NSTimer *timer) {
                                                                                   [weakSelf _flushPendingChanges];
                                                                               }];
    });
}

// Called from the coalescing timer, i.e. on the main run loop.
- (void)_flushPendingChanges {
    _changeCoalescingTimer = nil;
    _firstPendingChangeDate = nil;  // The next change opens a fresh coalescing window.

    NSSet *paths;
    @synchronized(_pendingChangedPaths) {
        paths = [_pendingChangedPaths copy];
        [_pendingChangedPaths removeAllObjects];
    }

    for (NSString *path in paths) {
        [self _broadcastSSEEvent:@"change" data:@{@"type": @"external", @"path": path}];
    }
}

// Runs on _sseQueue (the heartbeat timer targets it). Reaps dead connections and
// pushes a keep-alive comment to the survivors. A live client always re-parks a
// reader shortly after each delivery, so a channel that has no parked reader AND
// still holds buffered data we handed it earlier is treated as gone.
- (void)_sendHeartbeat {
    if (!self.serverSentEventsEnabled) {
        return;
    }
    NSMutableArray<WSKWebUploaderSSEChannel *> *const live = [NSMutableArray arrayWithCapacity:_sseChannels.count];
    for (WSKWebUploaderSSEChannel *channel in _sseChannels) {
        if (channel.hasParkedReader) {
            channel.idleHeartbeats = 0;  // A reader is waiting: alive.
        } else {
            // No reader waiting since we last serviced it. A live client re-parks
            // within milliseconds of each delivery, so tolerate a single transient
            // miss (e.g. a socket write completing across a heartbeat boundary) and
            // only reap after two consecutive idle heartbeats.
            channel.idleHeartbeats += 1;
            if (channel.idleHeartbeats >= 2) {
                // Stopped reading: reap. Close so that a connection that is
                // merely slow (not dead) gets end-of-stream when it re-parks,
                // instead of parking forever on a channel we no longer service.
                [channel close];
                continue;
            }
        }
        [live addObject:channel];
    }
    _sseChannels = live;

    NSData *const heartbeat = [@":heartbeat\n\n" dataUsingEncoding:NSUTF8StringEncoding];
    for (WSKWebUploaderSSEChannel *channel in _sseChannels) {
        [channel enqueueData:heartbeat];
    }
}

- (void)_broadcastSSEEvent:(NSString *)eventType data:(NSDictionary *)data {
    if (!self.serverSentEventsEnabled) {
        return;
    }
    NSError *error = nil;
    NSData *const jsonData = [NSJSONSerialization dataWithJSONObject:data options:0 error:&error];
    NSString *const json = jsonData ? [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] : nil;

    if (json == nil) {
        // Formatting a nil payload yields the literal "data: (null)", on which the
        // browser's JSON.parse throws — killing the listener rather than losing one event.
        [self logError:@"Failed serializing Server-Sent Event \"%@\": %@", eventType, error];
        return;
    }

    NSString *const sseMessage = [NSString stringWithFormat:@"event: %@\ndata: %@\n\n", eventType, json];
    NSData *const messageData = [sseMessage dataUsingEncoding:NSUTF8StringEncoding];

    dispatch_async(_sseQueue, ^{
        for (WSKWebUploaderSSEChannel *channel in self->_sseChannels) {
            [channel enqueueData:messageData];
        }
    });
}

- (void)dealloc {
    if (_resumableCleanupTimer) {
        dispatch_source_cancel(_resumableCleanupTimer);
    }
    if (_heartbeatTimer) {
        // libdispatch traps on the release of a suspended object, and the timer spends
        // most of its life suspended, so resume it before letting go. Reading the flag
        // directly is safe here: every block that writes it retains self, so none can
        // still be in flight once -dealloc runs.
        if (_heartbeatSuspended) {
            _heartbeatSuspended = NO;
            dispatch_resume(_heartbeatTimer);
        }

        dispatch_source_cancel(_heartbeatTimer);
    }
    [self _unregisterFilePresenter];
    // -invalidate must be sent from the thread that scheduled the timer (here, the main
    // run loop) but -dealloc runs wherever the last release happened. The timer holds no
    // strong reference back to us — it captures self weakly — so handing it to the main
    // queue keeps it alive just long enough to be invalidated there.
    NSTimer *const timer = _changeCoalescingTimer;
    _changeCoalescingTimer = nil;
    if (timer) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [timer invalidate];
        });
    }
}

@end

@implementation WSKWebUploader (Methods)

- (BOOL)_checkFileExtension:(NSString *)fileName {
    return WSKNamePassesExtensionAllowList(fileName, self.allowedFileExtensions);
}

// Both names an entry presents must satisfy the allow-list; see WSKEntryPassesExtensionAllowList.
// An absent or identical resolved name reduces to the single-name rule.
- (BOOL)_checkFileExtensionForName:(NSString *)namedName resolvedName:(nullable NSString *)resolvedName {
    return WSKEntryPassesExtensionAllowList(namedName, resolvedName, self.allowedFileExtensions);
}

// Yields the entry the client NAMED rather than what it points at; see
// WSKNamedEntryPathForRelativePath. Used by the verbs that REMOVE or RELOCATE an entry (DELETE, and
// MOVE on both source and destination), because `rm latest` removes the alias and `mv a latest`
// replaces it; only reads follow a link.
- (nullable NSString *)_namedEntryPathForRelativePath:(NSString *)relativePath hidden:(BOOL *)outHidden {
    return WSKNamedEntryPathForRelativePath(relativePath, _uploadDirectory, _allowHiddenItems, outHidden);
}

// Resolve ONCE, following a final symlink; see WSKResolvedPathForRelativePath. Callers must act on
// the RETURNED path: judging containment with one realpath and hiddenness with another meant two
// observations that need not agree, and a symlink retargeted between them served content from
// outside the share. Hiddenness covers EVERY component, not just the leaf — refusing "/.git" while
// serving "/.git/config" protects nothing.
- (nullable NSString *)_resolvedPathForRelativePath:(NSString *)relativePath hidden:(BOOL *)outHidden {
    return WSKResolvedPathForRelativePath(relativePath, _uploadDirectory, _allowHiddenItems, outHidden);
}

// Map an absolute path inside the share back to the client-facing relative path used in
// SSE events. Chopping _uploadDirectory.length off the front assumes the root carries no
// trailing separator — -initWithUploadDirectory: standardizes it so that holds — but stay
// defensive: a mismatch would otherwise yield a path the browser cannot match against the
// folder it is viewing, or run off the end of the string.
- (NSString *)_relativePathForAbsolutePath:(NSString *)absolutePath {
    // Every caller hands over a path that has been through realpath(3), while _uploadDirectory
    // has only been -stringByStandardizingPath'd — and those disagree for any share reached
    // through a symlinked ancestor. That is NOT an exotic case: it is every share under
    // NSTemporaryDirectory(), where "/var" is a symlink to "/private/var" that neither
    // -stringByStandardizingPath nor -stringByResolvingSymlinksInPath expands. The prefix test
    // then failed and the fallback fired, so a change event named "/" — or "//" for a create,
    // which appends its own separator — and the browser, which only reloads when the changed
    // directory matches the folder it is viewing, silently stopped updating for every subfolder.
    //
    // -presentedSubitemDidChangeAtURL: already resolved both sides before comparing. This is the
    // same rule at the site that did not have it, which is this codebase's signature defect.
    NSString *const resolvedRoot = _resolvedUploadDirectory ? _resolvedUploadDirectory : _uploadDirectory;

    // _resolvedUploadDirectory is captured ONCE, at init. If the share's realpath changes under
    // a live server — a symlinked share repointed at a new directory, which is exactly how an
    // atomic publish swaps one — both roots above are stale and every event collapses to "/"
    // again, silently reverting the fix this method exists for. Re-resolving here, LAST and
    // only on a miss, costs one realpath(3) on a path that would otherwise be answered wrongly,
    // and nothing on the common path.
    //
    // Deliberately NOT written back to _resolvedUploadDirectory: these callers run on concurrent
    // connection queues, and -presentedItemURL requires that value to stay put for as long as the
    // presenter is registered.
    NSString *freshRoot = nil;
    char resolvedBuffer[PATH_MAX];

    if ((_uploadDirectory.length > 0) && !WSKPathContainsNULByte(_uploadDirectory) &&
        (realpath([_uploadDirectory fileSystemRepresentation], resolvedBuffer) != NULL)) {
        freshRoot = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:resolvedBuffer length:strlen(resolvedBuffer)];
    }

    for (NSString *const root in @[_uploadDirectory, resolvedRoot, freshRoot ? freshRoot : @""]) {
        if (root.length == 0) {
            continue;
        }

        // The prefix test needs a SEPARATOR BOUNDARY, or a sibling directory whose name merely
        // begins with the share's is mapped INTO the share: with a share at ".../Share", the path
        // ".../Share2/x.txt" answered "/2/x.txt" — a client-facing path naming a file that is not
        // in the share at all, assembled by slicing a name in half. -presentedSubitemDidChangeAtURL:
        // has always compared against root + "/" for this reason; this is the same rule at the
        // sibling site that did not have it.
        //
        // Honest limit: every current caller hands over a path already resolved INSIDE the share,
        // so this was not reachable from the network — it is the function being wrong, not the
        // server. It is fixed because the next caller is the one that would not know.
        if ([absolutePath isEqualToString:root]) {
            return @"/";
        }

        if (![absolutePath hasPrefix:[root hasSuffix:@"/"] ? root : [root stringByAppendingString:@"/"]]) {
            continue;
        }

        NSString *const relativePath = [absolutePath substringFromIndex:root.length];
        return [relativePath hasPrefix:@"/"] ? relativePath : [@"/" stringByAppendingString:relativePath];
    }

    return @"/";
}

// Do two paths name the same file on disk? Compares file resource identifiers (inode +
// volume), so it also catches the case-variant pair "File.txt"/"file.txt" that resolves
// to one file on a case-insensitive volume. Same approach as WSKWebDAVServer's MOVE/COPY.
- (BOOL)_fileAtPath:(NSString *)path1 isSameAsPath:(NSString *)path2 {
    return WSKPathsNameTheSameFile(path1, path2);
}

- (nullable NSString *)_uniquePathForPath:(NSString *)path errorResponse:(WSKResponse **)response {
    NSString *const directory = path.stringByDeletingLastPathComponent;
    NSString *const file = path.lastPathComponent;
    NSString *const extension = file.pathExtension;
    NSString *const suffix = extension.length ? [@"." stringByAppendingString:extension] : @"";
    NSString *base = extension.length ? file.stringByDeletingPathExtension : file;
    NSUInteger index = 0;
    for (;;) {
        // lstat keeps dangling links occupied and asks the destination filesystem
        // how it counts multibyte characters before a path enters the journal.
        struct stat info;
        if (lstat(path.fileSystemRepresentation, &info) == 0) {
            ++index;
        } else if (errno == ENOENT) {
            return path;
        } else if (errno == ENAMETOOLONG) {
            // Shorten only a generated sibling, keeping its extension intact.
            NSUInteger const prefixLength = index && base.length ? [base rangeOfComposedCharacterSequenceAtIndex:base.length - 1].location : 0;
            if (!prefixLength) {
                *response = [WSKErrorResponse responseWithClientError:400 message:@"Destination name is too long"];
                return nil;
            }
            base = [base substringToIndex:prefixLength];
        } else {
            *response = [WSKErrorResponse responseWithServerError:500 message:@"Could not inspect the destination"];
            return nil;
        }
        path = [directory stringByAppendingPathComponent:[base stringByAppendingFormat:@" (%lu)%@", (unsigned long)index, suffix]];
    }
}

- (WSKResponse *)listDirectory:(WSKRequest *)request {
    // Default a missing "path" query parameter to the root. Left nil it survives every
    // check below — WSKNormalizePath(nil) is @"", so the absolute path
    // collapses to the upload directory, which exists and is a directory — and then
    // reaches the per-entry dictionary literals, where
    // -stringByAppendingPathComponent: on a nil receiver yields nil. Inserting nil
    // into a dictionary literal raises NSInvalidArgumentException, and nothing here
    // catches it, so a bare "GET /list" terminated the whole app.
    NSString *const requestedPath = [request query][@"path"];

    if (WSKPathContainsNULByte(requestedPath)) {
        // Refuse rather than let WSKNormalizePath truncate and act on the prefix: the request
        // would then be honoured as something the client did not ask for. "/Keep\0/nonexistent"
        // named nothing and deleted "/Keep"; "/list?path=\0" reached a per-entry dictionary
        // literal with a nil value and terminated the process.
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Path contains a NUL byte"];
    }

    NSString *const relativePath = requestedPath ? requestedPath : @"/";
    NSString *const normalizedPath = WSKNormalizePath(relativePath);
    BOOL isDirectory = NO;

    // Containment is confirmed BEFORE the item is stat'ed. Answering 404-vs-403 from a path
    // that has not been vetted yet makes the status an existence oracle for the whole
    // filesystem: a symlink pointing out of the share answers 403 when its target exists and
    // 404 when it does not, so a client can probe for files it can never read. Same ordering
    // as DAV and as -deleteItem: in this same file.
    BOOL isHidden = NO;
    NSString *const resolvedPath = [self _resolvedPathForRelativePath:relativePath hidden:&isHidden];

    if (resolvedPath == nil) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Listing \"%@\" is not allowed", relativePath];
    }

    if (isHidden) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Listing hidden path \"%@\" is not allowed", relativePath];
    }

    NSString *absolutePath = resolvedPath;

    if (![[NSFileManager defaultManager] fileExistsAtPath:absolutePath isDirectory:&isDirectory]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"\"%@\" does not exist", relativePath];
    }

    if (!isDirectory) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"\"%@\" is not a directory", relativePath];
    }

    // Everything below enumerates the location that was just vetted, not the one the client
    // sent: a resolved path holds no symlinks, so retargeting one cannot redirect it.
    absolutePath = resolvedPath;

    NSError *error = nil;
    NSArray *const contents = [[[NSFileManager defaultManager] contentsOfDirectoryAtPath:absolutePath error:&error] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];

    if (contents == nil) {
        return [WSKErrorResponse responseWithServerError:kWSKHTTPStatusCode_InternalServerError underlyingError:error message:@"Failed listing directory \"%@\"", relativePath];
    }

    NSMutableArray *const array = [NSMutableArray array];

    for (NSString *item in [contents sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        if (_allowHiddenItems || !WSKNameIsHidden(item)) {
            NSString *const itemPath = [absolutePath stringByAppendingPathComponent:item];
            // Classified by what a symlink points at, so the listing describes what is served.
            // The size comes from the classifier's own resolved path — a symlink's unresolved
            // attributes report the length of its target PATH, not the file, and asking the
            // filesystem again with a second, differently-spelled resolution is the
            // two-observations class this codebase keeps refinding.
            NSString *resolvedName = nil;
            NSString *resolvedItemPath = nil;
            NSString *const type = WSKServableFileTypeAtPath(itemPath, _uploadDirectory, _allowHiddenItems, &resolvedName, &resolvedItemPath);
            NSDictionary *const effective = [[NSFileManager defaultManager] attributesOfItemAtPath:(resolvedItemPath ? resolvedItemPath : itemPath) error:NULL];
            NSNumber *const size = effective[NSFileSize];  // Nil if the item vanished between the listing and this stat; must not reach the literal below.

            if ([type isEqualToString:NSFileTypeRegular] && size && [self _checkFileExtensionForName:item resolvedName:resolvedName]) {
                [array addObject:@{
                    @"path": [normalizedPath stringByAppendingPathComponent:item],
                    @"name": item,
                    @"size": size
                }];
            } else if ([type isEqualToString:NSFileTypeDirectory]) {
                [array addObject:@{
                    @"path": [[normalizedPath stringByAppendingPathComponent:item] stringByAppendingString:@"/"],
                    @"name": item
                }];
            }
        }
    }

    return [WSKDataResponse responseWithJSONObject:array];
}

// Types a browser renders but cannot execute. Serving a shared file INLINE puts it in this
// server's own origin, and this interface can delete and move files — so an
// uploaded ".html" served inline is stored XSS against the share. /download forces "attachment"
// for exactly that reason, which is also why it cannot simply be relaxed: <img src="/download?…">
// gets a save dialog instead of a picture.
//
// The list is an allow-list of whole types rather than a deny-list of dangerous ones, because a
// deny-list is wrong the moment a new type is registered. "image/svg+xml" is excluded DELIBERATELY
// and is the reason this is not simply "anything beginning image/": SVG carries script and runs it,
// so an "images are inert" rule admits the one image that is not. PDF is excluded for the same
// reason — it has its own scripting model.
static BOOL _MimeTypeIsInertMedia(NSString *mimeType) {
    NSString *const type = [[mimeType componentsSeparatedByString:@";"].firstObject stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]].lowercaseString;

    if ([type isEqualToString:@"image/svg+xml"]) {
        return NO;
    }

    return [type hasPrefix:@"image/"] || [type hasPrefix:@"audio/"] || [type hasPrefix:@"video/"];
}

- (WSKResponse *)previewFile:(WSKRequest *)request {
    return [self _fileResponseForRequest:request inline:YES];
}

- (WSKResponse *)downloadFile:(WSKRequest *)request {
    return [self _fileResponseForRequest:request inline:NO];
}

// One body for both surfaces. /preview is a second door to the same files, so every refusal
// /download makes it has to make too — sharing the walk is what stops the two drifting, which is
// this codebase's most reliable defect shape.
- (WSKResponse *)_fileResponseForRequest:(WSKRequest *)request inline:(BOOL)serveInline {
    // Never nil, so error bodies name a path instead of "(null)" — and match -listDirectory:.
    NSString *const requestedPath = [request query][@"path"];

    if (WSKPathContainsNULByte(requestedPath)) {
        // Refuse rather than let WSKNormalizePath truncate and act on the prefix: the request
        // would then be honoured as something the client did not ask for. "/Keep\0/nonexistent"
        // named nothing and deleted "/Keep"; "/list?path=\0" reached a per-entry dictionary
        // literal with a nil value and terminated the process.
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Path contains a NUL byte"];
    }

    NSString *const relativePath = requestedPath ? requestedPath : @"/";
    BOOL isDirectory = NO;

    // Containment is confirmed BEFORE the item is stat'ed — same ordering, and same existence-
    // oracle reason, as /list above.
    BOOL isHidden = NO;
    NSString *const resolvedPath = [self _resolvedPathForRelativePath:relativePath hidden:&isHidden];

    if (resolvedPath == nil) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Downloading \"%@\" is not allowed", relativePath];
    }

    if (isHidden) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Downloading hidden path \"%@\" is not allowed", relativePath];
    }

    NSString *const absolutePath = resolvedPath;

    if (![[NSFileManager defaultManager] fileExistsAtPath:absolutePath isDirectory:&isDirectory]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"\"%@\" does not exist", relativePath];
    }

    if (isDirectory) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"\"%@\" is a directory", relativePath];
    }

    // As in DAV's GET: absolutePath is resolved by here, so judge the client's name too.
    NSString *const fileName = [relativePath lastPathComponent];
    NSString *resolvedName = [absolutePath lastPathComponent];

    if (![self _checkFileExtensionForName:fileName resolvedName:resolvedName]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Downloading file name \"%@\" is not allowed", fileName];
    }

    // Decided from the same extension mapping the response itself will use, so the type this
    // refuses on and the type it then declares cannot disagree.
    NSString *const mimeType = WSKGetMimeTypeForExtension([absolutePath pathExtension], nil);

    if (serveInline && !_MimeTypeIsInertMedia(mimeType)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"\"%@\" cannot be shown inline; use /download instead", [relativePath lastPathComponent]];
    }

    // Range and If-Range are passed through now. This endpoint built its response with
    // +responseWithFile:isAttachment:, which passes NSMakeRange(NSUIntegerMax, 0) — no range —
    // so a "Range" header was ignored and the whole file came back 200: an interrupted download
    // of a large build could not resume, and a <video> could not seek. The base-path handler and
    // DAV's GET have both passed these for several passes; this was the one file-vending surface
    // that did not. Going through the ifRange: variant is also what brings the If-Range protection
    // with it, so a resume against a REPLACED file is refused rather than spliced.
    WSKFileResponse *const response = [WSKFileResponse responseWithFile:absolutePath byteRange:request.byteRange isAttachment:!serveInline ifRange:request.ifRange];

    if (response == nil) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"\"%@\" does not exist", relativePath];
    }

    if ([self.delegate respondsToSelector:@selector(webUploader:didDownloadFileAtPath:)]) {
        response.bodyDidFinish = ^{
            dispatch_async(dispatch_get_main_queue(), ^{
                // The weak delegate can change while the transfer is in flight.
                id<WSKWebUploaderDelegate> const delegate = self.delegate;
                if ([delegate respondsToSelector:@selector(webUploader:didDownloadFileAtPath:)]) {
                    [delegate webUploader:self didDownloadFileAtPath:absolutePath];
                }
            });
        };
    }

    if (serveInline) {
        // "attachment" is what +responseWithFile: sets when asked for one; the inline case sets
        // none at all, which leaves the browser to guess from the type. Say it explicitly, and
        // carry the two headers that make guessing harmless: nosniff so a .png full of markup
        // cannot be sniffed into active content, and a policy that denies every subresource and
        // script even if a type ever slips past the allow-list above.
        [response setValue:@"inline" forAdditionalHeader:@"Content-Disposition"];
        [response setValue:@"nosniff" forAdditionalHeader:@"X-Content-Type-Options"];
        [response setValue:@"default-src 'none'; sandbox; frame-ancestors 'none'" forAdditionalHeader:@"Content-Security-Policy"];
    }

    // Advertise what this surface has honoured since the range work above: a client decides
    // whether an interrupted download can be resumed by looking for this header (RFC 9110 §14.3),
    // and /download is how a browser or download manager pulls a multi-hundred-MB build.
    [response setValue:@"bytes" forAdditionalHeader:@"Accept-Ranges"];
    response.cacheControlMaxAge = _fileCacheControlMaxAge;
    return response;
}

// Reject cross-origin writes before any multipart or PATCH body is spooled.
// Keep the handler checks too, including for callers that invoke them directly.
- (WSKResponse *)preflightRequest:(WSKRequest *)request {
    WSKResponse *const rejected = [super preflightRequest:request];
    if (rejected) return rejected;
    BOOL const resumable = [request isKindOfClass:WSKResumableFileRequest.class];
    BOOL const mutation = [request.method isEqualToString:@"POST"] && [@[@"/upload", @"/move", @"/delete", @"/create"] containsObject:request.path.lowercaseString];
    BOOL const events = [request.method isEqualToString:@"GET"] && [request.path caseInsensitiveCompare:@"/events"] == NSOrderedSame;
    if (resumable || mutation || events) {
        WSKResponse *const crossOrigin = [self _rejectIfCrossOrigin:request];
        if (crossOrigin) return crossOrigin;
    }
    return resumable ? [WSKResumableUploadStore preflightRequest:request] : nil;
}

// Browser POSTs carry Origin. Only use Referer when Origin is absent. Native
// clients can omit both. Host validation runs independently in the connection.
- (WSKResponse *)_rejectIfCrossOrigin:(WSKRequest *)request {
    NSString *const originHeader = request.headers[@"Origin"];
    NSString *const origin = originHeader ? originHeader : request.headers[@"Referer"];
    if (origin && ![self acceptsOrigin:origin forRequest:request]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Cross-origin request rejected"];
    }
    return nil;
}

- (WSKResponse *)_resumableUpload:(WSKRequest *)request {
    WSKResponse *const originFailure = [self _rejectIfCrossOrigin:request];
    if (originFailure) {
        return originFailure;
    }
    NSString *uploadRoot = nil;
    WSKResumableUploadStore *const store = [self _uploadStoreCreatingIfNeeded:YES uploadRoot:&uploadRoot];
    if (!store) {
        return [WSKErrorResponse responseWithServerError:500 message:@"Resumable upload storage is unavailable"];
    }
    __block NSString *publishedPath = nil;
    WSKResponse *const response = [store processRequest:request
        validate:^WSKResponse *(NSDictionary<NSString *, NSString *> *metadata, BOOL completed) {
            return [self _validateResumableUpload:metadata uploadRoot:uploadRoot completed:completed destination:NULL];
        }
        publish:^WSKResponse *(NSString *temporaryPath, NSDictionary<NSString *, NSString *> *metadata, WSKResumableUploadJournalBlock journal) {
            return [self _publishResumableFile:temporaryPath metadata:metadata uploadRoot:uploadRoot journal:journal publishedPath:&publishedPath];
        }];
    if (publishedPath && response.statusCode >= 200 && response.statusCode < 300) {
        // A delegate may immediately import or move the file. Persist the receipt
        // before notifying it so that move cannot be mistaken for failed publication.
        [self _didPublishUploadedFileAtPath:publishedPath];
    }
    return response;
}

- (nullable WSKResponse *)_validateResumableUpload:(NSDictionary<NSString *, NSString *> *)metadata uploadRoot:(NSString *)uploadRoot completed:(BOOL)completed destination:(NSString *_Nullable *_Nullable)resultPath {
    NSString *const name = metadata[@"filename"];
    NSString *const path = metadata[@"path"];
    // Search for the literal code unit. NSString's default search can treat a slash followed by
    // a combining mark as one composed sequence and miss the separator entirely.
    BOOL const containsSeparator = [name rangeOfString:@"/" options:NSLiteralSearch].location != NSNotFound;
    if (!name.length || WSKPathContainsNULByte(name) || containsSeparator || [name isEqualToString:@"."] || [name isEqualToString:@".."] ||
        (!_allowHiddenItems && WSKNameIsHidden(name)) || ![self _checkFileExtension:name] || !path || WSKPathContainsNULByte(path)) {
        return [WSKErrorResponse responseWithClientError:403 message:@"Upload destination is not allowed"];
    }
    BOOL hidden = NO;
    NSString *const currentRoot = [self _resolvedPathForRelativePath:@"/" hidden:&hidden];
    if (![currentRoot isEqualToString:uploadRoot]) {
        return [WSKErrorResponse responseWithClientError:409 message:@"Upload share changed; reconnect to the original share"];
    }
    // Resolve through the session's canonical root so a later alias retarget cannot
    // redirect publication to a different share.
    NSString *const directory = WSKResolvedPathForRelativePath(path, uploadRoot, _allowHiddenItems, &hidden);
    // Replaying a matching receipt cannot publish anything. The host can
    // move the original folder without invalidating the upload confirmation.
    if (completed && directory && !hidden) return nil;
    BOOL isDirectory = NO;
    if (!directory || hidden || ![[NSFileManager defaultManager] fileExistsAtPath:directory isDirectory:&isDirectory] || !isDirectory) {
        return [WSKErrorResponse responseWithClientError:403 message:@"Upload directory is unavailable"];
    }
    // Reject a known-incompatible volume before receiving the file. A missing
    // capability value is inconclusive, so the final rename remains authoritative.
    NSNumber *supportsExclusiveRenaming = nil;
    NSURL *const directoryURL = [NSURL fileURLWithPath:directory isDirectory:YES];
    if ([directoryURL getResourceValue:&supportsExclusiveRenaming forKey:NSURLVolumeSupportsExclusiveRenamingKey error:NULL] &&
        [supportsExclusiveRenaming isEqual:@NO]) {
        return [WSKErrorResponse responseWithServerError:501 message:@"The destination filesystem does not support atomic resumable uploads"];
    }
    NSString *const destination = [directory stringByAppendingPathComponent:name];
    if (!WSKPathIsInsideDirectory(destination, directory)) {
        return [WSKErrorResponse responseWithClientError:403 message:@"Upload destination is not allowed"];
    }
    struct stat info;
    if (lstat(destination.fileSystemRepresentation, &info) != 0 && errno == ENAMETOOLONG) {
        return [WSKErrorResponse responseWithClientError:400 message:@"Destination name is too long"];
    }
    if (resultPath) *resultPath = destination;
    return nil;
}

- (nullable WSKResponse *)_publishResumableFile:(NSString *)temporaryPath metadata:(NSDictionary<NSString *, NSString *> *)metadata uploadRoot:(NSString *)uploadRoot journal:(WSKResumableUploadJournalBlock)journal publishedPath:(NSString *_Nullable *_Nonnull)resultPath {
    NSString *publishedPath;
    @synchronized(_fileOperationLock) {
        NSString *desiredPath = nil;
        WSKResponse *failure = [self _validateResumableUpload:metadata uploadRoot:uploadRoot completed:NO destination:&desiredPath];
        if (failure) return failure;
        publishedPath = [self _uniquePathForPath:desiredPath errorResponse:&failure];
        if (!publishedPath) return failure;
        if (![self shouldUploadFileAtPath:publishedPath withTemporaryFile:temporaryPath]) {
            return [WSKErrorResponse responseWithClientError:403 message:@"Uploading this file is not permitted"];
        }

        // Prefer the already-owned private session directory on the same volume.
        // Its .stage-* namespace is recoverable even if the process exits between
        // creating this file and recording its inode in the publication journal.
        // A different-volume session uses a stable private sibling of the share,
        // so startup can reclaim a dead creator's stage even before its journal.
        NSError *error = nil;
        struct stat sourceInfo, destinationInfo;
        if (lstat(temporaryPath.fileSystemRepresentation, &sourceInfo) != 0 || stat(publishedPath.stringByDeletingLastPathComponent.fileSystemRepresentation, &destinationInfo) != 0) {
            return [WSKErrorResponse responseWithServerError:500 underlyingError:WSKMakePosixError(errno) message:@"Cannot locate upload staging volume"];
        }
        BOOL const sameVolume = sourceInfo.st_dev == destinationInfo.st_dev;
        NSString *const replacementPath = sameVolume ? temporaryPath.stringByDeletingLastPathComponent : WSKResumableStagingDirectory(uploadRoot, YES, &error);
        NSString *const staging = sameVolume ? [replacementPath stringByAppendingPathComponent:[@".stage-" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString]] : (replacementPath ? WSKOwnedTemporaryPath(replacementPath, @"stage") : nil);
        if (!staging || WSKResolvedPathIsWithinDirectory(replacementPath, uploadRoot)) {
            return [WSKErrorResponse responseWithServerError:500 underlyingError:error message:@"Cannot stage upload outside the share"];
        }

        int output = open(staging.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, S_IRUSR | S_IWUSR);
        int input = -1;
        struct stat stagedInfo;
        BOOL success = output >= 0;
        BOOL unsupportedPublication = NO;
        if (!success) {
            error = WSKMakePosixError(errno);
        } else if (fstat(output, &stagedInfo) != 0) {
            error = WSKMakePosixError(errno);
            success = NO;
        } else if (!journal(publishedPath, staging, (unsigned long long)stagedInfo.st_dev, (unsigned long long)stagedInfo.st_ino, &error)) {
            success = NO;
        }
        if (success) {
            input = open(temporaryPath.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW);
            if (input < 0) {
                error = WSKMakePosixError(errno);
                success = NO;
            }
        }
        uint8_t buffer[64 * 1024];
        CC_SHA256_CTX checksum;
        CC_SHA256_Init(&checksum);
        while (success) {
            ssize_t count = read(input, buffer, sizeof(buffer));
            if (count < 0 && errno == EINTR) {
                continue;
            }
            if (count == 0) {
                break;
            }
            if (count < 0) {
                error = WSKMakePosixError(errno);
                success = NO;
                break;
            }
            CC_SHA256_Update(&checksum, buffer, (CC_LONG)count);
            size_t offset = 0;
            while (offset < (size_t)count) {
                ssize_t const written = write(output, buffer + offset, (size_t)count - offset);
                if (written < 0 && errno == EINTR) {
                    continue;
                }
                if (written <= 0) {
                    error = WSKMakePosixError(written < 0 ? errno : EIO);
                    success = NO;
                    break;
                }
                offset += (size_t)written;
            }
        }
        if (input >= 0) {
            close(input);
        }
        if (success) {
            unsigned char digest[CC_SHA256_DIGEST_LENGTH];
            CC_SHA256_Final(digest, &checksum);
            NSMutableString *const actual = [NSMutableString string];
            for (NSUInteger i = 0; i < sizeof(digest); i++) {
                [actual appendFormat:@"%02x", digest[i]];
            }
            if (![metadata[@"sha256"] isEqualToString:actual]) {
                error = WSKMakePosixError(EIO);
                success = NO;
            }
        }
        if (output >= 0) {
            if (success && fsync(output) != 0) {
                error = WSKMakePosixError(errno);
                success = NO;
            }
            if (close(output) != 0 && success) {
                error = WSKMakePosixError(errno);
                success = NO;
            }
        }
        if (success && renamex_np(staging.fileSystemRepresentation, publishedPath.fileSystemRepresentation, RENAME_EXCL) != 0) {
            int const renameError = errno;
            unsupportedPublication = (renameError == ENOTSUP || renameError == ENOSYS);
            error = WSKMakePosixError(renameError);
            success = NO;
        }
        // Never recursively remove a staging path: only our own regular file and
        // belongs to this operation. The private staging directory is shared
        // infrastructure; keep it available to concurrent publishers.
        if (!success && output >= 0) {
            unlink(staging.fileSystemRepresentation);
        }
        if (!success) {
            if (unsupportedPublication) {
                return [WSKErrorResponse responseWithServerError:501 underlyingError:error message:@"The destination filesystem does not support atomic resumable uploads"];
            }
            return [WSKErrorResponse responseWithServerError:WSKServerErrorStatusCodeForError(error) underlyingError:error message:@"Failed publishing upload"];
        }
    }
    *resultPath = publishedPath;
    return nil;
}

- (WSKResponse *)uploadFile:(WSKMultiPartFormRequest *)request {
    WSKResponse *const crossOrigin = [self _rejectIfCrossOrigin:request];
    if (crossOrigin) {
        return crossOrigin;
    }

    NSRange const range = [request.headers[@"Accept"] rangeOfString:@"application/json" options:NSCaseInsensitiveSearch];
    NSString *const contentType = (range.location != NSNotFound ? @"application/json" : @"text/plain; charset=utf-8");  // Required when using iFrame transport (see https://github.com/blueimp/jQuery-File-Upload/wiki/Setup)

    WSKMultiPartFile *const file = [request firstFileForControlName:@"files[]"];

    // The multipart "filename" is fully attacker-controlled and may contain path
    // separators or "..", which -stringByAppendingPathComponent: does NOT resolve,
    // so an unsanitized name lets a move escape the upload directory. Reduce it to
    // a single leaf component and reject the traversal specials.
    //
    // "/" is the one input for which -lastPathComponent does not return a leaf: it returns "/"
    // unchanged (as does "//" and any run of slashes). That name passed every guard below, and
    // -stringByAppendingPathComponent: then collapsed it straight back to the upload directory,
    // so -_uniquePathForPath: found that directory already existing and renamed *its own leaf*
    // in the PARENT — landing the body beside the share as "Share (1)", answered 200. So the
    // separator is rejected outright afterwards: the requirement is that the name be a single
    // path component, and testing for that directly is what makes it true, rather than trusting
    // the reduction to have produced one.
    NSString *const fileName = [file.fileName lastPathComponent];

    // The NUL test belongs with the others: this value reaches -stringByAppendingPathComponent:,
    // which returns nil for a NUL-bearing receiver, and nil then reaches a place that cannot take
    // one. The same shape that made "/list?path=%00" terminate the process — the query and form
    // fields were guarded then, this one was missed because it arrives through the multipart
    // parser rather than the request arguments.
    BOOL const containsSeparator = [fileName rangeOfString:@"/" options:NSLiteralSearch].location != NSNotFound;
    if ((fileName.length == 0) || containsSeparator || WSKPathContainsNULByte(fileName) || [fileName isEqualToString:@"."] || [fileName isEqualToString:@".."] ||
        (!_allowHiddenItems && WSKNameIsHidden(fileName)) || ![self _checkFileExtension:fileName]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Uploaded file name \"%@\" is not allowed", file.fileName];
    }

    NSString *const relativePath = [[request firstArgumentForControlName:@"path"] string];

    if (WSKPathContainsNULByte(relativePath)) {
        // Same reason as the file name above, and the same reason as every other client path in
        // this file: truncating at the NUL would place the upload in a directory the client did
        // not name.
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Path contains a NUL byte"];
    }
    // Vet the destination DIRECTORY once — the leaf is already reduced to a single validated
    // component above — and compose onto the resolved directory. The client-supplied "path" may
    // traverse a symlink out of the share, and a non-hidden file name is not enough on its own:
    // an upload could otherwise drop files into ".git" and friends.
    BOOL isHidden = NO;
    NSString *const resolvedDirectory = [self _resolvedPathForRelativePath:relativePath hidden:&isHidden];

    if (isHidden) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Uploading to hidden path \"%@\" is not allowed", relativePath];
    }

    if (resolvedDirectory == nil) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Uploading to \"%@\" is not allowed", relativePath];
    }

    NSString *const desiredPath = [resolvedDirectory stringByAppendingPathComponent:fileName];

    // /upload was the only one of the uploader's three write endpoints with no containment check
    // on the *composed* path — /move, /delete and /create all have one — and that is what let a
    // leaf of "/" collapse the composition back onto the directory itself. The leaf guard above
    // closes that spelling; this judges the result, so a future way for the leaf to collapse is
    // caught without anyone having to think of it first.
    //
    // Compared against resolvedDirectory, NOT _uploadDirectory: the latter is stored
    // -stringByStandardizingPath'd (so a share under NSTemporaryDirectory() stays "/var/..."),
    // while desiredPath is composed onto a realpath(3) result ("/private/var/..."). Comparing
    // the two would refuse every legitimate upload for any share under /var or /tmp.
    if (!WSKPathIsInsideDirectory(desiredPath, resolvedDirectory)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Uploaded file name \"%@\" is not allowed", file.fileName];
    }

    // Resolving a unique name and moving the uploaded file into place must be
    // atomic against concurrent requests, otherwise two uploads of the same
    // filename can resolve the same "unique" path and one clobbers or fails.
    NSString *absolutePath;
    NSError *error = nil;
    BOOL moved;
    @synchronized(_fileOperationLock) {
        WSKResponse *failure = nil;
        absolutePath = [self _uniquePathForPath:desiredPath errorResponse:&failure];
        if (!absolutePath) return failure;

        if (![self shouldUploadFileAtPath:absolutePath withTemporaryFile:file.temporaryPath]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Uploading file \"%@\" to \"%@\" is not permitted", file.fileName, relativePath];
        }

        moved = [[NSFileManager defaultManager] moveItemAtPath:file.temporaryPath toPath:absolutePath error:&error];
    }

    if (!moved) {
        // A full volume or exhausted quota is 507, not 500 — the same mapping WebDAV's PUT and
        // COPY/MOVE already run through, and the same rule the record states for every write-to-disk
        // verb. This endpoint hardcoded 500, so an upload onto a nearly-full device (temp on
        // internal storage, share smaller or near-full) reported a server fault for what is really
        // "no room" — and a 5xx invites the client to retry a request that can never succeed.
        // WSKServerErrorStatusCodeForError reads NSFileWriteOutOfSpaceError AND the POSIX errno
        // under NSUnderlyingError, so it catches both spellings; everything else it still maps to 500.
        return [WSKErrorResponse responseWithServerError:WSKServerErrorStatusCodeForError(error) underlyingError:error message:@"Failed moving uploaded file to \"%@\"", relativePath];
    }

    [self _didPublishUploadedFileAtPath:absolutePath];

    return [WSKDataResponse responseWithJSONObject:@{} contentType:contentType];
}

- (void)_didPublishUploadedFileAtPath:(NSString *)absolutePath {
    if ([self.delegate respondsToSelector:@selector(webUploader:didUploadFileAtPath:)]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // Re-read and re-check inside the block. The property is weak AND mutable, so the
            // object checked above need not be the one messaged here — a host app that swaps
            // its delegate for another LIVE object implementing a different subset of these
            // optional methods raises unrecognized-selector, and nothing in Sources/ catches an
            // NSException. (Setting it to nil, or letting it deallocate, was always safe: the
            // weak read yields nil and the message is a no-op.) The strong local also removes a
            // second weak load between this check and the send. Deliberately NOT a strong
            // capture at check time: that would keep a delegate the host app has released alive
            // and deliver into an object mid-teardown.
            id<WSKWebUploaderDelegate> const delegate = self.delegate;

            if ([delegate respondsToSelector:@selector(webUploader:didUploadFileAtPath:)]) {
                [delegate webUploader:self didUploadFileAtPath:absolutePath];
            }
        });
    }

    NSString *const uploadedRelativePath = [self _relativePathForAbsolutePath:absolutePath];
    [self _broadcastSSEEvent:@"change" data:@{@"type": @"upload", @"path": uploadedRelativePath}];
}

- (WSKResponse *)moveItem:(WSKURLEncodedFormRequest *)request {
    WSKResponse *const crossOrigin = [self _rejectIfCrossOrigin:request];
    if (crossOrigin) {
        return crossOrigin;
    }

    NSString *const oldRelativePath = request.arguments[@"oldPath"];

    if (WSKPathContainsNULByte(oldRelativePath)) {
        // Refuse rather than let WSKNormalizePath truncate and act on the prefix: the request
        // would then be honoured as something the client did not ask for. "/Keep\0/nonexistent"
        // named nothing and deleted "/Keep"; "/list?path=\0" reached a per-entry dictionary
        // literal with a nil value and terminated the process.
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Path contains a NUL byte"];
    }

    NSString *oldAbsolutePath = [_uploadDirectory stringByAppendingPathComponent:WSKNormalizePath(oldRelativePath)];
    BOOL isDirectory = NO;

    // Neither endpoint may be the upload directory itself (a missing/empty path
    // collapses to it), which would let a move destroy or displace the root.
    NSString *const newRelativePath = request.arguments[@"newPath"];

    if (WSKPathContainsNULByte(newRelativePath)) {
        // Refuse rather than let WSKNormalizePath truncate and act on the prefix: the request
        // would then be honoured as something the client did not ask for. "/Keep\0/nonexistent"
        // named nothing and deleted "/Keep"; "/list?path=\0" reached a per-entry dictionary
        // literal with a nil value and terminated the process.
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Path contains a NUL byte"];
    }

    NSString *desiredNewPath = [_uploadDirectory stringByAppendingPathComponent:WSKNormalizePath(newRelativePath)];
    if (!WSKPathIsInsideDirectory(oldAbsolutePath, _uploadDirectory) || !WSKPathIsInsideDirectory(desiredNewPath, _uploadDirectory)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Operating on the root directory is not allowed"];
    }

    // Both endpoints resolved ONCE each, so neither can reach out of the share through a symlink
    // (which the textual check above cannot detect) and neither can be redirected between the
    // check and the rename by a link retargeted underneath us. Hidden components are refused at
    // any depth, not just the leaf: a move out of a dot-directory would exfiltrate its contents
    // into plain view, and a move into one would smuggle files past the same guard.
    BOOL oldIsHidden = NO;
    BOOL newIsHidden = NO;
    NSString *const resolvedOldPath = [self _namedEntryPathForRelativePath:oldRelativePath hidden:&oldIsHidden];
    NSString *const resolvedNewPath = [self _namedEntryPathForRelativePath:newRelativePath hidden:&newIsHidden];

    if ((resolvedOldPath == nil) || (resolvedNewPath == nil)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Moving \"%@\" to \"%@\" is not allowed", oldRelativePath, newRelativePath];
    }

    oldAbsolutePath = resolvedOldPath;
    desiredNewPath = resolvedNewPath;

    if (!WSKNamedEntryExistsAtPath(oldAbsolutePath, &isDirectory)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"\"%@\" does not exist", oldRelativePath];
    }

    if (oldIsHidden || newIsHidden) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Moving \"%@\" to \"%@\" is not allowed: a hidden path is involved", oldRelativePath, newRelativePath];
    }

    NSString *const oldItemName = [oldAbsolutePath lastPathComponent];

    if (!isDirectory && ![self _checkFileExtension:oldItemName]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Moving from item name \"%@\" is not allowed", oldItemName];
    }

    // A DIRECTORY source skips the check above entirely, so moving a folder was a spelling that
    // relocated everything inside it whatever the allow-list said — including files this endpoint
    // refuses to move when they are named directly. Same walk, same shared home, as the DELETE
    // above and as WebDAV's MOVE/COPY: a recursive operation must not do what a direct request
    // refuses, which is the class this project has now re-found at five separate verbs.
    //
    // Nothing is destroyed here (/move has no overwrite path — it routes through
    // -_uniquePathForPath:), but relocating a file the client may not touch is still acting on it.
    if (isDirectory) {
        NSString *const unvettable = WSKFirstUnvettableItemAtPath(oldAbsolutePath, YES, self.allowedFileExtensions);

        if (unvettable) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Moving \"%@\" is not allowed: it contains \"%@\"", oldRelativePath, unvettable];
        }
    }

    // Resolving a unique destination name and performing the move must be atomic
    // against concurrent requests, otherwise two moves targeting the same name
    // can resolve the same "unique" path and the second move fails.
    NSString *newAbsolutePath;
    NSError *error = nil;
    BOOL moved;
    @synchronized(_fileOperationLock) {
        // A destination that IS the source is not an obstacle to route around: without
        // this, an exact no-op move — or a case-only rename such as "File.txt" to
        // "file.txt" on a case-insensitive volume — makes -_uniquePathForPath: see the
        // source itself as a name collision and silently produce "file (1).txt".
        // NSFileManager refuses a move onto an existing destination anyway, so say so
        // plainly, matching WSKWebDAVServer's MOVE-onto-itself rejection.
        if ([self _fileAtPath:oldAbsolutePath isSameAsPath:desiredNewPath]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Moving \"%@\" onto itself is not allowed", oldRelativePath];
        }

        WSKResponse *failure = nil;
        newAbsolutePath = [self _uniquePathForPath:desiredNewPath errorResponse:&failure];
        if (!newAbsolutePath) return failure;

        // The unique sibling retains the first character, so the hidden check still applies.
        NSString *const newItemName = [newAbsolutePath lastPathComponent];

        if (!isDirectory && ![self _checkFileExtension:newItemName]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Moving to item name \"%@\" is not allowed", newItemName];
        }

        if (![self shouldMoveItemFromPath:oldAbsolutePath toPath:newAbsolutePath]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Moving \"%@\" to \"%@\" is not permitted", oldRelativePath, newRelativePath];
        }

        moved = [[NSFileManager defaultManager] moveItemAtPath:oldAbsolutePath toPath:newAbsolutePath error:&error];
    }

    if (!moved) {
        // Same rule as /upload above: a full volume or quota is 507, via the shared mapping.
        return [WSKErrorResponse responseWithServerError:WSKServerErrorStatusCodeForError(error) underlyingError:error message:@"Failed moving \"%@\" to \"%@\"", oldRelativePath, newRelativePath];
    }

    if ([self.delegate respondsToSelector:@selector(webUploader:didMoveItemFromPath:toPath:)]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // Re-read and re-check inside the block. The property is weak AND mutable, so the
            // object checked above need not be the one messaged here — a host app that swaps
            // its delegate for another LIVE object implementing a different subset of these
            // optional methods raises unrecognized-selector, and nothing in Sources/ catches an
            // NSException. (Setting it to nil, or letting it deallocate, was always safe: the
            // weak read yields nil and the message is a no-op.) The strong local also removes a
            // second weak load between this check and the send. Deliberately NOT a strong
            // capture at check time: that would keep a delegate the host app has released alive
            // and deliver into an object mid-teardown.
            id<WSKWebUploaderDelegate> const delegate = self.delegate;

            if ([delegate respondsToSelector:@selector(webUploader:didMoveItemFromPath:toPath:)]) {
                [delegate webUploader:self didMoveItemFromPath:oldAbsolutePath toPath:newAbsolutePath];
            }
        });
    }

    NSString *const movedOldRelativePath = [self _relativePathForAbsolutePath:oldAbsolutePath];
    NSString *const movedNewRelativePath = [self _relativePathForAbsolutePath:newAbsolutePath];
    [self _broadcastSSEEvent:@"change" data:@{@"type": @"move", @"oldPath": movedOldRelativePath, @"newPath": movedNewRelativePath}];

    return [WSKDataResponse responseWithJSONObject:@{}];
}

// The page sends back what its prompt was about: a file's size, or the name and size of everything
// directly in a folder. A prompt can stay open for as long as anybody likes, and whatever has arrived
// or taken the item's name in the meantime was never part of the question. Call this with
// _fileOperationLock held.
- (BOOL)_itemAtPath:(NSString *)path isDirectory:(BOOL)isDirectory matchesPrompt:(NSDictionary<NSString *, NSString *> *)arguments {
    NSFileManager *const manager = [NSFileManager defaultManager];
    NSDictionary *const attributes = [manager attributesOfItemAtPath:path error:NULL];

    if ([attributes.fileType isEqualToString:NSFileTypeSymbolicLink]) {
        return YES;  // Only the link goes. The page lists it with the size or contents of what it points to.
    }

    NSString *const seen = arguments[isDirectory ? @"contents" : @"size"];

    if (!seen.length) {
        // Nothing to compare with, unless it was a file and is now a folder, or the other way around.
        return !arguments[isDirectory ? @"size" : @"contents"].length;
    }

    if (!isDirectory) {
        return [seen isEqualToString:[NSString stringWithFormat:@"%llu", attributes.fileSize]];
    }

    // Nil if the form's charset allows text that UTF-8 can't hold. +JSONObjectWithData: raises for that.
    NSData *const data = [seen dataUsingEncoding:NSUTF8StringEncoding];
    NSObject *const entries = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    NSArray<NSString *> *const names = [manager contentsOfDirectoryAtPath:path error:NULL];

    if (!names || ![entries isKindOfClass:[NSArray class]]) {
        return NO;  // Can't tell, so don't delete.
    }

    NSSet *const expected = [NSSet setWithArray:(NSArray *)entries];

    for (NSString *const name in names) {
        // Not everything in a folder is listed, so only what would have been can be new.
        NSString *resolvedName = nil;
        NSString *resolvedPath = nil;
        BOOL const isHidden = !_allowHiddenItems && WSKNameIsHidden(name);
        NSString *const type = isHidden ? nil : WSKServableFileTypeAtPath([path stringByAppendingPathComponent:name], _uploadDirectory, _allowHiddenItems, &resolvedName, &resolvedPath);
        BOOL const isFile = [type isEqualToString:NSFileTypeRegular];
        id const size = isFile ? [manager attributesOfItemAtPath:resolvedPath error:NULL][NSFileSize] : @"";
        BOOL const isListed = type && (!isFile || [self _checkFileExtensionForName:name resolvedName:resolvedName]);

        if (isListed && ![expected containsObject:[NSString stringWithFormat:@"%@/%@", name, size]]) {
            return NO;
        }
    }

    return YES;
}

- (WSKResponse *)deleteItem:(WSKURLEncodedFormRequest *)request {
    WSKResponse *const crossOrigin = [self _rejectIfCrossOrigin:request];
    if (crossOrigin) {
        return crossOrigin;
    }

    NSString *const relativePath = request.arguments[@"path"];

    // The prompt lives in the page, and a browser can still be running a page from before there was
    // one, so this is the only place that can tell whether anybody was asked.
    if (self.requiresDeletionConfirmation && ![request.arguments[@"confirmed"] isEqualToString:@"1"]) {
        WSKResponse *const refusal = [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Conflict message:@"Deleting \"%@\" was not confirmed. Reload the page and try again.", relativePath];
        // No version of the page shows the message itself.
        refusal.reasonPhrase = @"Reload this page, then try again";
        return refusal;
    }

    if (WSKPathContainsNULByte(relativePath)) {
        // Refuse rather than let WSKNormalizePath truncate and act on the prefix: the request
        // would then be honoured as something the client did not ask for. "/Keep\0/nonexistent"
        // named nothing and deleted "/Keep"; "/list?path=\0" reached a per-entry dictionary
        // literal with a nil value and terminated the process.
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Path contains a NUL byte"];
    }

    NSString *absolutePath = [_uploadDirectory stringByAppendingPathComponent:WSKNormalizePath(relativePath)];
    BOOL isDirectory = NO;

    // A missing/empty path collapses to the upload directory itself; refuse to
    // operate on the root (deleting it would wipe the entire share).
    if (!WSKPathIsInsideDirectory(absolutePath, _uploadDirectory)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Operating on the root directory is not allowed"];
    }

    // Deleting is destructive, so resolve once and destroy exactly what was vetted: a symlink
    // retargeted between the check and the unlink would otherwise decide what gets removed.
    BOOL isHidden = NO;
    NSString *const resolvedPath = [self _namedEntryPathForRelativePath:relativePath hidden:&isHidden];

    if (resolvedPath == nil) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Deleting \"%@\" is not allowed", relativePath];
    }

    absolutePath = resolvedPath;

    if (!WSKNamedEntryExistsAtPath(absolutePath, &isDirectory)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"\"%@\" does not exist", relativePath];
    }

    if (isHidden) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Deleting hidden path \"%@\" is not allowed", relativePath];
    }

    NSString *const itemName = [absolutePath lastPathComponent];

    if (!isDirectory && ![self _checkFileExtension:itemName]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Deleting item name \"%@\" is not allowed", itemName];
    }

    // Vetting the subtree and removing it must be atomic against the other file
    // operations: a concurrent /move can relocate a whole *directory* into this tree —
    // and directories skip the extension check — so a tree that vetted clean can hold
    // disallowed files by the time it is destroyed. Take the same lock they do.
    BOOL removed;
    int removalErrno = 0;

    @synchronized(_fileOperationLock) {
        // Deleting a directory removes its whole subtree, which must not become a way to destroy
        // files that a direct delete would refuse. The extension check above only applies to the
        // item itself, so vet the contents first.
        //
        // Shared with WebDAV rather than spelled again here: this walk was a second implementation
        // of the same rule, comments and all, and "a rule closed in one server and not the other"
        // is the class that has recurred FOUR times in this project — including through this exact
        // walk, where the -skipDescendants handling was wrong in both copies simultaneously.
        NSString *const unvettable = WSKFirstUnvettableItemAtPath(absolutePath, isDirectory, self.allowedFileExtensions);

        if (unvettable) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Deleting \"%@\" is not allowed: it contains \"%@\"", relativePath, unvettable];
        }

        // -removeItemAtPath: deletes as it walks and stops at the first member it cannot unlink,
        // keeping everything it already destroyed and reporting only a failure. Ask before
        // touching anything. Deliberately NOT folded into the allow-list walk above, which is
        // skipped entirely when no allow-list is configured — the default, and where this is
        // reachable.
        NSString *const unremovable = WSKFirstUnremovableItemAtPath(absolutePath);

        if (unremovable) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Deleting \"%@\" is not allowed: \"%@\" cannot be removed", relativePath, unremovable];
        }

        if (![self _itemAtPath:absolutePath isDirectory:isDirectory matchesPrompt:request.arguments]) {
            WSKResponse *const refusal = [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Conflict message:@"\"%@\" changed after its deletion was confirmed.", relativePath];
            refusal.reasonPhrase = @"This has changed. Check it, then try again";
            return refusal;
        }

        if (![self shouldDeleteItemAtPath:absolutePath]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Deleting \"%@\" is not permitted", relativePath];
        }

        // See WSKRemoveItemAtPath: the walk above vets a snapshot, and the racing writer here is
        // typically the WebDAV server on the SAME folder, which _fileOperationLock cannot serialise.
        removed = WSKRemoveItemAtPath(absolutePath, &removalErrno);
    }

    if (!removed) {
        NSInteger const status = WSKStatusCodeForRemovalErrno(removalErrno);

        if (status < 500) {
            return [WSKErrorResponse responseWithClientError:(WSKClientErrorHTTPStatusCode)status message:@"Failed deleting \"%@\": %s", relativePath, strerror(removalErrno)];
        }

        return [WSKErrorResponse responseWithServerError:(WSKServerErrorHTTPStatusCode)status underlyingError:WSKMakePosixError(removalErrno) message:@"Failed deleting \"%@\"", relativePath];
    }

    if ([self.delegate respondsToSelector:@selector(webUploader:didDeleteItemAtPath:)]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // Re-read and re-check inside the block. The property is weak AND mutable, so the
            // object checked above need not be the one messaged here — a host app that swaps
            // its delegate for another LIVE object implementing a different subset of these
            // optional methods raises unrecognized-selector, and nothing in Sources/ catches an
            // NSException. (Setting it to nil, or letting it deallocate, was always safe: the
            // weak read yields nil and the message is a no-op.) The strong local also removes a
            // second weak load between this check and the send. Deliberately NOT a strong
            // capture at check time: that would keep a delegate the host app has released alive
            // and deliver into an object mid-teardown.
            id<WSKWebUploaderDelegate> const delegate = self.delegate;

            if ([delegate respondsToSelector:@selector(webUploader:didDeleteItemAtPath:)]) {
                [delegate webUploader:self didDeleteItemAtPath:absolutePath];
            }
        });
    }

    // Derive the broadcast path from the resolved location, as upload/move/create do:
    // echoing the raw client string back would make other browsers compute a directory
    // that never matches the one they are viewing, so they would not refresh.
    NSString *const deletedRelativePath = [self _relativePathForAbsolutePath:absolutePath];
    [self _broadcastSSEEvent:@"change" data:@{@"type": @"delete", @"path": deletedRelativePath}];

    return [WSKDataResponse responseWithJSONObject:@{}];
}

- (WSKResponse *)createDirectory:(WSKURLEncodedFormRequest *)request {
    WSKResponse *const crossOrigin = [self _rejectIfCrossOrigin:request];
    if (crossOrigin) {
        return crossOrigin;
    }

    NSString *const relativePath = request.arguments[@"path"];

    if (WSKPathContainsNULByte(relativePath)) {
        // Refuse rather than let WSKNormalizePath truncate and act on the prefix: the request
        // would then be honoured as something the client did not ask for. "/Keep\0/nonexistent"
        // named nothing and deleted "/Keep"; "/list?path=\0" reached a per-entry dictionary
        // literal with a nil value and terminated the process.
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Path contains a NUL byte"];
    }

    NSString *const requestedPath = [_uploadDirectory stringByAppendingPathComponent:WSKNormalizePath(relativePath)];

    // An empty path collapses to the upload directory itself; refuse it (uniquing
    // the root would otherwise create a sibling directory outside the share).
    if (!WSKPathIsInsideDirectory(requestedPath, _uploadDirectory)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Operating on the root directory is not allowed"];
    }

    // Resolved once — the parent must resolve inside the share, so a symlinked intermediate
    // component cannot place the new directory outside it — and a hidden component is refused
    // anywhere in the chain, not just in the new directory's own name, or /create becomes a way
    // to populate a dot-directory. The mkdir below then targets the resolved location.
    BOOL isHidden = NO;
    NSString *const desiredPath = [self _resolvedPathForRelativePath:relativePath hidden:&isHidden];

    if (desiredPath == nil) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Creating \"%@\" is not allowed", relativePath];
    }

    if (isHidden) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Creating hidden path \"%@\" is not allowed", relativePath];
    }

    // Resolving a unique name and creating the directory must be atomic: request
    // handlers run concurrently, so without this two requests for the same name
    // would both resolve the same "unique" path and the second mkdir would fail.
    NSString *absolutePath;
    NSError *error = nil;
    BOOL created;
    @synchronized(_fileOperationLock) {
        WSKResponse *failure = nil;
        absolutePath = [self _uniquePathForPath:desiredPath errorResponse:&failure];
        if (!absolutePath) return failure;

        if (![self shouldCreateDirectoryAtPath:absolutePath]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Creating directory \"%@\" is not permitted", relativePath];
        }

        created = [[NSFileManager defaultManager] createDirectoryAtPath:absolutePath withIntermediateDirectories:NO attributes:nil error:&error];
    }

    if (!created) {
        // Same rule as /upload and /move: a full volume or quota is 507, via the shared mapping.
        // Matches WebDAV's MKCOL, which already routes createDirectory failures through it.
        return [WSKErrorResponse responseWithServerError:WSKServerErrorStatusCodeForError(error) underlyingError:error message:@"Failed creating directory \"%@\"", relativePath];
    }

    if ([self.delegate respondsToSelector:@selector(webUploader:didCreateDirectoryAtPath:)]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // Re-read and re-check inside the block. The property is weak AND mutable, so the
            // object checked above need not be the one messaged here — a host app that swaps
            // its delegate for another LIVE object implementing a different subset of these
            // optional methods raises unrecognized-selector, and nothing in Sources/ catches an
            // NSException. (Setting it to nil, or letting it deallocate, was always safe: the
            // weak read yields nil and the message is a no-op.) The strong local also removes a
            // second weak load between this check and the send. Deliberately NOT a strong
            // capture at check time: that would keep a delegate the host app has released alive
            // and deliver into an object mid-teardown.
            id<WSKWebUploaderDelegate> const delegate = self.delegate;

            if ([delegate respondsToSelector:@selector(webUploader:didCreateDirectoryAtPath:)]) {
                [delegate webUploader:self didCreateDirectoryAtPath:absolutePath];
            }
        });
    }

    NSString *const createdRelativePath = [[self _relativePathForAbsolutePath:absolutePath] stringByAppendingString:@"/"];
    [self _broadcastSSEEvent:@"change" data:@{@"type": @"create", @"path": createdRelativePath}];

    return [WSKDataResponse responseWithJSONObject:@{}];
}

@end

@implementation WSKWebUploader (Subclassing)

- (BOOL)shouldUploadFileAtPath:(NSString *)path withTemporaryFile:(NSString *)tempPath {
    return YES;
}

- (BOOL)shouldMoveItemFromPath:(NSString *)fromPath toPath:(NSString *)toPath {
    return YES;
}

- (BOOL)shouldDeleteItemAtPath:(NSString *)path {
    return YES;
}

- (BOOL)shouldCreateDirectoryAtPath:(NSString *)path {
    return YES;
}

@end
