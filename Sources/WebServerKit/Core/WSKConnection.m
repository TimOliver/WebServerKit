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
#error WSKWebServer requires ARC
#endif

#import <arpa/inet.h>
#import <netdb.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <poll.h>
#import <sys/socket.h>
#import <TargetConditionals.h>
#import <zlib.h>  // Z_DATA_ERROR / Z_NEED_DICT, to tell the client's bad stream from our allocation failure
#ifdef __WEBSERVERKIT_ENABLE_TESTING__
#import <stdatomic.h>
#endif

#import "WSKPrivate.h"

#define kHeadersReadCapacity (1 * 1024)
#define kBodyReadCapacity (256 * 1024)
#define kHeadersMaxLength (64 * 1024)  // Upper bound on total request header bytes, to cap memory for a client that never sends the terminating blank line.
#define kMaxHeaderPhaseTicks 2         // Idle-timer ticks a connection may spend receiving its request line + headers before being closed (defeats a slowloris dribbling bytes just under the zero-progress check).
#define kMinReceiveBytesPerSecond 32   // Throughput a connection must sustain while its request body is still arriving; see -_checkIdleTimeout.
#define kMaxResponseStallTicks 10      // Idle-timer ticks a RESPONSE may go without the peer taking a byte; see -_checkIdleTimeout.
#define kMaxRequestsPerConnection 100  // Requests one reused connection may carry before it must be re-established; bounds how long a single client can hold one of the kWSKMaxConnections slots.

// Lingering close. close(2) with unread inbound data makes the kernel send RST instead of FIN, and
// the RST destroys bytes already handed to TCP — a response the client has not read yet. So when
// data is still arriving, half-close (which tells the client to stop) and drain briefly first.
//
// Bounded because draining holds one of the kWSKMaxConnections slots. The cost is negligible
// against what is already tolerated: kMaxHeaderPhaseTicks ticks of the idle timer is 60-90s at the
// 30s default, so a 2s linger cannot become the cheapest way to occupy a slot. Fixed constants
// rather than options, like kWSKMaxConnections and the in-memory budget.
#define kLingerTotalSeconds 2.0        // Absolute deadline for the whole drain
#define kLingerDiscardCap (64 * 1024)  // Early exit: a client mid-upload will never reach EOF
#define kLingerReadChunk (16 * 1024)   // Discard buffer size
#define kLingerGapSeconds 0.5          // No bytes for this long: the client is done, stop waiting

typedef void (^ReadDataCompletionBlock)(BOOL success);
typedef void (^ReadHeadersCompletionBlock)(NSData *extraData);
typedef void (^ReadBodyCompletionBlock)(BOOL success);

typedef void (^WriteDataCompletionBlock)(BOOL success);
typedef void (^WriteHeadersCompletionBlock)(BOOL success);
typedef void (^WriteBodyCompletionBlock)(BOOL success);

static NSData *_CRLFData = nil;
static NSData *_CRLFCRLFData = nil;
static NSData *_continueData = nil;
static NSData *_lastChunkData = nil;
#ifdef __WEBSERVERKIT_ENABLE_TESTING__
static _Atomic(int32_t) _connectionCounter = 0;
#endif

NS_ASSUME_NONNULL_BEGIN

@interface WSKConnection (Read)
- (void)readData:(NSMutableData *)data withLength:(NSUInteger)length completionBlock:(ReadDataCompletionBlock)block;
- (void)readHeaders:(NSMutableData *)headersData withCompletionBlock:(ReadHeadersCompletionBlock)block;
- (void)readBodyWithRemainingLength:(NSUInteger)length completionBlock:(ReadBodyCompletionBlock)block;
- (void)readNextBodyChunk:(NSMutableData *)chunkData completionBlock:(ReadBodyCompletionBlock)block;
@end

@interface WSKConnection (Logging)
- (void)_flushRequestRecordAndLog;
@end

@interface WSKConnection (Write)
- (void)writeData:(NSData *)data withCompletionBlock:(WriteDataCompletionBlock)block;
- (void)writeHeadersWithCompletionBlock:(WriteHeadersCompletionBlock)block;
- (void)writeBodyWithCompletionBlock:(WriteBodyCompletionBlock)block;
@end

NS_ASSUME_NONNULL_END

// The strong reference a parked completion block holds, made revocable.
//
// A connection is owned by whoever can still answer it: during an async handler the ONLY strong
// reference is the completion block, which is why a handler that DROPS its block deallocates the
// connection and one that KEEPS it holds the slot until the process exits. That ownership is the
// right design — a legitimately slow handler must keep its connection alive — but it left no way to
// reclaim a connection whose peer has gone, and -dealloc is where the descriptor is closed and
// -didEndConnection: is sent, so nothing short of releasing the object frees the slot. Detecting the
// EOF is therefore NOT enough on its own, which is why the recorded "post a read while a handler is
// outstanding" fix direction would not have worked.
//
// Handler and body-reader callbacks capture this token instead of the connection. The reader's
// final write completion can also capture the connection, so that reference travels here too.
// The connection holds the token weakly. Completion consumes its ownership; disconnect revokes
// it. Both happen on the connection queue, and later invocations find nil and do nothing.
@interface WSKConnectionTicket : NSObject
@property (atomic, nullable) WSKConnection *connection;
@property (nonatomic, copy, nullable) WriteBodyCompletionBlock bodyCompletion;
@end

@implementation WSKConnectionTicket
@end

// Callbacks supplied by applications may arrive on any thread. An atomic ticket snapshot
// keeps the queue alive just long enough to enqueue; retained callbacks never own the queue
// directly. Ownership and state are then consumed together here, including disconnect revocation.
static char _connectionQueueKey;

static void _PerformOnConnectionQueue(dispatch_queue_t queue, dispatch_block_t block) {
    if (dispatch_get_specific(&_connectionQueueKey) == (__bridge void *)queue) {
        block();
    } else {
        dispatch_async(queue, block);
    }
}

// Each authenticated nonce gets a 64-count window so concurrent connections
// may finish in either order. The total number of live windows is also bounded.
@interface WSKDigestWindow : NSObject
@property (nonatomic) uint64_t seen;
@property (nonatomic) NSUInteger highest;
@property (nonatomic) CFAbsoluteTime expiry;
@end

@implementation WSKDigestWindow
@end

// A new run is created before either accept source is resumed. Never wait for a
// connection queue from -stop: a handler on that queue can itself call -stop.
@interface WSKListenerRun ()
@property (atomic, readwrite, getter=isRevoked) BOOL revoked;
@property (nonatomic, readonly) NSString *digestSecret;
- (BOOL)recordDigestCount:(NSUInteger)count key:(NSString *)key expiry:(CFAbsoluteTime)expiry;
@end

@implementation WSKListenerRun {
    NSHashTable<WSKConnection *> *_connections;
    NSMutableDictionary<NSString *, WSKDigestWindow *> *_digestWindows;
}

- (instancetype)init {
    if ((self = [super init])) {
        _connections = [NSHashTable weakObjectsHashTable];
        _digestSecret = [NSUUID UUID].UUIDString;
        _digestWindows = [[NSMutableDictionary alloc] init];
    }
    return self;
}

- (BOOL)recordDigestCount:(NSUInteger)count key:(NSString *)key expiry:(CFAbsoluteTime)expiry {
    @synchronized(_digestWindows) {
        WSKDigestWindow *window = _digestWindows[key];
        if (!window) {
            if (_digestWindows.count >= 4096) {
                CFAbsoluteTime const now = CFAbsoluteTimeGetCurrent();
                for (NSString *candidate in _digestWindows.allKeys) {
                    if (_digestWindows[candidate].expiry < now) {
                        [_digestWindows removeObjectForKey:candidate];
                    }
                }
                if (_digestWindows.count >= 4096) {
                    return NO;  // Never evict a still-valid nonce to admit another.
                }
            }
            window = [[WSKDigestWindow alloc] init];
            window.expiry = expiry;
            _digestWindows[key] = window;
        }
        if (count > window.highest) {
            NSUInteger const shift = count - window.highest;
            window.seen = shift < 64 ? window.seen << shift : 0;
            window.highest = count;
        }
        NSUInteger const distance = window.highest - count;
        if (distance >= 64 || (window.seen & (UINT64_C(1) << distance))) {
            return NO;
        }
        window.seen |= UINT64_C(1) << distance;
        return YES;
    }
}

- (void)registerConnection:(WSKConnection *)connection {
    @synchronized(self) {
        if (!self.isRevoked) {
            [_connections addObject:connection];
            return;
        }
    }
    [connection closeIfWaitingForRequest];
}

- (void)revoke {
    @synchronized(self) {
        self.revoked = YES;
    }
    // Once revoked the table cannot grow. Take and release the strong snapshot
    // off the server state queue: the last release may run a subclass's -close.
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            for (WSKConnection *connection in self->_connections.allObjects) {
                [connection closeIfWaitingForRequest];
            }
        }
    });
}
@end

@implementation WSKConnection {
    WSKListenerRun *_listenerRun;
    BOOL _admitted;
    BOOL _wireHEAD;
    NSArray<NSString *> *_allowedOrigins;
    NSUInteger _maximumUploadSize;
    WSKUploadBudget *_uploadBudget;
    NSUInteger _remainingResponseBytes;
    dispatch_source_t _keepAliveTimer;
    CFSocketNativeHandle _socket;
    dispatch_queue_t _connectionQueue;
    BOOL _virtualHEAD;

    // Server configuration captured once at accept time. The server re-creates these
    // ivars (e.g. when it rebuilds its listening sockets on a background/foreground
    // cycle) while this connection may still be live on its own queue; reading the
    // server's mutable ivars directly would be a data race (and could momentarily
    // observe nil auth, bypassing authentication). Each connection instead reads its
    // own stable snapshot for its whole life.
    NSString *_serverName;
    NSString *_authenticationRealm;
    NSDictionary<NSString *, NSString *> *_authenticationBasicAccounts;
    NSDictionary<NSString *, NSString *> *_authenticationDigestAccounts;
    NSSet<NSString *> *_allowedHostNames;
    BOOL _shouldAutomaticallyMapHEADToGET;
    NSSet<NSString *> *_registeredMethods;  // Methods SOME handler claims; decides 404 vs 501 for an unmatched request
    NSArray<WSKHandler *> *_handlers;       // The match order this connection was accepted under; see -initWithServer:

    CFHTTPMessageRef _requestMessage;
    WSKRequest *_request;
    WSKHandler *_handler;
    CFHTTPMessageRef _responseMessage;
    WSKResponse *_response;
    NSInteger _statusCode;

    BOOL _opened;

    dispatch_source_t _idleTimer;                // Nil when idle timeouts are disabled
    NSUInteger _pendingIOCount;                  // Accessed on _connectionQueue only
    NSUInteger _chunkScanOffset;                 // Where the next chunk-size-line CRLF search may begin; _connectionQueue only
    NSUInteger _chunkTrailerScanOffset;          // The same, for the trailer's CRLFCRLF search
    NSUInteger _idleCheckedBytes;                // Accessed on _connectionQueue only
    uint64_t _idleCheckedTransmittedBytes;       // Bytes the TCP layer had sent at the last check; _connectionQueue only
    __weak WSKConnectionTicket *_handlerTicket;  // The parked block's strong reference, so it can be revoked
    __weak WSKConnectionTicket *_readerTicket;   // Also owns the write completion, which can capture this connection
    NSUInteger _responseStallTicks;              // Consecutive checks in the response phase with nothing transmitted; _connectionQueue only
    BOOL _idleCheckWasBusy;                      // Accessed on _connectionQueue only
    NSUInteger _headerPhaseTicks;                // Idle ticks elapsed before a request was matched; on _connectionQueue only
    BOOL _requestReceived;                       // Set once the body is fully read and the handler runs; on _connectionQueue only
    BOOL _clientIsHTTP10;                        // The client spoke HTTP/1.0 (or older): no chunked framing, no interim 1xx
    BOOL _earlyChecksRun;                        // Host allow-list and preflight are decided once, as early as the headers allow
    NSInteger _headerFailureStatus;              // Why the header block was rejected; 500 only if nothing more specific applies
    NSInteger _bodyFailureStatus;                // Why the body was rejected; same idiom, because the body readers report only a BOOL
    NSTimeInterval _idleTimeout;                 // Seconds between idle-timer ticks; 0 when idle timeouts are disabled

    // Connection reuse. Deliberately restricted to requests carrying NO body, which is what keeps
    // request smuggling structurally impossible rather than a matter of parsing carefully: a
    // desync is a disagreement about where a body ends, and no body is ever read on a reused
    // connection. Everything else — a body, a refusal, HTTP/1.0, an indeterminate response length
    // — answers and closes exactly as it always has.
    NSTimeInterval _keepAliveTimeout;   // 0 disables reuse entirely, which is the default
    BOOL _requestIsBodyless;            // No Content-Length and no Transfer-Encoding, from the raw header names
    BOOL _requestTargetIsAbsoluteForm;  // The request-target carried its own authority (RFC 9112 §3.2.2), read off the raw request line
    BOOL _willKeepAlive;                // Decided before the headers go out, honoured after the body does
    BOOL _awaitingNextRequest;          // Between requests: the idle rules differ from the header phase
    NSUInteger _requestsServed;         // Bounds how long one client can hold a connection slot

    NSMutableData *_carryOverData;            // Bytes of the NEXT request that arrived in this request's last read
    BOOL _requestLogged;                      // This request's access line and recording are already flushed
    WSKMemoryReservation *_chunkReservation;  // This connection's chunked framing buffer

    // Lingering close. See kLingerTotalSeconds and -_beginLingeringCloseIfNeeded.
    BOOL _lingering;                 // On _connectionQueue only
    NSUInteger _lingerDiscarded;     // Bytes read and thrown away while lingering
    CFAbsoluteTime _lingerDeadline;  // Absolute time the drain must stop
    dispatch_source_t _lingerTimer;  // Nil unless lingering; on _connectionQueue only

#ifdef __WEBSERVERKIT_ENABLE_TESTING__
    BOOL _recordingEnabled;
    NSUInteger _connectionIndex;
    NSString *_requestPath;
    int _requestFD;
    NSString *_responsePath;
    int _responseFD;
#endif
}

+ (void)initialize {
    if (_CRLFData == nil) {
        _CRLFData = [[NSData alloc] initWithBytes:"\r\n" length:2];
        WSK_DCHECK(_CRLFData);
    }

    if (_CRLFCRLFData == nil) {
        _CRLFCRLFData = [[NSData alloc] initWithBytes:"\r\n\r\n" length:4];
        WSK_DCHECK(_CRLFCRLFData);
    }

    if (_continueData == nil) {
        CFHTTPMessageRef const message = CFHTTPMessageCreateResponse(kCFAllocatorDefault, 100, NULL, kCFHTTPVersion1_1);
        _continueData = CFBridgingRelease(CFHTTPMessageCopySerializedMessage(message));
        CFRelease(message);
        WSK_DCHECK(_continueData);
    }

    if (_lastChunkData == nil) {
        _lastChunkData = [[NSData alloc] initWithBytes:"0\r\n\r\n" length:5];
    }
}

- (BOOL)isUsingIPv6 {
    const struct sockaddr *localSockAddr = _localAddressData.bytes;

    return (localSockAddr->sa_family == AF_INET6);
}

// CFHTTPMessageCreateResponse's own reason-phrase table stops at HTTP/1.1 as it stood in 1999,
// so every status registered since gets its class default instead of its name — three are
// emitted in ordinary operation here: 421 (the DNS-rebinding refusal), 424 (PROPPATCH
// atomicity) and 431 (the header cap).
//
// ONLY the fourteen CF gets wrong are supplied. Everything CF already gets right is left to
// CF, so every status the recorded-trace corpus contains still serializes byte for byte —
// the corpus fails on any difference, and rewriting phrases it records would turn a fix into
// a corpus change.
static CFStringRef _ReasonPhraseForStatusCode(NSInteger statusCode) {
    switch (statusCode) {
    case 102:
        return CFSTR("Processing");
    case 208:
        return CFSTR("Already Reported");
    case 421:
        return CFSTR("Misdirected Request");
    case 422:
        return CFSTR("Unprocessable Content");
    case 423:
        return CFSTR("Locked");
    case 424:
        return CFSTR("Failed Dependency");
    case 426:
        return CFSTR("Upgrade Required");
    case 428:
        return CFSTR("Precondition Required");
    case 429:
        return CFSTR("Too Many Requests");
    case 431:
        return CFSTR("Request Header Fields Too Large");
    case 507:
        return CFSTR("Insufficient Storage");
    case 508:
        return CFSTR("Loop Detected");
    case 510:
        return CFSTR("Not Extended");
    case 511:
        return CFSTR("Network Authentication Required");
    default:
        return NULL;  // CF's phrase is correct for this one.
    }
}

// What to tell a client whose request body we would not accept. 500 is a claim that the
// SERVER broke: it invites a retry of something that can never succeed (malformed chunk
// framing, a corrupt gzip stream) and makes a client give up on something that could (a
// momentarily exhausted budget). The typed codes exist so this can tell the truth.
//
// Only the zlib results that mean "the bytes you sent are not a valid stream" are the
// client's. Z_DATA_ERROR and Z_NEED_DICT are; Z_MEM_ERROR is an allocation failure of OURS,
// and inflateInit2 reports through the same domain — so blanket-mapping this domain to 400
// would tell a client its request was malformed because the server ran out of memory.
//
// Anything unrecognised falls through to WSKServerErrorStatusCodeForError, which already maps
// a full volume to 507 and everything else to 500, so the ENOSPC rule has ONE home.
static NSInteger _StatusForBodyError(NSError *error) {
    if (error == nil) {
        return kWSKHTTPStatusCode_InternalServerError;
    }

    if ([error.domain isEqualToString:kZlibErrorDomain]) {
        if ((error.code == Z_DATA_ERROR) || (error.code == Z_NEED_DICT)) {
            return kWSKHTTPStatusCode_BadRequest;
        }

        return kWSKHTTPStatusCode_InternalServerError;
    }

    if ([error.domain isEqualToString:kWSKErrorDomain]) {
        WSKRequestBodyErrorCode const code = (WSKRequestBodyErrorCode)error.code;

        if (code == kWSKRequestBodyError_Malformed) {
            return kWSKHTTPStatusCode_BadRequest;
        }

        if (code == kWSKRequestBodyError_TooLarge) {
            return kWSKHTTPStatusCode_RequestEntityTooLarge;
        }

        if (code == kWSKRequestBodyError_ServerAtCapacity) {
            return kWSKHTTPStatusCode_ServiceUnavailable;
        }
    }

    return WSKServerErrorStatusCodeForError(error);
}

// Records why the body was refused, for the abort that follows. Mirrors _headerFailureStatus:
// the readers hand back a BOOL, so the reason has to be left where the abort can find it.
- (void)_noteBodyFailure:(NSError *)error {
    _bodyFailureStatus = _StatusForBodyError(error);
}

- (void)_initializeResponseHeadersWithStatusCode:(NSInteger)statusCode {
    _statusCode = statusCode;
    _responseMessage = CFHTTPMessageCreateResponse(kCFAllocatorDefault, statusCode, _ReasonPhraseForStatusCode(statusCode), kCFHTTPVersion1_1);
    CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Connection"), CFSTR("Close"));
    CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Server"), (__bridge CFStringRef)_serverName);
    CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Date"), (__bridge CFStringRef)WSKFormatRFC822([NSDate date]));
}

// A textual IP address needs no allow-list entry. The interface set can change under us, so
// enumerating our own addresses would be both racy and incomplete — and the whole check
// rests on the fact that a browser cannot be made to put a literal in "Host" while
// scripting from a domain, so a literal can never be a rebound name.
static BOOL _IsIPAddressLiteral(NSString *host) {
    if (host.length == 0) {
        return NO;
    }

    const char *const value = host.UTF8String;
    struct in_addr address4;
    struct in6_addr address6;
    return (inet_pton(AF_INET, value, &address4) == 1) || (inet_pton(AF_INET6, value, &address6) == 1);
}

// Is this a syntactically plausible reg-name (RFC 3986 §3.2.2: unreserved / pct-encoded /
// sub-delims)? Decides 400-versus-421 on the Host refusal path — RFC 9112 §3.2 requires 400 for
// an INVALID field value, and a 421 there instead invites the client to retry the same malformed
// bytes at another origin. Deliberately not consulted on the admission path, so an allow-list
// entry an operator spelled unusually keeps working.
static BOOL _IsSyntacticallyValidRegName(NSString *name) {
    if (name.length == 0) {
        return NO;
    }

    for (NSUInteger i = 0; i < name.length; i++) {
        unichar const character = [name characterAtIndex:i];
        BOOL const unreserved = ((character >= 'a') && (character <= 'z')) || ((character >= 'A') && (character <= 'Z')) ||
                                ((character >= '0') && (character <= '9')) ||
                                (character == '-') || (character == '.') || (character == '_') || (character == '~');
        BOOL const subDelimOrEscape = (character == '!') || (character == '$') || (character == '&') || (character == '\'') ||
                                      (character == '(') || (character == ')') || (character == '*') || (character == '+') ||
                                      (character == ',') || (character == ';') || (character == '=') || (character == '%');

        if (!unreserved && !subDelimOrEscape) {
            return NO;
        }
    }

    return YES;
}

// Refuse a request whose "Host" names something this server does not answer to. This is the
// only defence against DNS rebinding: once a page on evil.example repoints its DNS here, the
// browser treats it as same-origin, so CORS, Origin comparison and CSRF tokens are all
// satisfied — but the browser still sends the name the page was loaded from. See

- (WSKResponse *)_rejectIfHostNotAllowed {
    NSString *authority = _request.headers[@"Host"];

    // RFC 9112 §3.2.2: with an absolute-form request-target the origin server MUST ignore the
    // Host header and validate the TARGET's authority — of the two, Host is the one this check
    // used, i.e. the more attacker-shaped input won. CFHTTPMessageCopyRequestURL preserves the
    // target as sent, so the URL carries a host exactly when the request line was absolute-form.
    // This does not move the rebinding defence (a rebound browser sends origin-form), it makes
    // the absolute-form spelling answer the same way its origin-form spelling always has.
    NSURL *const requestURL = _request.URL;
    NSString *const targetHost = _requestTargetIsAbsoluteForm ? requestURL.host : nil;

    if (targetHost.length) {
        NSNumber *const targetPort = requestURL.port;
        // NSURL hands an IPv6 literal back without its brackets; restore the header spelling so
        // one parse below serves both sources.
        NSString *const bracketedHost = [targetHost containsString:@":"] ? [NSString stringWithFormat:@"[%@]", targetHost] : targetHost;
        authority = targetPort ? [NSString stringWithFormat:@"%@:%@", bracketedHost, targetPort] : bracketedHost;
    }

    _request.effectiveAuthority = authority;
    // Only HTTP/1.0 can omit Host. The wire parser checks HTTP/1.1 before routing.
    if (authority.length == 0) {
        return nil;
    }

    // Split by the shared authority parser (see WSKSplitAuthority): WebDAV's Destination check
    // asks the same question of the same grammar, and one home is what stops the two drifting.
    // It strips the DNS root label from the *name*, not from the end of the whole value, so
    // "name.local.:8080" normalizes as well as "name.local.".
    NSString *name = nil;
    NSString *portText = nil;
    BOOL isBracketed = NO;

    if (!WSKSplitAuthority(authority, &name, &portText, &isBracketed)) {
        return [self _invalidHostResponseForAuthority:authority];
    }

    // An allow-list entry may pin a port ("files.example:8080"), and such an entry is
    // deliberately honoured verbatim — including its port — so rebuild the canonical
    // authority and try that before validating the port against this connection.
    NSString *const canonical = portText.length
                                    ? [NSString stringWithFormat:(isBracketed ? @"[%@]:%@" : @"%@:%@"), name, portText]
                                    : (isBracketed ? [NSString stringWithFormat:@"[%@]", name] : name);

    if ([_allowedHostNames containsObject:canonical]) {
        return nil;
    }

    // A stated port must be syntactically a port, but it is deliberately NOT required to equal
    // the one this connection arrived on — requiring that refuses every deployment behind a
    // port-translating hop (the client states the port it dialled, the hop forwards to a
    // different one), which is precisely the priority deployment: Tailscale Serve terminating
    // TLS on 443 and forwarding to an ephemeral local port.
    //
    // Dropping it costs no security, which is the whole reason it can go. The DNS-rebinding
    // defence turns entirely on the NAME: an attacker who repoints DNS still cannot make a browser
    // put a raw IP literal or a name we accept into Host, and he controls the port he targets
    // either way, so matching it proves nothing about who is asking. An entry that DOES pin a port
    // is still honoured verbatim, by the canonical comparison above, so a deployment that wants the
    // stricter behaviour can still ask for it explicitly.
    if (portText.length) {
        BOOL digitsOnly = (portText.length <= 5);

        for (NSUInteger i = 0; digitsOnly && (i < portText.length); i++) {
            unichar const character = [portText characterAtIndex:i];
            digitsOnly = ((character >= '0') && (character <= '9'));
        }

        if (!digitsOnly) {
            return [self _invalidHostResponseForAuthority:authority];
        }
    }

    if (_IsIPAddressLiteral(name) || [_allowedHostNames containsObject:name]) {
        return nil;
    }

    // RFC 9112 §3.2 splits the refusals: a value that is not even a syntactically valid
    // authority answers 400, while a well-formed name this server does not serve answers 421.
    // The syntax question is asked only on the refusal path, deliberately: an exact allow-list
    // match was admitted above, so an operator who explicitly listed an odd spelling keeps it.
    // A bracketed form reaching this point is always invalid — every valid IPv6 literal was
    // admitted by _IsIPAddressLiteral.
    if (isBracketed || !_IsSyntacticallyValidRegName(name)) {
        return [self _invalidHostResponseForAuthority:authority];
    }

    return [self _misdirectedResponseForHost:authority];
}

- (WSKResponse *)_misdirectedResponseForHost:(NSString *)hostHeader {
    NSString *const accepted = [[[_allowedHostNames allObjects] sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "];
    // Deliberately loud. This is the check most likely to surprise a deployment nobody
    // anticipated, and a quiet refusal would present as "the server just doesn't work".
    WSK_LOG_ERROR(@"Refusing \"%@ %@\" from %@: host \"%@\" is not one this server answers to (accepted: %@, plus any IP address literal). Set WSKOption_AllowedHostNames if this name is legitimate.",
                  _request.method,
                  _request.logPath,
                  self.remoteAddressString,
                  hostHeader,
                  accepted);
    return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_MisdirectedRequest
                                             message:@"Host \"%@\" is not served here. Accepted: %@, or any IP address. Set WSKOption_AllowedHostNames to add one.", hostHeader, accepted];
}

// RFC 9112 §3.2: a Host whose field value is not a syntactically valid authority answers 400 —
// the message itself is broken, which is a different statement from 421's "well-formed, but not
// a name this server answers to". Logged just as loudly: a deployment tripping this is almost
// certainly a client or proxy bug worth seeing.
- (WSKResponse *)_invalidHostResponseForAuthority:(NSString *)authority {
    WSK_LOG_ERROR(@"Refusing \"%@ %@\" from %@: \"%@\" is not a syntactically valid authority (RFC 9112 §3.2)",
                  _request.method,
                  _request.logPath,
                  self.remoteAddressString,
                  authority);
    return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Invalid \"Host\" header \"%@\"", authority];
}

// RFC 9110 §9.3.4: an origin server MUST answer 400 to a PUT carrying "Content-Range", "since the
// target resource may be truncated by the partial content and the client may not be aware of that".
// It was honoured as an ordinary whole-body write instead: a 3-byte body under
// "Content-Range: bytes 0-2/10" was stored as the complete representation under a 201, and the
// range's OFFSET was ignored too ("bytes 5-7/10" also wrote at offset 0) — the complete,
// well-formed, WRONG response this codebase keeps finding. curl -C - puts the header on the wire
// for upload resume, so an everyday client reaches it.
//
// Lives here, in the connection's header-time refusal path, rather than in WebDAV's performPUT:
// for two reasons: the rule is RFC 9110's and applies to any PUT handler a host app registers, not
// only to the one PUT in this tree; and refusing on headers means a large partial body is never
// spooled to disk first.
//
// Scoped to PUT because that is where the RFC scopes it. Content-Range on a method for which it
// has no defined meaning is ignored, not fatal.
- (WSKResponse *)_rejectIfPUTCarriesContentRange {
    if (![_request.method isEqualToString:@"PUT"]) {
        return nil;
    }

    NSString *const contentRange = _HeaderValueForName(_request.headers, @"Content-Range");

    if (contentRange == nil) {
        return nil;
    }

    WSK_LOG_WARNING(@"Refusing PUT on \"%@\" carrying 'Content-Range: %@': a partial PUT would be stored as the whole entity", _request.logPath, contentRange);
    return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest
                                             message:@"A 'Content-Range' header is not allowed on a PUT (RFC 9110 §9.3.4)"];
}

// The Host allow-list and authentication both decide on headers alone, so they can be
// settled before a body is read — and they must be, or a client we are going to refuse
// still gets to make the server spool an unbounded body into NSTemporaryDirectory()
// first. Runs at most once per request: the body path consults it before reading, and
// -_startProcessingRequest consults it for the body-less path. A rejection never reaches
// -_startProcessingRequest, so returning nil for an already-run check is unambiguous.
- (WSKResponse *)_responseForRejectedRequest {
    if (_earlyChecksRun) {
        return nil;
    }

    _earlyChecksRun = YES;

    // Ahead of -preflightRequest: deliberately. That method is a documented subclassing
    // point, and a subclass that does not call super must not be able to switch this off.
    WSKResponse *const misdirectedResponse = [self _rejectIfHostNotAllowed];

    if (misdirectedResponse) {
        return misdirectedResponse;
    }

    WSKResponse *const contentRangeResponse = [self _rejectIfPUTCarriesContentRange];

    if (contentRangeResponse) {
        return contentRangeResponse;
    }

    WSKResponse *const rejection = [self preflightRequest:_request];
    return rejection ? rejection : [_server preflightRequest:_request];
}

// A request is eligible for connection reuse only if it carries NO body framing at all. Read from
// the RAW header names rather than from -[WSKRequest hasBody], which keys on _contentType and is
// only equivalent to "has a body" because -initWithMethod: maintains that correspondence thirty
// lines away. Basing a framing decision on a second spelling of the rule is how this codebase's
// defects usually start — and the difference is not theoretical: "Transfer-Encoding: identity" sets
// no content type, so -hasBody answers NO for a request that DOES carry transfer-coding framing,
// which is exactly the shape a TE.CL desync is built from.
//
// Matched case-insensitively over every key, rather than by subscripting the two standard
// spellings, because CFHTTPMessageCopyAllHeaderFields only standardizes the names it
// recognises — a lookup that matters is done over the keys, never one spelling.
static NSString *_HeaderValueForName(NSDictionary *headers, NSString *name) {
    for (NSString *key in headers) {
        if ([key caseInsensitiveCompare:name] == NSOrderedSame) {
            return headers[key];
        }
    }

    return nil;
}

static BOOL _HeadersCarryNoBodyFraming(NSDictionary *headers) {
    for (NSString *name in headers) {
        if (([name caseInsensitiveCompare:@"Content-Length"] == NSOrderedSame) ||
            ([name caseInsensitiveCompare:@"Transfer-Encoding"] == NSOrderedSame)) {
            return NO;
        }
    }

    return YES;
}

// Darwin reports POLLHUP on a received FIN even when unread bytes precede it. A one-byte
// peek alone keeps seeing those bytes forever. Neither check consumes the next pipelined
// request, and both are nonblocking so a live slow handler keeps its full allowance.
static BOOL _SocketPeerHasClosed(int socket) {
    struct pollfd descriptor = {.fd = socket, .events = POLLIN};

    if ((poll(&descriptor, 1, 0) > 0) && (descriptor.revents & (POLLHUP | POLLERR))) {
        return YES;
    }

    char byte = 0;
    ssize_t const peeked = recv(socket, &byte, 1, MSG_PEEK | MSG_DONTWAIT);

    return (peeked == 0);
}

// 2xx, the range where a bodiless response is a SUCCESSFUL one the client will want to follow with
// another request. Refusals are framed by the close on purpose; see the Content-Length branch.
static BOOL _StatusIsSuccessful(NSInteger statusCode) {
    return (statusCode >= 200) && (statusCode < 300);
}

// RFC 9112 §6.3 rule 1: a 1xx, 204 or 304 response ends at the first empty line after its header
// fields, "regardless of the header fields present in the message". Its length is settled by the
// STATUS, so it delimits itself with no Content-Length and cannot desynchronize a reused
// connection — the one case where the length test below has nothing to test.
static BOOL _StatusDelimitsItself(NSInteger statusCode) {
    return ((statusCode >= 100) && (statusCode < 200)) ||
           (statusCode == kWSKHTTPStatusCode_NoContent) ||
           (statusCode == kWSKHTTPStatusCode_NotModified);
}

// Every condition that must hold for this connection to carry another request. Evaluated once, with
// the response in hand, immediately before the header block that announces the decision goes out.
- (BOOL)_shouldKeepConnectionAlive {
    if (_listenerRun.isRevoked || _keepAliveTimeout <= 0.0) {
        return NO;  // Disabled, which is the default: one request per connection, as before.
    }

    // No body was read, so no body bytes can be left unconsumed and there is nothing for this
    // server and an intermediary to disagree about. This is the whole basis of the guarantee.
    if (!_requestIsBodyless) {
        return NO;
    }

    // HTTP/1.0 has no persistent connections by default, and this server does not implement the
    // "Connection: keep-alive" extension it would need. It is also the client for which the
    // response may be framed by connection close.
    if (_clientIsHTTP10) {
        return NO;
    }

    // Note the nil guard: messaging nil returns a ZEROED struct, so a missing Connection header
    // gives {0, 0} and `location != NSNotFound` is true — which made this refuse every request that
    // did not send the header, i.e. all of them. It failed safe, so nothing was unsafe; the feature
    // was simply never on.
    NSString *const connectionHeader = _HeaderValueForName(_request.headers, @"Connection");

    if (connectionHeader && ([connectionHeader rangeOfString:@"close" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
        return NO;  // The client asked us not to.
    }

    // The response must state its own length, or the client cannot tell where it ends without
    // waiting for the close that reuse is avoiding. A chunked response frames itself; a 304 or 204
    // is framed by its status; anything else needs Content-Length.
    //
    // The -hasBody clause mirrors the serializer: a response with no body now states
    // "Content-Length: 0", so it frames itself and may be followed by another request. Without it
    // every DAV OPTIONS, MKCOL, COPY/MOVE 201 and collection GET closed its connection.
    //
    // The status clause is not a refinement — without it the substituted 304 (minted bare, so it
    // states no length) closed every connection it went out on, which is precisely the
    // revalidation traffic reuse exists to serve: files are no-cache by default, so a browser
    // re-viewing a page of images conditionally re-requests each one and paid a new connection for
    // every 304 it got back.
    if (![self _shouldChunkResponse] && (_response.contentLength == NSUIntegerMax) &&
        !_StatusDelimitsItself(_response.statusCode) &&
        ([_response hasBody] || !_StatusIsSuccessful(_response.statusCode))) {
        return NO;
    }

    // A bound on how long one client can hold a slot. With kWSKMaxConnections at 128 and a browser
    // opening six per origin, unbounded reuse would let a handful of tabs occupy the server
    // indefinitely — the cap that binds in practice is the connection pool, not this.
    if (_requestsServed + 1 >= kMaxRequestsPerConnection) {
        return NO;
    }

    return YES;
}

// Everything the next request must not inherit. Kept adjacent to the ivar block it mirrors,
// because a field added there and forgotten here is a cross-request state leak — a defect class
// this connection could not previously have, since it never served a second request.
- (void)_resetForNextRequest {
    if (_requestMessage) {
        CFRelease(_requestMessage);
        _requestMessage = NULL;
    }

    if (_responseMessage) {
        CFRelease(_responseMessage);
        _responseMessage = NULL;
    }

    _request = nil;
    _response = nil;
    _handler = nil;
    _statusCode = 0;
    _admitted = NO;
    _wireHEAD = NO;
    _virtualHEAD = NO;
    _requestReceived = NO;
    _responseStallTicks = 0;
    _earlyChecksRun = NO;
    _requestIsBodyless = NO;
    _willKeepAlive = NO;
    _clientIsHTTP10 = NO;
    _headerFailureStatus = kWSKHTTPStatusCode_InternalServerError;
    _bodyFailureStatus = kWSKHTTPStatusCode_InternalServerError;
    _chunkReservation = nil;  // Named in the reuse ivar block, so it is cleared here like the rest
    _headerPhaseTicks = 0;    // Or the second request inherits the first's deadline and is killed early.
    // _requestLogged is deliberately NOT cleared here, and this note exists so the omission reads
    // as a decision rather than the leak this method exists to prevent. It is cleared where the
    // next request's header block actually ARRIVES: this reset runs whether or not another request
    // ever comes, so clearing it here would leave the connection believing it still owed a log line
    // for the request it just finished, and -close would write a second, emptied-out one.

#ifdef __WEBSERVERKIT_ENABLE_TESTING__
    _requestPath = nil;
    _responsePath = nil;
    _requestFD = 0;
    _responseFD = 0;
#endif
}

// The end of a response. Either the connection carries another request or it is simply released,
// which is what closes it — the same unwind as before this existed.
- (void)_finishConnectionOrReadNextRequest {
    if (!_willKeepAlive || _listenerRun.isRevoked) {
        [self _beginLingeringCloseIfNeeded];
        return;
    }

    // Flush this request's log line and any recording while its state is still live. NOT -close:
    // that is the connection-level subclassing hook, documented as the partner of -open ("called
    // when the connection is opened", and able to REJECT it by returning NO), so it is meaningful
    // only once per connection. Calling it per request gave a host app pairing the two — allocate
    // in one, release in the other — one open and N closes.
    [self _flushRequestRecordAndLog];
    _requestsServed += 1;
    [self _resetForNextRequest];
    _awaitingNextRequest = YES;
    if (!_carryOverData.length) {
        _keepAliveTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _connectionQueue);
        double const nanoseconds = ceil(_keepAliveTimeout * NSEC_PER_SEC);
        int64_t const delay = (int64_t)nanoseconds;
        dispatch_source_set_timer(_keepAliveTimer, dispatch_time(DISPATCH_TIME_NOW, delay), DISPATCH_TIME_FOREVER, 0);
        __weak WSKConnection *weakSelf = self;
        dispatch_source_set_event_handler(_keepAliveTimer, ^{
            WSKConnection *const connection = weakSelf;
            if (connection && connection->_awaitingNextRequest) {
                shutdown(connection->_socket, SHUT_RDWR);
            }
        });
        dispatch_resume(_keepAliveTimer);
    }
    [self _readRequestHeaders];
}

- (void)closeIfWaitingForRequest {
    dispatch_async(_connectionQueue, ^{
        if (!self->_admitted) {
            shutdown(self->_socket, SHUT_RDWR);
        }
    });
}

// The terminal step for a connection that will not be reused. Called once the response's write
// chain has completed, so everything this connection intends to send is already queued.
//
// Does NOTHING when the receive queue is empty, which is the overwhelmingly common case: an
// ordinary GET, and every request in the trace corpus, closes byte-identically to before.
//
// When data IS still arriving, shutdown(SHUT_WR) first. That flushes the response and tells the
// client we are done writing, so a well-behaved client stops sending and closes, and the drain
// below ends at EOF within a round trip. Draining WITHOUT the half-close — nginx's lingering_close
// shape — was rejected: a client uploading 64 MB never reaches EOF inside any sane bound, so the
// drain would hit its cap with data still unread and close, reproducing the exact RST this exists
// to prevent.
//
// The dispatch_read block retains self, so -dealloc — and with it close(_socket) — is deferred
// until draining finishes. No descriptor escapes this object and slot accounting is unchanged.
- (void)_beginLingeringCloseIfNeeded {
    if (_server.isStopping) {
        return;
    }

    if (_lingering) {
        return;
    }

    if (!WSKSocketHasUnreadInboundData(_socket)) {
        return;
    }

    _lingering = YES;
    _lingerDiscarded = 0;
    _lingerDeadline = CFAbsoluteTimeGetCurrent() + kLingerTotalSeconds;
    shutdown(_socket, SHUT_WR);
    WSK_LOG_DEBUG(@"Lingering before close on socket %i", _socket);
    [self _armLingerTimer];
    [self _lingerDrain];
}

// Bounds the wait BETWEEN reads. dispatch_read has no timeout of its own, so a client that stops
// sending without closing would leave the read outstanding until the idle timer noticed. Firing
// shuts the read side down, which completes that read with EOF and ends the drain through its
// normal path — the same technique the idle timer uses, rather than a second way to tear down.
- (void)_armLingerTimer {
    if (_lingerTimer == nil) {
        _lingerTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _connectionQueue);
        __weak WSKConnection *weakSelf = self;
        dispatch_source_set_event_handler(_lingerTimer, ^{
            WSKConnection *const strongSelf = weakSelf;

            if (strongSelf == nil) {
                return;
            }

            WSK_LOG_DEBUG(@"Lingering close went quiet on socket %i", strongSelf->_socket);
            [strongSelf _cancelLingerTimer];
            shutdown(strongSelf->_socket, SHUT_RD);
        });
        dispatch_resume(_lingerTimer);
    }

    dispatch_source_set_timer(_lingerTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kLingerGapSeconds * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER,
                              (uint64_t)(0.05 * NSEC_PER_SEC));
}

- (void)_cancelLingerTimer {
    if (_lingerTimer) {
        dispatch_source_cancel(_lingerTimer);
        _lingerTimer = nil;
    }
}

// Counted as pending socket I/O exactly like every other async read and write on this connection
// (-readData:withLength:completionBlock: and -writeData:withCompletionBlock: do the same, guard and
// all), so "async socket I/O is visible to the idle timer" keeps ONE home instead of two spellings.
//
// Without it -_checkIdleTimeout reads waitingOnSocket == NO for the whole drain and its starvation
// guard cannot fire, leaving the drain relying solely on its own two exits — and both the discard cap
// and the deadline are evaluated INSIDE the handler, so neither can end a drain whose handler is not
// running. Restoring the timer's visibility is the reason this is here.
//
// Recorded honestly, because the stronger claim was mine and it did not survive measurement: the
// severity first argued for this change — that a client going silent mid-drain pins its slot
// PERMANENTLY — could NOT be reproduced. Driven with paced, unpaced and single-burst clients, the
// drain always terminated promptly, because dispatch_read hands over whatever is available instead
// of waiting for a full kLingerReadChunk. So this is a consistency fix that restores an intended
// backstop, not the fix for a demonstrated hang.
//
// What DOES need its own bound is the gap BETWEEN reads: a client that goes silent without closing
// leaves the last dispatch_read outstanding, and nothing but the idle timer (~30s at the default)
// would otherwise end it. -_armLingerTimer/-_cancelLingerTimer tighten that to kLingerGapSeconds —
// a tightening on top of an already-bounded drain, not a fix for an unbounded one.
- (void)_lingerDrain {
    if (_idleTimer) {
        dispatch_async(_connectionQueue, ^{  // Enqueued ahead of dispatch_read's handler on the same serial queue, so the increment always runs first
            self->_pendingIOCount += 1;
        });
    }

    dispatch_read(_socket, kLingerReadChunk, _connectionQueue, ^(dispatch_data_t data, int error) {
        if (self->_idleTimer) {
            self->_pendingIOCount -= 1;
        }

        if (self->_server.isStopping) {
            WSK_LOG_DEBUG(@"Abandoning lingering close on socket %i: server is stopping", self->_socket);
            [self _cancelLingerTimer];
            return;
        }

        size_t const received = data ? dispatch_data_get_size(data) : 0;

        if (error != 0) {
            WSK_LOG_DEBUG(@"Lingering close drain failed on socket %i: %s (%i)", self->_socket, strerror(error), error);
            [self _cancelLingerTimer];
            return;  // Done: the block's reference to self goes away and -dealloc closes the socket
        }

        if (received == 0) {
            WSK_LOG_DEBUG(@"Lingering close drained to EOF on socket %i", self->_socket);
            [self _cancelLingerTimer];
            return;  // Done: the block's reference to self goes away and -dealloc closes the socket
        }

        self->_lingerDiscarded += received;

        if (self->_lingerDiscarded >= (NSUInteger)kLingerDiscardCap) {
            WSK_LOG_DEBUG(@"Lingering close hit its discard cap on socket %i", self->_socket);
            [self _cancelLingerTimer];
            return;
        }

        if (CFAbsoluteTimeGetCurrent() >= self->_lingerDeadline) {
            WSK_LOG_DEBUG(@"Lingering close hit its deadline on socket %i", self->_socket);
            [self _cancelLingerTimer];
            return;
        }

        [self _armLingerTimer];
        [self _lingerDrain];
    });
}

- (void)_startProcessingRequest {
    WSK_DCHECK(_responseMessage == NULL);
    _requestReceived = YES;  // Nothing further is read from the socket for this request

    WSKResponse *const rejectionResponse = [self _responseForRejectedRequest];

    if (rejectionResponse) {
        [self _finishProcessingRequest:rejectionResponse];
    } else {
        // Guard against an async handler that invokes its completion block more than
        // once: a second call would overwrite _responseMessage (leaking the first
        // CFHTTPMessageRef) and race a second write chain on the same socket.
        // Ownership travels through the ticket rather than a direct capture of self; see
        // WSKConnectionTicket. _handlerTicket is weak, so the block stays the only owner.
        WSKConnectionTicket *const ticket = [[WSKConnectionTicket alloc] init];
        ticket.connection = self;
        _handlerTicket = ticket;
        [self processRequest:_request
                  completion:^(WSKResponse *processResponse) {
                      WSKConnection *const owner = ticket.connection;

                      if (owner == nil) {
                          return;
                      }

                      _PerformOnConnectionQueue(owner->_connectionQueue, ^{
                          WSKConnection *const connection = ticket.connection;
                          ticket.connection = nil;

                          if (connection == nil) {
                              return;  // Already completed or revoked after disconnect.
                          }

                          connection->_handlerTicket = nil;
                          [connection _finishProcessingRequest:processResponse];
                      });
                  }];
    }
}

// Chunked transfer coding was introduced in HTTP/1.1. Sending it to a 1.0 client makes it
// read the chunk-size lines as part of the entity body — a silently corrupted download
// rather than an error. Falling back to identity framing is safe here precisely because
// every response already carries "Connection: Close" and the connection serves one request:
// end-of-body by connection close is well defined, which is exactly how HTTP/1.0 did it.
- (void)_readRequestBodyWithInitialData:(NSData *)initialData {
    if (_request.usesChunkedTransferEncoding) {
        [self _readChunkedBodyWithInitialData:initialData];
    } else {
        [self _readBodyWithLength:_request.contentLength initialData:initialData];
    }
}

- (BOOL)_shouldChunkResponse {
    return _response.usesChunkedTransferEncoding && !_clientIsHTTP10 &&
           !_StatusDelimitsItself(_response.statusCode) && _response.statusCode != kWSKHTTPStatusCode_ResetContent;
}

- (WSKResponse *)_responseBySelectingContentEncoding:(WSKResponse *)response forRequest:(WSKRequest *)request {
    if (!response.isGZipContentEncodingEnabled || !response.hasBody) {
        return response;
    }

    // Every variant of this opted-in resource depends on Accept-Encoding, including identity
    // and generated 304s. Consolidate case-variant keys before the serializer overwrites them.
    NSMutableArray<NSString *> *const varyHeaders = [NSMutableArray array];
    NSMutableArray<NSString *> *const varyTokens = [NSMutableArray array];
    NSMutableSet<NSString *> *const seenTokens = [NSMutableSet set];
    for (NSString *const header in response.additionalHeaders) {
        if ([header caseInsensitiveCompare:@"Vary"] != NSOrderedSame) {
            continue;
        }

        [varyHeaders addObject:header];

        for (NSString *const component in [response.additionalHeaders[header] componentsSeparatedByString:@","]) {
            NSString *const token = [component stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSString *const lowerToken = token.lowercaseString;

            if (token.length && ![seenTokens containsObject:lowerToken]) {
                [varyTokens addObject:token];
                [seenTokens addObject:lowerToken];
            }
        }
    }

    for (NSString *const header in varyHeaders) {
        [response setValue:nil forAdditionalHeader:header];
    }

    if (![seenTokens containsObject:@"accept-encoding"]) {
        [varyTokens addObject:@"Accept-Encoding"];
    }

    NSString *const vary = [seenTokens containsObject:@"*"] ? @"*" : [varyTokens componentsJoinedByString:@", "];
    [response setValue:vary forAdditionalHeader:@"Vary"];

    // Range offsets describe identity bytes. A client forbidding identity cannot receive that
    // partial representation; report negotiation failure instead of compressing those offsets.
    BOOL const useGZip = request.prefersGzipContentEncoding && !response.isPartialContent;
    response.gzipContentEncodingEnabled = useGZip;

    if (!useGZip) {
        if (!request.acceptsIdentityContentEncoding) {
            WSKResponse *const refusal = [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotAcceptable
                                                                           message:@"No acceptable content encoding for this response"];
            [refusal setValue:vary forAdditionalHeader:@"Vary"];
            return refusal;
        }

        return response;
    }

    // Selection precedes preconditions. Use a distinct opaque value so a cached identity body
    // cannot revalidate as gzip. The tag is WEAK: asynchronous flush boundaries can change gzip
    // bytes without changing the source representation. It must never authorize byte resumption.
    if (response.eTag != nil) {
        NSString *const encodedTag = [[response.eTag dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
        response.eTag = [NSString stringWithFormat:@"W/\"wsk-gzip-%@\"", encodedTag];
    }

    // A date issued for gzip could otherwise authorize an identity-file If-Range response.
    // Identity retains its sealed date (including Finder's date-based resume support).
    response.lastModifiedDate = nil;
    return response;
}

// http://www.w3.org/Protocols/rfc2616/rfc2616-sec10.html
- (void)_finishProcessingRequest:(WSKResponse *)response {
    WSK_DCHECK(_responseMessage == NULL);
    BOOL hasBody = NO;

    if (response) {
        response = [self overrideResponse:response forRequest:_request];
        // A handler completes the request exactly once. A 1xx alone would leave
        // the client waiting for a final response, even across connection reuse.
        // The protocol's own 100 Continue is sent separately during the body read.
        if (response.statusCode >= 100 && response.statusCode < 200) {
            WSK_LOG_ERROR(@"Invalid final response status %ld on socket %i", (long)response.statusCode, _socket);
            response = nil;  // Use the same closing 500 as a missing response.
        }
    }

    if (response) {
        if ([response hasBody] && !_StatusDelimitsItself(response.statusCode) && response.statusCode != kWSKHTTPStatusCode_ResetContent) {
            [response prepareForReading];
            hasBody = !_wireHEAD;
            _remainingResponseBytes = response.contentLength;
        }

        NSError *error = nil;

        if (hasBody && ![response performOpen:&error]) {
            WSK_LOG_ERROR(@"Failed opening response body for socket %i: %@", _socket, error);
        } else {
            _response = response;
        }
    }

    if (_response) {
        [self _initializeResponseHeadersWithStatusCode:_response.statusCode];

        if (_response.lastModifiedDate) {
            CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Last-Modified"), (__bridge CFStringRef)WSKFormatRFC822((NSDate *)_response.lastModifiedDate));
        }

        if (_response.eTag) {
            CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("ETag"), (__bridge CFStringRef)_response.eTag);
        }

        // 304 joins the 2xx range because RFC 9110 §15.4.5 asks a Not Modified to carry the header
        // fields a 200 would have, naming Cache-Control among them: a cache UPDATES its stored
        // entry from the 304, so omitting the directive silently weakens the freshness the 200
        // stated. The substituted response already copies cacheControlMaxAge across (see
        // -overrideResponse:), so this gate was the only thing standing between that value and the
        // wire — it made the copy dead code.
        if (((_response.statusCode >= 200) && (_response.statusCode < 300)) ||
            (_response.statusCode == kWSKHTTPStatusCode_NotModified)) {
            if (_response.cacheControlMaxAge > 0) {
                BOOL const privateCache = _authenticationBasicAccounts || _authenticationDigestAccounts || _request.headers[@"Authorization"];
                NSString *const policy = [NSString stringWithFormat:@"max-age=%lu, %@", (unsigned long)_response.cacheControlMaxAge, privateCache ? @"private" : @"public"];
                CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Cache-Control"), (__bridge CFStringRef)policy);
            } else {
                CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Cache-Control"), CFSTR("no-cache"));
            }
        }

        if (_response.contentType != nil) {
            CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Content-Type"), (__bridge CFStringRef)WSKNormalizeHeaderValue(_response.contentType));
        }

        if (_response.statusCode == kWSKHTTPStatusCode_ResetContent ||
            (!hasBody && !_wireHEAD && !_StatusDelimitsItself(_response.statusCode) && _response.contentLength != NSUIntegerMax)) {
            CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Content-Length"), CFSTR("0"));
        } else if (!_StatusDelimitsItself(_response.statusCode) && (_response.contentLength != NSUIntegerMax)) {
            CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Content-Length"), (__bridge CFStringRef)[NSString stringWithFormat:@"%lu", (unsigned long)_response.contentLength]);
        } else if (![_response hasBody] && _StatusIsSuccessful(_response.statusCode) && !_StatusDelimitsItself(_response.statusCode)) {
            // A response that will send no body and whose STATUS does not settle its length has to
            // say so, or the client cannot tell where it ends without waiting for the close. That
            // made every DAV OPTIONS, MKCOL, COPY/MOVE 201 and collection GET close its connection
            // on a keep-alive server — the sibling of the 304 case one status class over, and the
            // same traffic Finder generates constantly. 1xx/204/304 are excluded because RFC 9112
            // §6.3 rule 1 frames them by status "regardless of the header fields present".
            //
            // -hasBody, NOT "we are not chunking": a response of UNKNOWN length still has a body,
            // and for an HTTP/1.0 client -_shouldChunkResponse is NO because 1.0 has no chunked
            // encoding — such a response is framed by the close. The first version of this used
            // that condition and announced "Content-Length: 0" over a streamed body it then sent,
            // which is a desync, not a framing fix. The test below pins it.
            //
            // 2xx only, which is narrower than "not 1xx/204/304": a REFUSAL closes the connection by
            // construction here, and that is deliberate — every abort and every path that does not
            // reach this point inherits the "Close" default. Letting a bodiless 404 state its length
            // made it keep-alive-eligible and broke that, so the refusal paths are left alone.
            CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Content-Length"), CFSTR("0"));
        }

        if ([self _shouldChunkResponse]) {
            CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Transfer-Encoding"), CFSTR("chunked"));
        }

        [_response.additionalHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *obj, BOOL *stop) {
            NSString *const field = key.lowercaseString;
            if ([field isEqualToString:@"content-length"] || [field isEqualToString:@"transfer-encoding"] ||
                [field isEqualToString:@"connection"] || [field isEqualToString:@"keep-alive"]) {
                return;  // Only the serializer knows the final wire framing.
            }
            CFHTTPMessageSetHeaderFieldValue(self->_responseMessage, (__bridge CFStringRef)key, (__bridge CFStringRef)obj);
        }];

        // Decided here rather than in -_initializeResponseHeadersWithStatusCode:, which sets
        // "Close" unconditionally. That default is what makes every abort, every refusal and every
        // path that does not reach this point close the connection by construction rather than by
        // remembering to.
        _willKeepAlive = [self _shouldKeepConnectionAlive];

        if (_willKeepAlive) {
            double const seconds = ceil(_keepAliveTimeout);
            CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Connection"), CFSTR("keep-alive"));
            CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Keep-Alive"), (__bridge CFStringRef)[NSString stringWithFormat:@"timeout=%i, max=%i", (int)seconds, (int)(kMaxRequestsPerConnection - _requestsServed - 1)]);
        }

        [self writeHeadersWithCompletionBlock:^(BOOL success) {
            if (success) {
                if (hasBody) {
                    [self writeBodyWithCompletionBlock:^(BOOL successInner) {
                        [self->_response performClose];  // TODO: There's nothing we can do on failure as headers have already been sent

                        // Only a body that went out whole leaves the stream at a known
                        // position; after a partial write the client cannot tell where the
                        // next response begins, so the connection has to end.
                        if (successInner) {
                            [self _finishConnectionOrReadNextRequest];
                        }
                    }];
                } else {
                    [self _finishConnectionOrReadNextRequest];
                }
            } else if (hasBody) {
                [self->_response performClose];
            }
        }];
    } else {
        [self abortRequest:_request withStatusCode:kWSKHTTPStatusCode_InternalServerError];
    }
}

- (void)_readBodyWithLength:(NSUInteger)length initialData:(NSData *)initialData {
    NSError *error = nil;

    if (![_request performOpen:&error]) {
        WSK_LOG_ERROR(@"Failed opening request body for socket %i: %@", _socket, error);
        // The error was populated and thrown away. It carries real information: a multipart body
        // with no usable boundary is malformed (400), and an open(2) that fails ENOSPC is a full
        // volume (507) — the same errno the very next call would have mapped correctly.
        [self _noteBodyFailure:error];
        [self abortRequest:_request withStatusCode:_bodyFailureStatus];
        return;
    }

    if (initialData.length) {
        if (![_request performWriteData:initialData error:&error]) {
            WSK_LOG_ERROR(@"Failed writing request body on socket %i: %@", _socket, error);
            [self _noteBodyFailure:error];
            NSError *closeError = nil;

            if (![_request performClose:&closeError]) {
                // Deliberately does not overwrite the reason: the write failure is why the
                // request is being refused, and closing a body that already failed to write is
                // expected to fail too. Reusing one `error` variable here meant the close's
                // error replaced the write's before anything could read it.
                WSK_LOG_ERROR(@"Failed closing request body for socket %i: %@", _socket, closeError);
            }

            [self abortRequest:_request withStatusCode:_bodyFailureStatus];
            return;
        }

        length -= initialData.length;
    }

    if (length) {
        [self readBodyWithRemainingLength:length
                          completionBlock:^(BOOL success) {
                              NSError *localError = nil;

                              if (!success) {
                                  // The body read failed: the client disconnected mid-body, the
                                  // chunk framing was malformed, or a size cap rejected it. Don't
                                  // hand the handler a partial body as if it were complete.
                                  [self->_request performClose:NULL];
                                  [self abortRequest:self->_request withStatusCode:self->_bodyFailureStatus];
                                  return;
                              }

                              if ([self->_request performClose:&localError]) {
                                  [self _startProcessingRequest];
                              } else {
                                  WSK_LOG_ERROR(@"Failed closing request body for socket %i: %@", self->_socket, localError);
                                  [self _noteBodyFailure:localError];
                                  [self abortRequest:self->_request withStatusCode:self->_bodyFailureStatus];
                              }
                          }];
    } else {
        if ([_request performClose:&error]) {
            [self _startProcessingRequest];
        } else {
            WSK_LOG_ERROR(@"Failed closing request body for socket %i: %@", _socket, error);
            [self _noteBodyFailure:error];
            [self abortRequest:_request withStatusCode:_bodyFailureStatus];
        }
    }
}

- (void)_readChunkedBodyWithInitialData:(NSData *)initialData {
    NSError *error = nil;

    if (![_request performOpen:&error]) {
        WSK_LOG_ERROR(@"Failed opening request body for socket %i: %@", _socket, error);
        [self _noteBodyFailure:error];
        [self abortRequest:_request withStatusCode:_bodyFailureStatus];
        return;
    }

    _chunkReservation = [[WSKMemoryReservation alloc] init];
    _chunkScanOffset = 0;
    _chunkTrailerScanOffset = 0;
    NSMutableData *const chunkData = [[NSMutableData alloc] initWithData:initialData];
    [self readNextBodyChunk:chunkData
            completionBlock:^(BOOL success) {
                NSError *localError = nil;

                if (!success) {
                    // The body read failed: the client disconnected mid-body, the chunk
                    // framing was malformed, or a size cap rejected it. Don't hand the
                    // handler a partial body as if it were complete.
                    [self->_request performClose:NULL];
                    [self abortRequest:self->_request withStatusCode:self->_bodyFailureStatus];
                    return;
                }

                if ([self->_request performClose:&localError]) {
                    [self _startProcessingRequest];
                } else {
                    WSK_LOG_ERROR(@"Failed closing request body for socket %i: %@", self->_socket, localError);
                    [self _noteBodyFailure:localError];
                    [self abortRequest:self->_request withStatusCode:self->_bodyFailureStatus];
                }
            }];
}

// Runs on _connectionQueue. A connection is considered hung when a socket read or write
// has been pending across two consecutive timer ticks without enough bytes moving in
// either direction; requiring two ticks avoids killing an I/O operation that merely
// started just before a tick. Time spent waiting on a request handler to produce a
// response (no pending socket I/O) never counts, so slow handlers are unaffected. How
// much counts as "enough" depends on the phase — see the two guards below.
// Bytes this connection has actually put on the wire, from the TCP layer itself.
//
// The response-phase rule is "any byte is progress", but the MEASURE could not see one:
// -didWriteBytes: runs only when a whole dispatch_write COMPLETES, so a 256 KB chunk to a reader
// slower than roughly bufferSize/timeout spans two idle ticks having registered nothing, and the
// starvation check closed a connection whose peer was reading the whole time. Measured at the
// default 30 s idle: 8 of 8 trials cut, a 20 KB/s client reset after 121 s with 2.27 MB of a 20 MB
// file. The rule was right; only the instrument was wrong.
//
// SO_NWRITE cannot be the instrument, which is worth recording because it is the obvious choice:
// it reports SEND-BUFFER OCCUPANCY, and the buffer is refilled exactly as fast as it drains, so it
// reads identically for a peer at 5 KB/s and one that has stopped reading altogether (measured:
// 491052 across every tick for the first, 646700 for the second). tcpi_txbytes is monotonic and
// moves only when the peer actually takes bytes, which is the question being asked.
static uint64_t _SocketTransmittedByteCount(int socket) {
    struct tcp_connection_info info;
    socklen_t length = sizeof(info);

    if (getsockopt(socket, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &length) != 0) {
        return 0;  // Not a TCP socket, or already torn down: fall back to the completion-counted rule
    }

    return info.tcpi_txbytes;
}

- (void)_checkIdleTimeout {
    NSUInteger const transferredBytes = _totalBytesRead + _totalBytesWritten;
    uint64_t const transmittedBytes = _SocketTransmittedByteCount(_socket);
    BOOL const waitingOnSocket = (_pendingIOCount > 0);

    if (_awaitingNextRequest) {
        // The separate one-shot timer owns the entire between-requests phase.
        _idleCheckWasBusy = waitingOnSocket;
        _idleCheckedBytes = transferredBytes;
        _idleCheckedTransmittedBytes = transmittedBytes;
        return;
    }

    // While a HANDLER is outstanding no read is posted — "handler time never counts" for the idle
    // timer, and that stays right — so a peer FIN is never observed and a handler that keeps its
    // completion block and never calls it holds this connection until the process exits. Measured:
    // 120 clients requested such a route and disconnected, and the server still held 120 sockets
    // eight seconds later; 128 of them is the whole server.
    //
    // This is not a new policy. Every other phase has a read outstanding, and a read completing
    // with EOF tears the connection down; asking the socket directly restores that same outcome
    // where there is no read to carry it. The cost is a client that half-closes and still expects
    // its response — already treated this way wherever a read was outstanding, and not a shape any
    // client here uses. The handler itself is NOT interrupted: it may still call its block, which
    // then finds the connection gone, exactly as it would for any peer that vanished.
    if (_requestReceived && (_pendingIOCount == 0) && _SocketPeerHasClosed(_socket)) {
        WSK_LOG_DEBUG(@"Reclaiming connection on socket %i: the peer left while an asynchronous callback was outstanding", _socket);
        dispatch_source_cancel(_idleTimer);
        shutdown(_socket, SHUT_RDWR);
        // Revoking releases this connection. Safe to do to ourselves: the timer's handler read a
        // WEAK self, and ARC holds that strongly for the duration of this call, so -dealloc runs
        // after this method returns rather than underneath it.
        _handlerTicket.connection = nil;
        _handlerTicket = nil;
        WSKConnectionTicket *const readerTicket = _readerTicket;
        _readerTicket = nil;
        readerTicket.connection = nil;
        readerTicket.bodyCompletion = nil;

        if (readerTicket) {
            // Revoke BEFORE closing: a stream's close hook may invoke its parked callback.
            [_response performClose];
        }

        return;
    }

    // Absolute deadline for the request-line + headers phase (before any handler is
    // matched, i.e. while _request is still nil — assigned on this same queue). Headers
    // are small and bounded, so no legitimate client needs more than this; a deadline
    // rather than a rate is what defeats a slowloris trickling them out forever.
    if (_request == nil) {
        _headerPhaseTicks += 1;

        if (_headerPhaseTicks > kMaxHeaderPhaseTicks) {
            WSK_LOG_WARNING(@"Closing connection on socket %i: request headers not fully received within the header-phase deadline", _socket);
            dispatch_source_cancel(_idleTimer);
            shutdown(_socket, SHUT_RDWR);
            return;
        }
    }

    // While the request body is still arriving, require real progress rather than merely
    // *some* progress. The zero-progress rule below is defeated by a client dribbling a
    // single byte per tick — it costs the attacker nothing and pins a connection slot
    // indefinitely, and kWSKMaxConnections of them deny service to the whole
    // server. The floor is a *rate* scaled by the tick length, not a fixed count: a fixed
    // count means the effective throughput demand rises as the configured timeout shrinks,
    // which would disconnect a slow-but-genuine uploader on a short timeout. The response
    // phase deliberately keeps the laxer rule so a slow but live reader (an SSE stream
    // between heartbeats) is never cut off, and time spent inside a request handler still
    // never counts because no socket I/O is pending.
    NSUInteger minimumProgress = 1;

    if (_request && !_requestReceived) {
        minimumProgress = (NSUInteger)(kMinReceiveBytesPerSecond * _idleTimeout);
        minimumProgress = MAX(minimumProgress, (NSUInteger)1);
    }

    // A write still draining to the peer is progress even though its completion has not run. This
    // only ever RELAXES the rule for a connection that is genuinely moving bytes: during the body
    // phase nothing is being sent, so the rate floor above is untouched, and a peer that has
    // stopped reading stops advancing this counter and is still reclaimed.
    BOOL const outboundProgressed = (transmittedBytes > _idleCheckedTransmittedBytes);
    BOOL const starved = ((transferredBytes - _idleCheckedBytes) < minimumProgress) && !outboundProgressed;

    // The response phase gets a LONGER allowance than the two consecutive ticks the other phases
    // use, because a peer can legitimately take nothing for a while: once its receive buffer is
    // full the server cannot send, so tcpi_txbytes freezes for (that buffer / the read rate) —
    // measured at tens of seconds for a phone-shaped reader, which is exactly the client Shape A
    // exists to serve, and cutting it truncates a multi-hundred-MB build. The counter resets on
    // any transmitted byte, so this costs a DEAD peer at most kMaxResponseStallTicks ticks of its
    // slot (five minutes at the 30 s default) rather than one.
    //
    // Deliberately NOT extended to the header or body phases: those are where a dribbling client
    // is an actual attack, and their rules are unchanged. This library is for local networks only
    // (owner ruling, 2026-09-05) — on an internet-facing deployment this allowance is one of the
    // first things to revisit.
    BOOL const respondingPhase = (_request != nil) && _requestReceived;

    if (waitingOnSocket && _idleCheckWasBusy && starved) {
        _responseStallTicks += 1;
    } else {
        _responseStallTicks = 0;
    }

    if (waitingOnSocket && _idleCheckWasBusy && starved && (!respondingPhase || (_responseStallTicks >= kMaxResponseStallTicks))) {
        WSK_LOG_WARNING(@"Closing connection on socket %i: too few bytes transferred while waiting on socket I/O across the idle timeout", _socket);
        dispatch_source_cancel(_idleTimer);
        // Shut down (rather than close) so the pending read completes with EOF or
        // the pending write errors, and the connection tears down through its
        // normal paths; the descriptor itself is still closed in -dealloc.
        shutdown(_socket, SHUT_RDWR);
        return;
    }

    _idleCheckWasBusy = waitingOnSocket;
    _idleCheckedBytes = transferredBytes;
    _idleCheckedTransmittedBytes = transmittedBytes;
}

- (void)_readRequestHeaders {
    _requestMessage = CFHTTPMessageCreateEmpty(kCFAllocatorDefault, true);
    NSMutableData *const headersData = [[NSMutableData alloc] initWithCapacity:kHeadersReadCapacity];

    // On a reused connection the next request's first bytes usually arrived in the previous
    // request's final read. They are the ONLY thing carried across, and they can only ever be a
    // request line: reuse requires that the previous request had no body, so there are no
    // unconsumed body bytes that could be mistaken for one.
    if (_carryOverData.length > 0) {
        [headersData appendData:_carryOverData];
        _carryOverData = nil;
        // Carried bytes start the header phase without a new socket read.
        _awaitingNextRequest = NO;
        _headerPhaseTicks = 0;  // A fresh header-phase budget, exactly as the idle check hands out
    }
    [self readHeaders:headersData
        withCompletionBlock:^(NSData *extraData) {
            // The revocation check is the admission point, also for pipelined
            // bytes. Nothing accepted on a previous run can begin after stop.
            if (self->_listenerRun.isRevoked) {
                return;
            }
            if (extraData) {
                self->_admitted = YES;
                // A header block arrived, so there is a new request to account for. Cleared HERE
                // rather than in -_resetForNextRequest because the reset runs whether or not
                // another request ever comes: a persistent connection whose client simply goes
                // away must leave the last real request marked as flushed, or -close logs a second
                // line for a request it has already reset away.
                self->_requestLogged = NO;
                // An HTTP/1.0 client cannot parse a chunked body or an interim 1xx response,
                // so remember which dialect it speaks before framing anything back at it.
                NSString *const requestVersion = CFBridgingRelease(CFHTTPMessageCopyVersion(self->_requestMessage));
                self->_clientIsHTTP10 = requestVersion && ![requestVersion isEqualToString:(__bridge NSString *)kCFHTTPVersion1_1];

                NSString *requestMethod = CFBridgingRelease(CFHTTPMessageCopyRequestMethod(self->_requestMessage));  // Method verbs are case-sensitive and uppercase

                self->_wireHEAD = [requestMethod isEqualToString:@"HEAD"];
                if (self->_shouldAutomaticallyMapHEADToGET && self->_wireHEAD) {
                    requestMethod = @"GET";
                    self->_virtualHEAD = YES;
                }

                NSDictionary *const requestHeaders = CFBridgingRelease(CFHTTPMessageCopyAllHeaderFields(self->_requestMessage));  // Header names are case-insensitive but CFHTTPMessageCopyAllHeaderFields() will standardize the common ones
                self->_requestIsBodyless = _HeadersCarryNoBodyFraming(requestHeaders);
                NSURL *requestURL = CFBridgingRelease(CFHTTPMessageCopyRequestURL(self->_requestMessage));

                if (requestURL) {
                    requestURL = [self rewriteRequestURL:requestURL withMethod:requestMethod headers:requestHeaders];
                    WSK_DCHECK(requestURL);
                }

                NSString *urlPath = requestURL ? CFBridgingRelease(CFURLCopyPath((CFURLRef)requestURL)) : nil;  // Don't use -[NSURL path] which strips the ending slash

                if (urlPath == nil) {
                    urlPath = @"/";  // CFURLCopyPath() returns NULL for a relative URL with path "//" contrary to -[NSURL path] which returns "/"
                }

                NSString *const requestPath = urlPath ? WSKUnescapeURLString(urlPath) : nil;
                NSString *const queryString = requestURL ? CFBridgingRelease(CFURLCopyQueryString((CFURLRef)requestURL, NULL)) : nil;  // Don't use -[NSURL query] to make sure query is not unescaped;
                NSDictionary *const requestQuery = queryString ? WSKParseURLEncodedForm(queryString) : @{};

                if (requestMethod && requestURL && requestHeaders && requestPath && requestQuery) {
                    for (self->_handler in self->_handlers) {
                        self->_request = self->_handler.matchBlock(requestMethod, requestURL, requestHeaders, requestPath, requestQuery);

                        if (self->_request) {
                            break;
                        }
                    }

                    if (self->_request) {
                        self->_request.localAddressData = self.localAddressData;
                        self->_request.remoteAddressData = self.remoteAddressData;
                        // The method was rewritten to GET above so a GET handler would match,
                        // which leaves the handler unable to see that nothing will ever read
                        // the body it is about to produce. Tell it.
                        self->_request.virtualHEAD = self->_virtualHEAD;
                        self->_request.allowedOrigins = self->_allowedOrigins;
                        self->_request.maximumUploadSize = self->_maximumUploadSize;
                        self->_request.uploadBudget = self->_uploadBudget;

                        if ([self->_request hasBody]) {
                            // Decide the header-only refusals before a single body byte is
                            // accepted. Previously a request with no credentials, a
                            // disallowed Host, or no same-origin standing still streamed its
                            // whole body to the device's temp directory and was only then
                            // answered 401/421/403 — 288 MB written before the 401 in
                            // testing. Expect: 100-continue made it worse still, explicitly
                            // inviting a body from a client we were about to refuse.
                            WSKResponse *const rejectionResponse = [self _responseForRejectedRequest];

                            if (rejectionResponse) {
                                self->_requestReceived = YES;  // Nothing further is read from this socket
                                [self _finishProcessingRequest:rejectionResponse];
                                return;
                            }

                            // A content coding we cannot undo has to be refused here, before a
                            // byte of it is accepted — an unknown coding left in place stores
                            // the still-encoded octets as the entity under a success status.
                            // Same rule, and same reason, as an unsupported Transfer-Encoding.
                            if (![self->_request prepareForWriting]) {
                                self->_requestReceived = YES;  // Nothing further is read from this socket
                                [self _finishProcessingRequest:[WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_UnsupportedMediaType message:@"Unsupported 'Content-Encoding' header: %@", requestHeaders[@"Content-Encoding"]]];
                                return;
                            }

                            // Reject known oversize bodies before 100 Continue. Streamed
                            // writers still charge decoded bytes as they arrive, including
                            // when other requests consume the remaining staging capacity.
                            NSUInteger const limit = self->_request.maximumBodyLength;
                            NSUInteger const length = self->_request.contentLength;
                            if (length != NSUIntegerMax && !self->_request.hasEncodedBody) {
                                if (limit && length > limit) {
                                    self->_requestReceived = YES;
                                    [self _finishProcessingRequest:[WSKResponse responseWithStatusCode:kWSKHTTPStatusCode_RequestEntityTooLarge]];
                                    return;
                                }

                                // The file fits on an idle listener. Other live uploads
                                // can temporarily leave less space than this request needs.
                                if (self->_uploadBudget && [self->_request isKindOfClass:[WSKFileRequest class]] && length > self->_uploadBudget.remainingBytes) {
                                    [self abortRequest:self->_request withStatusCode:kWSKHTTPStatusCode_ServiceUnavailable];
                                    return;
                                }
                            }

                            // Everything past the header block, trimmed to the body this request
                            // declared. More than that is not an error: a client may write its
                            // body and whatever follows it in one segment, and TCP is free to
                            // deliver the two in a single read regardless. Refusing it with 400
                            // made the verdict depend on how the client happened to split its
                            // writes — the split-dependence class this project has an oracle for
                            // — and it refused ordinary pipelining outright.
                            //
                            // The remainder is DROPPED, never interpreted. A request carrying body
                            // framing is not eligible for reuse, so this connection closes after
                            // it; that is what keeps "nothing can be framed by a length the next
                            // request disagrees about" structurally true rather than parsed-for.
                            NSData *bodyData = extraData;

                            if (!self->_request.usesChunkedTransferEncoding && (extraData.length > self->_request.contentLength)) {
                                bodyData = [extraData subdataWithRange:NSMakeRange(0, self->_request.contentLength)];
                            }

                            NSString *const expectHeader = requestHeaders[@"Expect"];

                            if (expectHeader && !self->_clientIsHTTP10) {
                                if ([expectHeader caseInsensitiveCompare:@"100-continue"] == NSOrderedSame) {
                                    [self writeData:_continueData
                                        withCompletionBlock:^(BOOL success) {
                                            if (success) {
                                                [self _readRequestBodyWithInitialData:bodyData];
                                            } else {
                                                // Without this the request is left neither answered nor
                                                // aborted, and the connection just unwinds silently.
                                                [self abortRequest:self->_request withStatusCode:kWSKHTTPStatusCode_InternalServerError];
                                            }
                                        }];
                                } else {
                                    WSK_LOG_ERROR(@"Unsupported 'Expect' / 'Content-Length' header combination on socket %i", self->_socket);
                                    [self abortRequest:self->_request withStatusCode:kWSKHTTPStatusCode_ExpectationFailed];
                                }
                            } else {
                                // An HTTP/1.0 client has no concept of an interim response: it would
                                // read "100 Continue" as the final one and then mis-parse the real
                                // response as the body. It is not waiting for one either, so ignore
                                // any Expect it sent and just read the body.
                                [self _readRequestBodyWithInitialData:bodyData];
                            }
                        } else {
                            // No body to read, so anything past the header block belongs to the
                            // NEXT request. Held only when this connection may actually carry one;
                            // otherwise it is dropped exactly as it always was, which is what made
                            // "leftover bytes are never read" true.
                            if ((self->_keepAliveTimeout > 0.0) && self->_requestIsBodyless && (extraData.length > 0)) {
                                self->_carryOverData = [extraData mutableCopy];
                            }

                            [self _startProcessingRequest];
                        }
                    } else {
                        self->_request = [[WSKRequest alloc] initWithMethod:requestMethod url:requestURL headers:requestHeaders path:requestPath query:requestQuery];

                        if (self->_request) {
                            // The matched path populates these three; this branch populated
                            // none of them, and the request still reaches
                            // -abortRequest:withStatusCode:, which is a subclassing point a
                            // host app reaches through WSKOption_ConnectionClass. Reading
                            // -remoteAddressString on it dereferenced a NULL sockaddr and took
                            // the process down — WSKStringFromSockAddr evaluates addr->sa_len
                            // before calling getnameinfo, so there is nothing to fail closed on
                            // — from a single unauthenticated request to any path no handler
                            // claims. virtualHEAD belongs here for the related reason: the
                            // method was rewritten to GET before matching, so without it a
                            // subclass cannot tell a mapped HEAD from a real GET on this path.
                            self->_request.localAddressData = self.localAddressData;
                            self->_request.remoteAddressData = self.remoteAddressData;
                            self->_request.virtualHEAD = self->_virtualHEAD;
                            // 501 says "this server does not implement that method". It was the
                            // answer for an unknown TARGET too, so a browser asking for
                            // /favicon.ico was told the server does not implement GET — and 501 is
                            // heuristically cacheable, so an intermediary may remember it for a
                            // path that later gains a handler. If some handler claims the method,
                            // the method is implemented and what is missing is the target: 404.
                            //
                            // 405 with Allow, which is what a KNOWN target with the wrong method
                            // owes, is deliberately not attempted: a handler is an opaque match
                            // block, so the server cannot ask which methods a path accepts without
                            // changing the registration model. Guessing it would be worse.
                            NSInteger unmatchedStatus = kWSKHTTPStatusCode_NotImplemented;

                            if ([self->_registeredMethods containsObject:requestMethod]) {
                                unmatchedStatus = kWSKHTTPStatusCode_NotFound;
                            }

                            [self abortRequest:self->_request withStatusCode:unmatchedStatus];
                        } else {
                            // The base request rejected these headers too — a framing conflict
                            // such as "Content-Length" together with a chunked "Transfer-Encoding"
                            // — so no handler could have matched, and must not assert. One shape
                            // in this branch owes a different status: a Transfer-Encoding naming
                            // a coding this server does not implement is a WELL-FORMED request
                            // the server cannot decode, and RFC 9112 §6.1 assigns that 501 —
                            // answering 400 told the client its message was broken when it was
                            // not. A malformed application of a coding the server DOES implement
                            // ("chunked, chunked", Content-Length alongside chunked) stays 400.
                            NSString *const transferEncodingHeader = _HeaderValueForName(requestHeaders, @"Transfer-Encoding");
                            NSInteger status = kWSKHTTPStatusCode_BadRequest;

                            if ((transferEncodingHeader != nil) && WSKTransferEncodingIsUnsupported(transferEncodingHeader)) {
                                status = kWSKHTTPStatusCode_NotImplemented;
                            }

                            WSK_LOG_ERROR(@"Rejecting malformed request headers on socket %i", self->_socket);
                            [self abortRequest:nil withStatusCode:status];
                        }
                    }
                } else {
                    // Reachable on ordinary malformed input, not an unreachable state: a
                    // request-target whose percent-escapes are invalid or not valid UTF-8
                    // (e.g. "GET /%FF") makes WSKUnescapeURLString return nil. That
                    // is the client's error, so answer 400 rather than 500 — and never abort.
                    WSK_LOG_ERROR(@"Failed decoding request target on socket %i", self->_socket);
                    [self abortRequest:nil withStatusCode:kWSKHTTPStatusCode_BadRequest];
                }
            } else if (self->_awaitingNextRequest) {
                // A persistent connection whose client went away without beginning another
                // request. That is how one is SUPPOSED to end — there is no request to refuse,
                // and nobody left to read an answer — so it unwinds silently, with no ERROR
                // line and no fabricated 500 into a socket that is already gone.
                WSK_LOG_DEBUG(@"Client closed idle keep-alive connection on socket %i", self->_socket);
            } else {
                // A header block we could not read is the client's problem far more often
                // than ours — it is malformed, or it is larger than kHeadersMaxLength.
                // Answering 500 told the client the server had failed and invited a retry
                // of something that can never succeed.
                [self abortRequest:nil withStatusCode:self->_headerFailureStatus];
            }
        }];
}

- (instancetype)initWithServer:(WSKWebServer *)server localAddress:(NSData *)localAddress remoteAddress:(NSData *)remoteAddress socket:(CFSocketNativeHandle)socket {
    if ((self = [super init])) {
        _server = server;
        _listenerRun = server.listenerRun;
        _allowedOrigins = server.allowedOrigins;
        _maximumUploadSize = server.maximumUploadSize;
        _uploadBudget = server.uploadBudget;
        // Snapshot the server's config now (see the ivar declarations): the accept
        // handler runs only while the listening socket is live, i.e. after -_start has
        // populated this config and before -_stop tears it down, so this read is safe.
        _serverName = server.serverName;
        _authenticationRealm = server.authenticationRealm;
        _authenticationBasicAccounts = server.authenticationBasicAccounts;
        _authenticationDigestAccounts = server.authenticationDigestAccounts;
        // Bonjour may publish its hostname after startup. The getter supplies a
        // locked immutable snapshot; this connection keeps the names it accepted.
        _allowedHostNames = server.allowedHostNames;
        _shouldAutomaticallyMapHEADToGET = server.shouldAutomaticallyMapHEADToGET;
        _registeredMethods = server.registeredMethods;
        // Copied, not referenced: the match loop used to enumerate the server's live
        // NSMutableArray on every request. -stop does not wait on connections, and handlers may be
        // re-registered once stopped, so a kept-alive connection outlived the stop and went on
        // reading an array another thread was rewriting — a mutation-during-enumeration crash, and
        // when it did not crash, a request answered by handlers registered after the connection was
        // accepted. `registeredMethods` beside it is snapshotted for the same reason; these two are
        // one decision and must stay consistent, since they answer the same question (which handler
        // set is this connection serving) at two different points.
        _handlers = [server.handlers copy];
        _localAddressData = localAddress;
        _remoteAddressData = remoteAddress;
        _socket = socket;
        _connectionQueue = dispatch_queue_create("gcdwebserver.connection", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_connectionQueue, &_connectionQueueKey, (__bridge void *)_connectionQueue, NULL);
        _headerFailureStatus = kWSKHTTPStatusCode_InternalServerError;
        _bodyFailureStatus = kWSKHTTPStatusCode_InternalServerError;
        WSK_LOG_DEBUG(@"Did open connection on socket %i", _socket);

        _keepAliveTimeout = server.connectionKeepAliveTimeout;
        _idleTimeout = server.connectionIdleTimeout;
#ifdef __WEBSERVERKIT_ENABLE_TESTING__
        _recordingEnabled = server.recordingEnabled;
#endif
        [_server willStartConnection:self];
    }
    return self;
}

// Snapshot configuration and count the socket before the listener releases its
// reservation. The overridable -open and -close hooks may enter the state queue,
// where -stop waits for this accept callback to return.
+ (void)acceptSocket:(CFSocketNativeHandle)socket forServer:(WSKWebServer *)server localAddress:(NSData *)localAddress remoteAddress:(NSData *)remoteAddress {
    __block WSKConnection *connection = [[self alloc] initWithServer:server localAddress:localAddress remoteAddress:remoteAddress socket:socket];
    if (connection) {
        dispatch_async(connection->_connectionQueue, ^{
            [connection _openConnection];
            // Transfer the last release too, even if the hook finishes before
            // the accept callback returns. Only -dealloc closes the descriptor.
            connection = nil;
        });
    }
}

- (void)_openConnection {
    if (_listenerRun.isRevoked || ![self open]) {
        return;
    }
    _opened = YES;
    [_listenerRun registerConnection:self];
    if (_listenerRun.isRevoked) {
        return;  // The hook itself may have stopped this listener.
    }

    if (_idleTimeout > 0.0) {
        _idleTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _connectionQueue);
        uint64_t const interval = (uint64_t)(_idleTimeout * (NSTimeInterval)NSEC_PER_SEC);
        dispatch_source_set_timer(_idleTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval), interval, interval / 10);
        __weak WSKConnection *weakSelf = self;
        dispatch_source_set_event_handler(_idleTimer, ^{
            [weakSelf _checkIdleTimeout];
        });
        dispatch_resume(_idleTimer);
    }
    [self _readRequestHeaders];
}

- (NSString *)localAddressString {
    return WSKStringFromSockAddr(_localAddressData.bytes, YES);
}

- (NSString *)remoteAddressString {
    return WSKStringFromSockAddr(_remoteAddressData.bytes, YES);
}

- (void)dealloc {
    if (_keepAliveTimer) {
        dispatch_source_cancel(_keepAliveTimer);
    }

    if (_idleTimer) {
        dispatch_source_cancel(_idleTimer);
    }

    if (_lingerTimer) {
        dispatch_source_cancel(_lingerTimer);
    }

    int const result = close(_socket);

    if (result != 0) {
        WSK_LOG_ERROR(@"Failed closing socket %i for connection: %s (%i)", _socket, strerror(errno), errno);
    } else {
        WSK_LOG_DEBUG(@"Did close connection on socket %i", _socket);
    }

    if (_opened) {
        [self close];
    }

    [_server didEndConnection:self];

    if (_requestMessage) {
        CFRelease(_requestMessage);
    }

    if (_responseMessage) {
        CFRelease(_responseMessage);
    }
}

@end

@implementation WSKConnection (Read)

- (void)readData:(NSMutableData *)data withLength:(NSUInteger)length completionBlock:(ReadDataCompletionBlock)block {
    if (_idleTimer) {
        dispatch_async(_connectionQueue, ^{  // Enqueued ahead of dispatch_read's handler on the same serial queue, so the increment always runs first
            self->_pendingIOCount += 1;
        });
    }

    dispatch_read(_socket, length, _connectionQueue, ^(dispatch_data_t buffer, int error) {
        @autoreleasepool {
            if (self->_idleTimer) {
                self->_pendingIOCount -= 1;
            }

            if (error == 0) {
                size_t size = dispatch_data_get_size(buffer);

                if (size > 0) {
                    NSUInteger const originalLength = data.length;
                    dispatch_data_apply(buffer, ^bool(dispatch_data_t region, size_t chunkOffset, const void *chunkBytes, size_t chunkSize) {
                        [data appendBytes:chunkBytes length:chunkSize];
                        return true;
                    });
                    [self didReadBytes:((char *)data.bytes + originalLength) length:(data.length - originalLength)];
                    block(YES);
                } else {
                    if (self->_awaitingNextRequest) {
                        // The designed end of a persistent connection, not a failure: the client
                        // finished with it and closed. Logging that at ERROR made every correct
                        // keep-alive client look like a fault.
                        WSK_LOG_DEBUG(@"Client closed idle keep-alive connection on socket %i", self->_socket);
                    } else if (self->_totalBytesRead > 0) {
                        WSK_LOG_ERROR(@"No more data available on socket %i", self->_socket);
                    } else {
                        WSK_LOG_WARNING(@"No data received from socket %i", self->_socket);
                    }

                    block(NO);
                }
            } else {
                WSK_LOG_ERROR(@"Error while reading from socket %i: %s (%i)", self->_socket, strerror(error), error);
                block(NO);
            }
        }
    });
}

// RFC 9112 §5.1: tchar, the only characters legal in a field name or a method.

// method SP request-target SP HTTP-version, with no room for interpretation. Without
// this a request line is split on the first two spaces and whatever remains becomes part
// of the path: "GET /a HTTP/1.1 junk" was dispatched with a path of "/a HTTP/1.1".
//
// Returns 0 for a valid line, otherwise the status to refuse with: 400 for a grammar
// violation, and 505 for a well-formed HTTP-version whose MAJOR this server does not
// implement (RFC 9112 §2.3 — refusing those with 400 claimed the message was malformed
// when it was not). A higher MINOR within HTTP/1 is not refused at all: RFC 9110 §2.5
// says to process it as the highest minor version this server is conformant to, so the
// version byte is rewritten to '1' in place — the line is exactly what CFHTTPMessage
// parses next, so patching it here IS the "process as 1.1" the RFC asks for, and
// _clientIsHTTP10 then correctly reads such a client as 1.1-capable.
static NSInteger _ValidateRequestLine(unsigned char *line, NSUInteger length, BOOL *outAbsoluteFormTarget) {
    NSUInteger firstSpace = NSNotFound;
    NSUInteger lastSpace = NSNotFound;
    NSUInteger spaceCount = 0;

    for (NSUInteger i = 0; i < length; i++) {
        unsigned char const character = line[i];

        if (character == ' ') {
            spaceCount += 1;

            if (firstSpace == NSNotFound) {
                firstSpace = i;
            }

            lastSpace = i;
        } else if ((character < 0x21) || (character == 0x7F)) {
            return kWSKHTTPStatusCode_BadRequest;  // A CTL or stray whitespace inside the method, target or version
        }
    }

    if ((spaceCount != 2) || (firstSpace == 0) || (lastSpace <= firstSpace + 1)) {
        return kWSKHTTPStatusCode_BadRequest;  // Wrong shape, empty method, or empty request-target
    }

    // Report the request-target's form off the RAW line: anything that is not origin-form
    // ("/...") or asterisk-form ("*") carries its own authority (RFC 9112 §3.2). This cannot be
    // derived from the parsed URL downstream, because CFHTTPMessageCopyRequestURL synthesizes an
    // absolute URL FROM the Host header for origin-form requests — by then "the target carried
    // an authority" and "the Host header carried one" are indistinguishable, and CF has already
    // sanitized the value the syntax rules need to judge raw.
    *outAbsoluteFormTarget = (line[firstSpace + 1] != '/') &&
                             !((lastSpace - firstSpace == 2) && (line[firstSpace + 1] == '*'));

    for (NSUInteger i = 0; i < firstSpace; i++) {
        if (!WSKIsHeaderTokenCharacter(line[i])) {
            return kWSKHTTPStatusCode_BadRequest;
        }
    }

    // A '#' in the request-target is not a fragment to be discarded, it is a malformed target:
    // RFC 9110 §7.1 says the fragment is not part of the request target at all. CFURLCopyPath()
    // honours it as a delimiter and hands back only the prefix, and every verb then executes
    // against that prefix — `PUT /ci/MyApp#42.ipa` writes to `/ci/MyApp`, `DELETE /D1/#nope`
    // destroys `/D1`. Truncating does not make the request mean what the client wrote.
    //
    // Checked on the raw wire bytes, ahead of any CF parsing, so a -rewriteRequestURL: subclass
    // cannot route around it. "%23" still addresses a '#'-bearing filename correctly and must
    // keep working — that is the case a naive fix breaks.
    for (NSUInteger i = firstSpace + 1; i < lastSpace; i++) {
        if (line[i] == '#') {
            return kWSKHTTPStatusCode_BadRequest;
        }
    }

    NSUInteger const versionLength = length - lastSpace - 1;
    unsigned char *const version = line + lastSpace + 1;

    // The grammar is exactly HTTP-name "/" DIGIT "." DIGIT (RFC 9112 §2.3); anything else —
    // "http/1.1", "HTTP/1.x", a ten-byte "HTTP/12.1" — is malformed, not merely unsupported.
    if ((versionLength != 8) || (memcmp(version, "HTTP/", 5) != 0) ||
        (version[5] < '0') || (version[5] > '9') || (version[6] != '.') ||
        (version[7] < '0') || (version[7] > '9')) {
        return kWSKHTTPStatusCode_BadRequest;
    }

    if (version[5] != '1') {
        return kWSKHTTPStatusCode_HTTPVersionNotSupported;  // HTTP/2.0, HTTP/0.9, ...
    }

    if (version[7] > '1') {
        version[7] = '1';  // HTTP/1.2 through 1.9: process as HTTP/1.1 (RFC 9110 §2.5)
    }

    return 0;
}

// The header block is FRAMED here by scanning for CRLFCRLF but PARSED by CFHTTPMessage, which ends
// a message at a bare LF-LF. Where the two disagreed, every header in between was silently
// discarded and the request still succeeded — the server acting on a different message than the
// client sent. Rather than reconcile two scanners, require unambiguous framing: every CR paired
// with an LF, no obs-fold. The rest is field syntax CFHTTPMessage accepts far too leniently
// ("Content-Length : 5" and a folded "Content-Length:\r\n 5" both yielded a length), and those
// fields decide how many bytes reach the disk.
//
// Returns 0 for a valid block, else the refusal status (400, or 505 from the request-line check).
// *outRequestLineOffset skips the empty lines RFC 9112 §2.2 ignores ahead of the request line. The
// buffer is mutable because the request-line check rewrites a higher HTTP/1.x minor to 1.1 in place.
static NSInteger _ValidateRequestHeaderBlock(void *rawBytes, NSUInteger length, NSUInteger *outRequestLineOffset, BOOL *outAbsoluteFormTarget) {
    unsigned char *const bytes = (unsigned char *)rawBytes;
    *outRequestLineOffset = 0;
    *outAbsoluteFormTarget = NO;

    for (NSUInteger i = 0; i < length; i++) {
        if (bytes[i] == '\r') {
            if ((i + 1 >= length) || (bytes[i + 1] != '\n')) {
                return kWSKHTTPStatusCode_BadRequest;
            }
        } else if (bytes[i] == '\n') {
            if ((i == 0) || (bytes[i - 1] != '\r')) {
                return kWSKHTTPStatusCode_BadRequest;
            }
        } else if (((bytes[i] < 0x20) && (bytes[i] != '\t')) || (bytes[i] == 0x7F)) {
            // RFC 9110 §5.5: CR, LF or NUL in a field value must be rejected or replaced with
            // SP, and every other C0 control (plus DEL) is illegal field content outright.
            // Bare CR and LF are handled by the pairing checks above; this closes the rest —
            // the NUL was measured sailing through into request.headers, the exact byte whose
            // consumers each needed individual hardening. HTAB is legal in a value, and
            // obs-text (0x80-0xFF) is untouched: this refuses controls, it is not an ASCII
            // allow-list.
            return kWSKHTTPStatusCode_BadRequest;
        }
    }

    BOOL expectingRequestLine = YES;
    BOOL requiresHost = NO;
    NSUInteger hostLineCount = 0;
    NSUInteger lineStart = 0;

    for (NSUInteger i = 0; i + 1 < length; i++) {
        if ((bytes[i] != '\r') || (bytes[i + 1] != '\n')) {
            continue;
        }

        unsigned char *const line = bytes + lineStart;
        NSUInteger const lineLength = i - lineStart;

        if (lineLength == 0) {
            if (expectingRequestLine) {
                // RFC 9112 §2.2: ignore empty lines received ahead of the request-line.
                *outRequestLineOffset = i + 2;
                lineStart = i + 2;
                i += 1;
                continue;
            }

            break;  // The empty line terminates the block
        }

        if (expectingRequestLine) {
            NSInteger const requestLineStatus = _ValidateRequestLine(line, lineLength, outAbsoluteFormTarget);

            if (requestLineStatus != 0) {
                return requestLineStatus;
            }

            requiresHost = line[lineLength - 1] == '1';
            expectingRequestLine = NO;
        } else {
            if ((line[0] == ' ') || (line[0] == '\t')) {
                return kWSKHTTPStatusCode_BadRequest;  // obs-fold continuation line
            }

            NSUInteger colon = NSNotFound;

            for (NSUInteger j = 0; j < lineLength; j++) {
                if (line[j] == ':') {
                    colon = j;
                    break;
                }
            }

            if ((colon == NSNotFound) || (colon == 0)) {
                return kWSKHTTPStatusCode_BadRequest;  // No field name, or no colon at all
            }

            for (NSUInteger j = 0; j < colon; j++) {
                if (!WSKIsHeaderTokenCharacter(line[j])) {
                    return kWSKHTTPStatusCode_BadRequest;  // Includes whitespace before the colon
                }
            }

            // RFC 9112 §3.2: more than one Host header line MUST answer 400. Counted here on
            // the raw lines because CFHTTPMessage merges duplicates into one comma-joined
            // value, after which "two Host lines" and "one strange Host" are indistinguishable
            // — and a comma is legal inside a reg-name, so the merged spelling cannot simply
            // be refused downstream by syntax.
            if ((colon == 4) &&
                ((line[0] == 'H') || (line[0] == 'h')) && ((line[1] == 'O') || (line[1] == 'o')) &&
                ((line[2] == 'S') || (line[2] == 's')) && ((line[3] == 'T') || (line[3] == 't'))) {
                hostLineCount += 1;

                NSUInteger value = colon + 1;
                while (value < lineLength && (line[value] == ' ' || line[value] == '\t')) {
                    ++value;
                }
                if (hostLineCount > 1 || value == lineLength) {
                    return kWSKHTTPStatusCode_BadRequest;
                }
            }
        }

        lineStart = i + 2;
        i += 1;  // Skip the LF we just consumed
    }

    return (expectingRequestLine || (requiresHost && hostLineCount != 1)) ? kWSKHTTPStatusCode_BadRequest : 0;
}

typedef NS_ENUM(NSInteger, WSKHeaderBlockState) {
    kWSKHeaderBlockIncomplete = 0,  // More bytes needed
    kWSKHeaderBlockComplete,        // Parsed; anything past the terminator is returned as extra data
    kWSKHeaderBlockFailed,          // Malformed or oversized; _headerFailureStatus says which
};

// Which refusal does an over-cap header block owe? 431 covers an oversized BLOCK, but when no line
// terminator has arrived anywhere inside the block budget, what overflowed is the request LINE —
// a request-target longer than the server will parse, which RFC 9110 §15.5.15 assigns 414. (A
// target that fits the block but exceeds PATH_MAX parses fine and 404s later from the resolvers.)
static NSInteger _StatusForOversizedHeaderBlock(NSData *headersData) {
    NSUInteger const scanLength = MIN(headersData.length, (NSUInteger)kHeadersMaxLength);
    NSRange const lineEnd = [headersData rangeOfData:_CRLFData options:(NSDataSearchOptions)0 range:NSMakeRange(0, scanLength)];
    return (lineEnd.location == NSNotFound) ? kWSKHTTPStatusCode_RequestURITooLong
                                            : kWSKHTTPStatusCode_RequestHeaderFieldsTooLarge;
}

// Decides on what is ALREADY buffered without calling the completion block — the caller owns that,
// so it fires exactly once on every path. (Folding the two together made the block's invocation
// correlate with a return value the analyzer cannot relate; it reported both "never called" and
// "called twice" in the same function.)
//
// Separate from -readHeaders: because a reused connection starts with the next request's bytes
// already in the buffer, left by the previous read. Going straight to dispatch_read then waits for
// bytes the client has no reason to send — it has a complete request outstanding and is waiting on
// us — which hangs until the idle timeout.
- (WSKHeaderBlockState)_settleHeadersFromBuffer:(NSMutableData *)headersData extraData:(NSData *_Nullable *_Nonnull)outExtraData {
    NSRange range = [headersData rangeOfData:_CRLFCRLFData options:0 range:NSMakeRange(0, headersData.length)];

    if (range.location == NSNotFound) {
        if (headersData.length > kHeadersMaxLength) {
            WSK_LOG_ERROR(@"Request headers exceeded %i bytes on socket %i", (int)kHeadersMaxLength, _socket);
            _headerFailureStatus = _StatusForOversizedHeaderBlock(headersData);
            return kWSKHeaderBlockFailed;
        }

        return kWSKHeaderBlockIncomplete;
    }

    NSUInteger const length = range.location + range.length;

    // The cap applies to the BLOCK, not the buffer: enforced only while waiting for the
    // terminator (the branch above), an oversized block sent in one burst is found, parsed and
    // served. The buffer legitimately runs past the cap once body bytes arrive in the same read.
    if (length > kHeadersMaxLength) {
        WSK_LOG_ERROR(@"Request headers exceeded %i bytes on socket %i", (int)kHeadersMaxLength, _socket);
        _headerFailureStatus = _StatusForOversizedHeaderBlock(headersData);
        return kWSKHeaderBlockFailed;
    }

    NSUInteger requestLineOffset = 0;
    BOOL absoluteFormTarget = NO;
    NSInteger const invalidStatus = _ValidateRequestHeaderBlock(headersData.mutableBytes, length, &requestLineOffset, &absoluteFormTarget);

    if (invalidStatus != 0) {
        WSK_LOG_ERROR(@"Rejecting malformed request line or header syntax on socket %i", _socket);
        _headerFailureStatus = invalidStatus;
        return kWSKHeaderBlockFailed;
    }

    _requestTargetIsAbsoluteForm = absoluteFormTarget;

    // Append from the request line onward: CFHTTPMessage is not owed the leading empty lines
    // the validator just skipped, and the extra-data split below still uses the ORIGINAL
    // buffer offsets, so nothing downstream shifts.
    if (!CFHTTPMessageAppendBytes(_requestMessage, (const UInt8 *)headersData.bytes + requestLineOffset, length - requestLineOffset)) {
        WSK_LOG_ERROR(@"Failed appending request headers data from socket %i", _socket);
        _headerFailureStatus = kWSKHTTPStatusCode_BadRequest;
        return kWSKHeaderBlockFailed;
    }

    if (!CFHTTPMessageIsHeaderComplete(_requestMessage)) {
        WSK_LOG_ERROR(@"Failed parsing request headers from socket %i", _socket);
        _headerFailureStatus = kWSKHTTPStatusCode_BadRequest;
        return kWSKHeaderBlockFailed;
    }

    *outExtraData = [headersData subdataWithRange:NSMakeRange(length, headersData.length - length)];
    return kWSKHeaderBlockComplete;
}

- (void)readHeaders:(NSMutableData *)headersData withCompletionBlock:(ReadHeadersCompletionBlock)block {
    WSK_DCHECK(_requestMessage);
    NSData *bufferedExtraData = nil;
    WSKHeaderBlockState const buffered = [self _settleHeadersFromBuffer:headersData extraData:&bufferedExtraData];

    if (buffered == kWSKHeaderBlockComplete) {
        block(bufferedExtraData);
        return;
    }

    if (buffered == kWSKHeaderBlockFailed) {
        block(nil);
        return;
    }

    [self readData:headersData
             withLength:NSUIntegerMax
        completionBlock:^(BOOL success) {
            if (!success) {
                block(nil);
                return;
            }

            NSData *extraData = nil;
            WSKHeaderBlockState const state = [self _settleHeadersFromBuffer:headersData extraData:&extraData];

            if (state == kWSKHeaderBlockComplete) {
                block(extraData);
            } else if (state == kWSKHeaderBlockFailed) {
                block(nil);
            } else {
                [self readHeaders:headersData withCompletionBlock:block];
            }
        }];
}

- (void)readBodyWithRemainingLength:(NSUInteger)length completionBlock:(ReadBodyCompletionBlock)block {
    WSK_DCHECK([_request hasBody] && ![_request usesChunkedTransferEncoding]);
    NSMutableData *const bodyData = [[NSMutableData alloc] initWithCapacity:kBodyReadCapacity];
    [self readData:bodyData
             withLength:length
        completionBlock:^(BOOL success) {
            if (success) {
                if (bodyData.length <= length) {
                    NSError *error = nil;

                    if ([self->_request performWriteData:bodyData error:&error]) {
                        NSUInteger const remainingLength = length - bodyData.length;

                        if (remainingLength) {
                            [self readBodyWithRemainingLength:remainingLength completionBlock:block];
                        } else {
                            block(YES);
                        }
                    } else {
                        WSK_LOG_ERROR(@"Failed writing request body on socket %i: %@", self->_socket, error);
                        [self _noteBodyFailure:error];
                        block(NO);
                    }
                } else {
                    WSK_LOG_ERROR(@"Unexpected extra content reading request body on socket %i", self->_socket);
                    self->_bodyFailureStatus = kWSKHTTPStatusCode_BadRequest;
                    block(NO);
                    WSK_DNOT_REACHED();
                }
            } else {
                block(NO);
            }
        }];
}

// Parse a chunk-size line: one or more hex digits and nothing else. strtol() also accepted
// leading whitespace, a sign and a "0x" prefix — so " 5", "+5" and "0x5" all read as 5, and
// "-0" was taken as the last-chunk marker — while the old fixed 32-byte line cap rejected a
// legal size padded with leading zeros. Bound the number of *significant* digits instead,
// which both keeps the value well inside NSUInteger and needs no stack buffer at all.
static inline NSUInteger _ScanHexNumber(const void *bytes, NSUInteger size) {
    const unsigned char *const characters = (const unsigned char *)bytes;
    NSUInteger index = 0;

    if (size == 0) {
        return NSNotFound;
    }

    while ((index < size) && (characters[index] == '0')) {  // Leading zeros are legal and carry no value
        index += 1;
    }

    if (index == size) {
        return 0;  // All zeros: the last-chunk marker
    }

    NSUInteger value = 0;
    NSUInteger digits = 0;

    for (; index < size; index++) {
        unsigned char character = characters[index];
        NSUInteger digit;

        if ((character >= '0') && (character <= '9')) {
            digit = (NSUInteger)(character - '0');
        } else if ((character >= 'a') && (character <= 'f')) {
            digit = (NSUInteger)(character - 'a' + 10);
        } else if ((character >= 'A') && (character <= 'F')) {
            digit = (NSUInteger)(character - 'A' + 10);
        } else {
            return NSNotFound;
        }

        digits += 1;

        if (digits > 15) {  // 60 bits: far beyond any legal chunk, and cannot overflow
            return NSNotFound;
        }

        value = (value << 4) | digit;
    }

    return value;
}

- (void)readNextBodyChunk:(NSMutableData *)chunkData completionBlock:(ReadBodyCompletionBlock)block {
    WSK_DCHECK([_request hasBody] && [_request usesChunkedTransferEncoding]);

    // Consumed chunks are skipped with a cursor and dropped from the buffer once per read,
    // never once per chunk. Dropping each chunk from the front moved every remaining byte
    // down, so one read holding thousands of tiny chunks cost time quadratic in their count:
    // a few megabytes of one-byte chunks pinned a core for over a minute, from any LAN peer,
    // on every body-accepting endpoint (a DAV PUT streams to disk, so no size cap bounded it).
    NSUInteger offset = 0;

    // ... and the search for the NEXT chunk-size line resumes where the last one gave up, because
    // that cursor advances only when a chunk COMPLETES. A size line that never ends — "5;" and then
    // megabytes of extension, dribbled — otherwise leaves it at zero and rescans the whole prefix
    // on every arriving byte: measured 0.35 ms of CPU per read at a 64 KB prefix rising to 2.80 ms
    // at 8 MB, so a client sending a few hundred bytes a second owns a core. Only the bytes that
    // could still BEGIN the token need re-examining, which for a two-byte CRLF is the final byte.
    NSUInteger scan = _chunkScanOffset;

    while (1) {
        if (scan < offset) {
            scan = offset;
        }

        if (scan > chunkData.length) {
            scan = chunkData.length;
        }

        NSRange range = [chunkData rangeOfData:_CRLFData options:0 range:NSMakeRange(scan, chunkData.length - scan)];

        if (range.location == NSNotFound) {
            // Nothing from `scan` on, so only a trailing CR could still start one.
            scan = (chunkData.length > offset) ? (chunkData.length - 1) : offset;
            break;
        }

        NSRange const extensionRange = [chunkData rangeOfData:[NSData dataWithBytes:";" length:1] options:0 range:NSMakeRange(offset, range.location - offset)];  // Ignore chunk extensions
        char const *const bytes = chunkData.bytes;
        NSUInteger end = range.location;
        if (extensionRange.location != NSNotFound) {
            end = extensionRange.location;
            while (end > offset && (bytes[end - 1] == ' ' || bytes[end - 1] == '\t')) {
                --end;  // BWS is permitted immediately before the extension separator.
            }
        }
        NSUInteger length = _ScanHexNumber(bytes + offset, end - offset);

        if (length != NSNotFound) {
            if (length) {
                if (length > WSKMaxInMemoryBodyLength()) {
                    // A single chunk is buffered whole in memory before being written, so
                    // cap its declared size. Legitimate chunked uploads use many smaller
                    // chunks; this only rejects a pathologically large single chunk.
                    WSK_LOG_ERROR(@"Chunk size %lu exceeds the %lu byte limit reading request body on socket %i", (unsigned long)length, (unsigned long)WSKMaxInMemoryBodyLength(), _socket);
                    _bodyFailureStatus = kWSKHTTPStatusCode_RequestEntityTooLarge;
                    block(NO);
                    return;
                }

                if (chunkData.length < range.location + range.length + length + 2) {
                    break;
                }

                const char *ptr = (char *)chunkData.bytes + range.location + range.length + length;

                if ((*ptr == '\r') && (*(ptr + 1) == '\n')) {
                    NSError *error = nil;

                    if ([_request performWriteData:[chunkData subdataWithRange:NSMakeRange(range.location + range.length, length)] error:&error]) {
                        offset = range.location + range.length + length + 2;
                        scan = offset;
                    } else {
                        WSK_LOG_ERROR(@"Failed writing request body on socket %i: %@", _socket, error);
                        [self _noteBodyFailure:error];
                        block(NO);
                        return;
                    }
                } else {
                    WSK_LOG_ERROR(@"Missing terminating CRLF sequence for chunk reading request body on socket %i", _socket);
                    _bodyFailureStatus = kWSKHTTPStatusCode_BadRequest;
                    block(NO);
                    return;
                }
            } else {
                // Resumed for the same reason the size-line search above is: a trailer that never
                // ends would otherwise be rescanned in full on every arriving byte. Measured at an
                // 8 MB trailer, 1.37 ms of CPU per read before this, 0.07 after — the identical
                // shape one branch over, which the size-line cursor alone left open.
                NSUInteger trailerScan = MAX(_chunkTrailerScanOffset, range.location);

                if (trailerScan > chunkData.length) {
                    trailerScan = chunkData.length;
                }

                NSRange const trailerRange = [chunkData rangeOfData:_CRLFCRLFData options:0 range:NSMakeRange(trailerScan, chunkData.length - trailerScan)];  // Ignore trailers

                if (trailerRange.location != NSNotFound) {
                    block(YES);
                    return;
                }

                // Only the last three bytes can still begin the four-byte terminator.
                _chunkTrailerScanOffset = (chunkData.length > range.location + 3) ? (chunkData.length - 3) : range.location;
                break;  // Last-chunk marker seen but the terminating CRLFCRLF has not arrived
                        // yet: break to read more data. Without this, the loop re-runs with
                        // identical state forever (100% CPU), never fetching the missing bytes.
            }
        } else {
            WSK_LOG_ERROR(@"Invalid chunk length reading request body on socket %i", _socket);
            _bodyFailureStatus = kWSKHTTPStatusCode_BadRequest;
            block(NO);
            return;
        }
    }

    // Drop everything the loop consumed in one move. Each byte is moved at most once per read
    // it survives, and only a read that completed a chunk moves anything at all, so the cost
    // stays proportional to the bytes received.
    if (offset) {
        [chunkData replaceBytesInRange:NSMakeRange(0, offset) withBytes:NULL length:0];
    }

    _chunkScanOffset = (scan > offset) ? (scan - offset) : 0;  // Rebased onto the compacted buffer
    _chunkTrailerScanOffset = (_chunkTrailerScanOffset > offset) ? (_chunkTrailerScanOffset - offset) : 0;

    // Every loop break above falls through to here to read more bytes into the same
    // `chunkData`. The per-chunk cap (line above) only fires once a chunk-size line's
    // CRLF has been parsed; before that — a client that streams bytes never forming a
    // chunk-size-line CRLF, or that never terminates the last chunk's trailer — nothing
    // bounds the buffer, so it would grow until the app is jetsam/OOM-killed (the idle
    // timeout never fires while bytes keep arriving). Bound it at one max-size chunk
    // plus framing slack: a legitimate in-flight chunk needs at most that much buffered.
    if (chunkData.length > WSKMaxInMemoryBodyLength() + kHeadersMaxLength) {
        WSK_LOG_ERROR(@"Chunked transfer framing exceeds the buffer limit reading request body on socket %i", _socket);
        _bodyFailureStatus = kWSKHTTPStatusCode_RequestEntityTooLarge;
        block(NO);
        return;
    }

    // That cap is per-connection, and per-connection caps do not compose: with the
    // connection limit it allowed gigabytes in aggregate. Charge this buffer against the
    // process-wide ceiling too, and give bytes back as the parser drains them.
    if (![_chunkReservation reserveBytes:chunkData.length]) {
        WSK_LOG_ERROR(@"Refusing chunked body on socket %i: the server is already holding its %lu byte in-memory limit across all connections", _socket, (unsigned long)kWSKMaxTotalInMemoryLength);
        _bodyFailureStatus = kWSKHTTPStatusCode_ServiceUnavailable;
        block(NO);
        return;
    }

    [self readData:chunkData
             withLength:NSUIntegerMax
        completionBlock:^(BOOL success) {
            if (success) {
                [self readNextBodyChunk:chunkData completionBlock:block];
            } else {
                block(NO);
            }
        }];
}

@end

@implementation WSKConnection (Write)

- (void)writeData:(NSData *)data withCompletionBlock:(WriteDataCompletionBlock)block {
    dispatch_data_t const buffer = dispatch_data_create(data.bytes, data.length, _connectionQueue, ^{
        [data self];  // Keeps ARC from releasing data too early
    });

    if (_idleTimer) {
        dispatch_async(_connectionQueue, ^{  // Enqueued ahead of dispatch_write's handler on the same serial queue, so the increment always runs first
            self->_pendingIOCount += 1;
        });
    }

    dispatch_write(_socket, buffer, _connectionQueue, ^(dispatch_data_t remainingData, int error) {
        @autoreleasepool {
            if (self->_idleTimer) {
                self->_pendingIOCount -= 1;
            }

            if (error == 0) {
                WSK_DCHECK(remainingData == NULL);
                [self didWriteBytes:data.bytes length:data.length];
                block(YES);
            } else {
                WSK_LOG_ERROR(@"Error while writing to socket %i: %s (%i)", self->_socket, strerror(error), error);
                block(NO);
            }
        }
    });
#if !OS_OBJECT_USE_OBJC_RETAIN_RELEASE
    dispatch_release(buffer);
#endif
}

- (void)writeHeadersWithCompletionBlock:(WriteHeadersCompletionBlock)block {
    WSK_DCHECK(_responseMessage);
    CFDataRef data = CFHTTPMessageCopySerializedMessage(_responseMessage);
    [self writeData:(__bridge NSData *)data withCompletionBlock:block];
    CFRelease(data);
}

- (void)writeBodyWithCompletionBlock:(WriteBodyCompletionBlock)block {
    WSK_DCHECK([_response hasBody]);
    WSKConnectionTicket *const ticket = [[WSKConnectionTicket alloc] init];
    ticket.connection = self;
    ticket.bodyCompletion = block;
    _readerTicket = ticket;
    [_response performReadDataWithCompletion:^(NSData *data, NSError *error) {
        WSKConnection *const owner = ticket.connection;

        if (owner == nil) {
            return;
        }

        _PerformOnConnectionQueue(owner->_connectionQueue, ^{
            WSKConnection *const connection = ticket.connection;
            WriteBodyCompletionBlock const completion = ticket.bodyCompletion;
            ticket.connection = nil;
            ticket.bodyCompletion = nil;

            if (connection == nil) {
                return;
            }

            connection->_readerTicket = nil;
            [connection _writeBodyData:data error:error completionBlock:completion];
        });
    }];
}

- (void)_writeBodyData:(NSData *)data error:(NSError *)error completionBlock:(WriteBodyCompletionBlock)block {
    if (data) {
        if (_remainingResponseBytes != NSUIntegerMax) {
            if (data.length > _remainingResponseBytes || (!data.length && _remainingResponseBytes)) {
                WSK_LOG_ERROR(@"Reader did not honor Content-Length on socket %i", _socket);
                block(NO);  // Headers already went out. Do not send surplus bytes or reuse the socket.
                return;
            }
            _remainingResponseBytes -= data.length;
        }
        if (data.length) {
            if ([self _shouldChunkResponse]) {
                const char *hexString = [[NSString stringWithFormat:@"%lx", (unsigned long)data.length] UTF8String];
                size_t hexLength = strlen(hexString);
                NSData *const chunk = [NSMutableData dataWithLength:(hexLength + 2 + data.length + 2)];

                if (chunk == nil) {
                    WSK_LOG_ERROR(@"Failed allocating memory for response body chunk for socket %i: %@", self->_socket, error);
                    block(NO);
                    return;
                }

                char *ptr = (char *)[(NSMutableData *)chunk mutableBytes];
                bcopy(hexString, ptr, hexLength);
                ptr += hexLength;
                *ptr++ = '\r';
                *ptr++ = '\n';
                bcopy(data.bytes, ptr, data.length);
                ptr += data.length;
                *ptr++ = '\r';
                *ptr = '\n';
                data = chunk;
            }

            [self writeData:data
                withCompletionBlock:^(BOOL success) {
                    if (success) {
                        [self writeBodyWithCompletionBlock:block];
                    } else {
                        block(NO);
                    }
                }];
        } else {
            if ([self _shouldChunkResponse]) {
                [self writeData:_lastChunkData
                    withCompletionBlock:^(BOOL success) {
                        block(success);
                    }];
            } else {
                block(YES);
            }
        }
    } else {
        WSK_LOG_ERROR(@"Failed reading response body for socket %i: %@", self->_socket, error);
        block(NO);
    }
}

@end

@implementation WSKConnection (Subclassing)

- (BOOL)open {
#ifdef __WEBSERVERKIT_ENABLE_TESTING__

    if (_recordingEnabled) {
        _connectionIndex = atomic_fetch_add(&_connectionCounter, 1) + 1;

        _requestPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSProcessInfo processInfo] globallyUniqueString]];
        _requestFD = open([_requestPath fileSystemRepresentation], O_CREAT | O_TRUNC | O_WRONLY, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH);
        WSK_DCHECK(_requestFD > 0);

        _responsePath = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSProcessInfo processInfo] globallyUniqueString]];
        _responseFD = open([_responsePath fileSystemRepresentation], O_CREAT | O_TRUNC | O_WRONLY, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH);
        WSK_DCHECK(_responseFD > 0);
    }

#endif

    return YES;
}

- (void)didReadBytes:(const void *)bytes length:(NSUInteger)length {
    WSK_LOG_DEBUG(@"Connection received %lu bytes on socket %i", (unsigned long)length, _socket);
    _totalBytesRead += length;
    if (length && _awaitingNextRequest) {
        _awaitingNextRequest = NO;
        _headerPhaseTicks = 0;
        if (_keepAliveTimer) {
            dispatch_source_cancel(_keepAliveTimer);
            _keepAliveTimer = nil;
        }
    }

#ifdef __WEBSERVERKIT_ENABLE_TESTING__

    if ((_requestFD > 0) && (write(_requestFD, bytes, length) != (ssize_t)length)) {
        WSK_LOG_ERROR(@"Failed recording request data: %s (%i)", strerror(errno), errno);
        close(_requestFD);
        _requestFD = 0;
    }

#endif
}

- (void)didWriteBytes:(const void *)bytes length:(NSUInteger)length {
    WSK_LOG_DEBUG(@"Connection sent %lu bytes on socket %i", (unsigned long)length, _socket);
    _totalBytesWritten += length;

#ifdef __WEBSERVERKIT_ENABLE_TESTING__

    if ((_responseFD > 0) && (write(_responseFD, bytes, length) != (ssize_t)length)) {
        WSK_LOG_ERROR(@"Failed recording response data: %s (%i)", strerror(errno), errno);
        close(_responseFD);
        _responseFD = 0;
    }

#endif
}

- (NSURL *)rewriteRequestURL:(NSURL *)url withMethod:(NSString *)method headers:(NSDictionary<NSString *, NSString *> *)headers {
    return url;
}

// Compare two credential strings without an early-out on the first differing
// byte, to avoid leaking how much of a credential/digest was correct via response
// timing. Length differences still leak length, which is not sensitive here.
static BOOL _ConstantTimeEqualStrings(NSString *a, NSString *b) {
    if ((a == nil) || (b == nil)) {
        return NO;
    }
    // Compare the full byte strings: -UTF8String with strlen stops at an embedded NUL, which
    // a client can put in a header, so "X" and "X\0Y" compared equal.
    NSData *const da = [a dataUsingEncoding:NSUTF8StringEncoding];
    NSData *const db = [b dataUsingEncoding:NSUTF8StringEncoding];

    if ((da == nil) || (db == nil)) {
        return NO;
    }
    const char *ca = da.bytes;
    const char *cb = db.bytes;
    size_t const la = da.length;
    size_t const lb = db.length;
    size_t n = (la > lb) ? la : lb;
    unsigned char diff = (unsigned char)(la ^ lb);
    for (size_t i = 0; i < n; i++) {
        unsigned char x = (i < la) ? (unsigned char)ca[i] : 0;
        unsigned char y = (i < lb) ? (unsigned char)cb[i] : 0;
        diff |= (unsigned char)(x ^ y);
    }
    return (diff == 0);
}

// Timestamp and sign a distinct challenge for each client with the current
// listener's secret. Only authenticated requests allocate replay records.
#define kDigestNonceLifetime 300.0  // seconds a nonce stays valid after issue

static NSString *_GenerateDigestNonce(NSString *secret) {
    CFAbsoluteTime const now = CFAbsoluteTimeGetCurrent();
    unsigned long long seconds = (unsigned long long)now;
    NSString *const stamp = [NSString stringWithFormat:@"%llX-%@", seconds, [NSUUID UUID].UUIDString];
    return [NSString stringWithFormat:@"%@.%@", stamp, WSKComputeMD5Digest(@"%@:%@", stamp, secret)];
}

// Returns YES if `nonce` is one this listener issued (its MAC verifies). On success,
// *expired reports whether it has aged past its lifetime — a genuine but stale nonce,
// answered with stale=TRUE so a compliant client retries transparently.
static BOOL _ValidateDigestNonce(NSString *nonce, NSString *secret, BOOL *expired, CFAbsoluteTime *expiry) {
    *expired = NO;
    if (nonce.length == 0) {
        return NO;
    }

    NSRange const dot = [nonce rangeOfString:@"." options:NSBackwardsSearch];
    if (dot.location == NSNotFound) {
        return NO;
    }

    NSString *const stamp = [nonce substringToIndex:dot.location];
    NSString *const mac = [nonce substringFromIndex:(dot.location + 1)];

    if (!_ConstantTimeEqualStrings(mac, WSKComputeMD5Digest(@"%@:%@", stamp, secret))) {
        return NO;  // Not minted by us (forged, or from a previous process run).
    }

    unsigned long long seconds = 0;
    if (![[NSScanner scannerWithString:stamp] scanHexLongLong:&seconds]) {
        return NO;
    }

    *expiry = (CFAbsoluteTime)seconds + kDigestNonceLifetime;
    CFAbsoluteTime const elapsed = CFAbsoluteTimeGetCurrent() - (CFAbsoluteTime)seconds;
    if ((elapsed < 0.0) || (elapsed > kDigestNonceLifetime)) {
        *expired = YES;
    }

    return YES;
}

// Reduce a Digest "uri" parameter to its decoded path so it can be compared to the
// request's actual path. Handles origin-form ("/a?b") and absolute-form
// ("http://h/a?b") request-targets, and strips any query/fragment.
static NSString *_DigestURIPath(NSString *uri) {
    if (uri == nil) {
        return nil;
    }

    NSRange const cut = [uri rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"?#"]];
    NSString *target = (cut.location != NSNotFound) ? [uri substringToIndex:cut.location] : uri;

    // NSLiteralSearch on both, so this parse says what it means: the default search honours
    // composed character sequences, and a combining mark straight after a separator would hide
    // it. MEASURED not to be reachable here — the "uri" comes from the Authorization header,
    // which CFHTTPMessage decodes as Latin-1, and the percent-decoding that could produce a real
    // combining mark runs AFTER this reduction. Kept so the reduction does not depend on either
    // of those staying as they are.
    NSRange const scheme = [target rangeOfString:@"://" options:NSLiteralSearch];
    if (scheme.location != NSNotFound) {
        NSString *const rest = [target substringFromIndex:(scheme.location + 3)];
        NSRange slash = [rest rangeOfString:@"/" options:NSLiteralSearch];
        target = (slash.location != NSNotFound) ? [rest substringFromIndex:slash.location] : @"/";
    }

    return WSKUnescapeURLString(target);
}

// The other half of the same target: everything from the first "?" up to any fragment, RAW. Raw
// because both sides of the comparison are verbatim wire text — the client's own uri directive and
// the request line it sent — so unescaping either could fold two distinct spellings into one.
static NSString *_DigestURIQuery(NSString *uri) {
    if (uri == nil) {
        return nil;
    }

    // Literal, for the reason _DigestURIPath states above its own searches.
    NSRange const mark = [uri rangeOfString:@"?" options:NSLiteralSearch];

    if (mark.location == NSNotFound) {
        return nil;
    }

    NSString *const rest = [uri substringFromIndex:(mark.location + 1)];
    NSRange const fragment = [rest rangeOfString:@"#" options:NSLiteralSearch];
    return (fragment.location != NSNotFound) ? [rest substringToIndex:fragment.location] : rest;
}

// An UNQUOTED Digest parameter — qop, nc and algorithm are all sent bare, while everything else is
// quoted. Authorization parameters are comma-separated, but WSKExtractHeaderValueParameter
// deliberately does NOT end an unquoted value at a comma: RFC 2046 lets a multipart boundary
// contain one, and terminating there truncated real uploads. A digest token never can — "," is not
// a tchar — so cut there here, at the one place these parameters are read, rather than reopening
// that decision for every caller. Without this, "qop=auth, nc=00000001" hands back "auth," and
// "00000001,", both of which go straight into the hash and make every qop credential fail.
static NSString *_Nullable _DigestToken(NSString *header, NSString *name) {
    NSString *const value = WSKExtractHeaderValueParameter(header, name);

    if (value == nil) {
        return nil;  // Never ask a nil receiver for a range: it answers a ZEROED one, not NSNotFound.
    }

    NSRange const comma = [value rangeOfString:@"," options:NSLiteralSearch];

    return (comma.location == NSNotFound) ? value : [value substringToIndex:comma.location];
}

// Absent on both sides is a match; absent on one is not. Spelled out rather than left to
// -isEqualToString: on a nil receiver, which answers NO by accident of messaging nil rather than by
// decision — a distinction that has cost this codebase real defects.
static BOOL _DigestTargetPartsAgree(NSString *fromCredential, NSString *fromRequest) {
    if ((fromCredential == nil) || (fromRequest == nil)) {
        return (fromCredential == nil) && (fromRequest == nil);
    }

    return [fromCredential isEqualToString:fromRequest];
}

// https://tools.ietf.org/html/rfc2617
- (WSKResponse *)preflightRequest:(WSKRequest *)request {
    WSK_LOG_DEBUG(@"Connection on socket %i preflighting request \"%@ %@\" with %lu bytes body", _socket, _virtualHEAD ? @"HEAD" : _request.method, _request.logPath, (unsigned long)_totalBytesRead);
    WSKResponse *response = nil;

    // A CORS preflight (an OPTIONS request carrying "Access-Control-Request-Method")
    // must not require credentials: browsers never send "Authorization" on preflight
    // per the CORS spec, so enforcing auth here rejects it with 401 and breaks every
    // subsequent cross-origin request. Let it through to the handler so the app can
    // answer the preflight. See swisspol/WSKWebServer#479.
    //
    // "Origin" is required as well as "Access-Control-Request-Method": a real preflight
    // always carries both, so demanding both keeps the exemption to the case it exists
    // for. Without it, any client could reach an OPTIONS handler unauthenticated just by
    // setting one header. Note the request is still dispatched to the application's
    // OPTIONS handler with no credentials, so such a handler must only describe
    // capabilities — never read, write, or enumerate anything.
    if ([request.method isEqualToString:@"OPTIONS"] && request.headers[@"Origin"] && request.headers[@"Access-Control-Request-Method"]) {
        return nil;
    }

    if (_authenticationBasicAccounts) {
        __block BOOL authenticated = NO;
        NSString *const authorizationHeader = request.headers[@"Authorization"];

        if (authorizationHeader && [authorizationHeader rangeOfString:@"Basic " options:(NSCaseInsensitiveSearch | NSAnchoredSearch)].location == 0) {
            NSString *const basicAccount = [authorizationHeader substringFromIndex:6];
            [_authenticationBasicAccounts enumerateKeysAndObjectsUsingBlock:^(NSString *username, NSString *digest, BOOL *stop) {
                if (_ConstantTimeEqualStrings(basicAccount, digest)) {  // Do not *stop early: keep the match position from leaking via timing.
                    authenticated = YES;
                }
            }];
        }

        if (!authenticated) {
            response = [WSKResponse responseWithStatusCode:kWSKHTTPStatusCode_Unauthorized];
            [response setValue:[NSString stringWithFormat:@"Basic realm=\"%@\"", _authenticationRealm] forAdditionalHeader:@"WWW-Authenticate"];
        }
    } else if (_authenticationDigestAccounts) {
        BOOL authenticated = NO;
        BOOL isStaled = NO;
        NSString *const authorizationHeader = request.headers[@"Authorization"];

        if (authorizationHeader && [authorizationHeader rangeOfString:@"Digest " options:(NSCaseInsensitiveSearch | NSAnchoredSearch)].location == 0) {
            NSString *const realm = WSKExtractHeaderValueParameter(authorizationHeader, @"realm");

            if (realm && [_authenticationRealm isEqualToString:realm]) {
                NSString *const nonce = WSKExtractHeaderValueParameter(authorizationHeader, @"nonce");
                BOOL nonceExpired = NO;

                CFAbsoluteTime expiry = 0;
                if (_ValidateDigestNonce(nonce, _listenerRun.digestSecret, &nonceExpired, &expiry)) {
                    if (nonceExpired) {
                        isStaled = YES;  // Genuine nonce, just aged out: stale=TRUE lets the client retry silently.
                    } else {
                        NSString *const username = WSKExtractHeaderValueParameter(authorizationHeader, @"username");
                        NSString *const uri = WSKExtractHeaderValueParameter(authorizationHeader, @"uri");
                        NSString *const actualResponse = WSKExtractHeaderValueParameter(authorizationHeader, @"response");
                        NSString *const ha1 = _authenticationDigestAccounts[username];
                        // Bind the credential to the resource actually requested: HA2 is
                        // computed over the client-supplied "uri", so without requiring it to
                        // match the real request path a captured Authorization header would
                        // authenticate any other same-method resource. An unknown username MUST
                        // also be rejected here — otherwise ha1 is nil and formats into the
                        // digest as the literal "(null)", whose every input is attacker-known
                        // (nonce and realm are disclosed in the 401; method and uri are
                        // attacker-chosen), forging a valid response with no password at all.
                        // Both halves of the request target, because RFC 7616 §3.4.6 asks whether
                        // the uri directive designates the same RESOURCE as the request line, and
                        // request.path never carries a query — so comparing paths alone left the
                        // query covered by nothing. On the uploader that is where every operation
                        // names its target (/list?path=, /download?path=), so one captured exchange
                        // authorized that endpoint against any argument until the nonce expired.
                        NSString *const requestQuery = CFBridgingRelease(CFURLCopyQueryString((CFURLRef)request.URL, NULL));

                        if ((ha1 != nil) && [_DigestURIPath(uri) isEqualToString:request.path] &&
                            _DigestTargetPartsAgree(_DigestURIQuery(uri), requestQuery)) {
                            // RFC 7616 §3.4.3 computes A2 from the method the CLIENT sent. A mapped
                            // HEAD has already been rewritten to GET before preflight runs (that
                            // rewrite is the point of WSKOption_AutomaticallyMapHEADToGET, on by
                            // default), so hashing request.method compared the client's HEAD digest
                            // against a GET one: they can never agree, and every HEAD carrying
                            // correct credentials was answered 401 with a fresh challenge, forever.
                            // Fails closed, but it makes a method real clients probe with —
                            // `curl -I`, the HEAD a sync client issues before a large download —
                            // permanently unauthenticable.
                            NSString *const wireMethod = request.isVirtualHEAD ? @"HEAD" : request.method;
                            NSString *const ha2 = WSKComputeMD5Digest(@"%@:%@", wireMethod, uri);  // Use "uri" not "request.path": the query string is part of the client's digest
                            // RFC 7616 §3.4.6 picks the computation by what the CLIENT sent, not by
                            // what the challenge offered — so a client that ignores our qop still
                            // gets the RFC 2069 form it used, and both stay supported.
                            NSString *const qop = _DigestToken(authorizationHeader, @"qop");
                            NSString *expectedResponse = nil;
                            NSUInteger count = 1;

                            if (qop.length) {
                                NSString *const nonceCount = _DigestToken(authorizationHeader, @"nc");
                                NSString *const clientNonce = WSKExtractHeaderValueParameter(authorizationHeader, @"cnonce");

                                // Only "auth" is offered, and only "auth" can be honoured: "auth-int"
                                // folds a hash of the request BODY into HA2, which the HA2 above is
                                // not, so accepting it would be checking against a digest neither
                                // side computed. nc and cnonce are required with qop (§3.4) and are
                                // hashed verbatim, so a missing one cannot be defaulted.
                                count = nonceCount.length == 8 && [nonceCount lengthOfBytesUsingEncoding:NSUTF8StringEncoding] == 8 ? _ScanHexNumber(nonceCount.UTF8String, 8) : NSNotFound;
                                if (([qop caseInsensitiveCompare:@"auth"] == NSOrderedSame) && count != NSNotFound && count && clientNonce.length) {
                                    expectedResponse = WSKComputeMD5Digest(@"%@:%@:%@:%@:%@:%@", ha1, nonce, nonceCount, clientNonce, qop, ha2);
                                }
                            } else {
                                expectedResponse = WSKComputeMD5Digest(@"%@:%@:%@", ha1, nonce, ha2);
                            }

                            if ((expectedResponse != nil) && _ConstantTimeEqualStrings(actualResponse, expectedResponse)) {
                                // RFC 2069 has no count. Treat each legacy response as single-use
                                // and re-challenge it with a fresh nonce on repetition.
                                NSString *const key = qop.length ? [NSString stringWithFormat:@"%@:%@", nonce, ha1] : expectedResponse;
                                authenticated = [_listenerRun recordDigestCount:count key:key expiry:expiry];
                                isStaled = !authenticated;
                            }
                        }
                    }
                } else if (nonce.length) {
                    isStaled = YES;  // A nonce we never issued (forged, or from a prior process run): re-challenge as stale so a well-behaved client retries with the fresh one rather than re-prompting.
                }
            }
        }

        if (!authenticated) {
            response = [WSKResponse responseWithStatusCode:kWSKHTTPStatusCode_Unauthorized];
            // qop and algorithm are what make this an RFC 7616 challenge rather than the RFC 2069
            // one §3.3 calls obsolete. That distinction is not cosmetic: every neon-based client —
            // cadaver, davfs2, sitecopy, and litmus, the conformance suite this project reaches for
            // — REFUSES a qop-less challenge outright ("legacy Digest challenge not supported")
            // instead of falling back, so none of them could authenticate at all. curl and macOS's
            // own WebDAVFS accept either form, which is why every in-house probe passed.
            //
            [response setValue:[NSString stringWithFormat:@"Digest realm=\"%@\", qop=\"auth\", algorithm=MD5, nonce=\"%@\"%@", _authenticationRealm, _GenerateDigestNonce(_listenerRun.digestSecret), isStaled ? @", stale=TRUE" : @""] forAdditionalHeader:@"WWW-Authenticate"];
        }
    }

    return response;
}

- (void)processRequest:(WSKRequest *)request completion:(WSKCompletionBlock)completion {
    WSK_LOG_DEBUG(@"Connection on socket %i processing request \"%@ %@\" with %lu bytes body", _socket, _virtualHEAD ? @"HEAD" : _request.method, _request.logPath, (unsigned long)_totalBytesRead);

    if (_handler.asyncProcessBlock) {
        _handler.asyncProcessBlock(request, [completion copy]);
    } else {
        completion(nil);
    }
}

// RFC 9110 §13.1.3: a recipient MUST ignore If-Modified-Since when If-None-Match is
// present. Evaluating the date first lets a revalidation carrying a *stale* ETag still get
// a 304 whenever the replacement's mtime is not strictly newer — and per RFC 9111 §4.3.4
// the client updates its stored headers from that 304, so it holds the old body under the
// new ETag and every later revalidation matches too: the stale copy is pinned indefinitely,
// which is precisely what the ETag exists to prevent.
static inline BOOL _CompareResources(NSString *responseETag, NSString *requestETag, NSDate *responseLastModified, NSDate *requestLastModified) {
    if (requestETag) {
        return WSKEntityTagMatchesList(YES, responseETag, requestETag, NO);
    }

    // EXACT equality, not "not newer". Answering 304 for an equal-or-OLDER mtime pins a date-only
    // client on stale bytes permanently: restore a previous build (rsync -a, cp -p, touch -t) and
    // the client is told 304, keeps its body, and per RFC 9111 §4.3.4 adopts the CURRENT validators
    // from that 304 — so its next revalidation matches on the ETag too and nothing dislodges it. It
    // also answered 304 for a future If-Modified-Since, i.e. a resource the client cannot hold.
    //
    // Safe to tighten only because _NSDateFromTimeSpec truncates Last-Modified to whole seconds and
    // WSKParseRFC822 parses at the same precision, so a client echoing back what it was given still
    // compares equal. Matches nginx's default ("if_modified_since exact").
    if (requestLastModified && responseLastModified) {
        return [responseLastModified compare:requestLastModified] == NSOrderedSame;
    }

    return NO;
}

- (WSKResponse *)overrideResponse:(WSKResponse *)response forRequest:(WSKRequest *)request {
    // Subclasses may adjust or replace the handler's response before calling super. Select
    // encoding here so those supported overrides receive the same conditional evaluation.
    response = [self _responseBySelectingContentEncoding:response forRequest:request];
    BOOL const isRead = [request.method isEqualToString:@"GET"] || [request.method isEqualToString:@"HEAD"];

    // Mutations must check preconditions against the old state in the handler.
    // A file 416 here still represents a successful selection before applying Range.
    BOOL const rangeFailure = response.statusCode == kWSKHTTPStatusCode_RequestedRangeNotSatisfiable &&
                              [response isKindOfClass:[WSKFileResponse class]] && response.eTag != nil;
    if (!isRead || (!_StatusIsSuccessful(response.statusCode) && !rangeFailure)) {
        return response;
    }

    NSString *const ifMatch = request.headers[@"If-Match"];
    NSString *const ifUnmodifiedSince = request.headers[@"If-Unmodified-Since"];

    if (ifMatch != nil) {
        // A 2xx read IS a current representation, so "*" holds here by construction.
        if (!WSKEntityTagMatchesList(YES, response.eTag, ifMatch, YES)) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_PreconditionFailed message:@"\"If-Match\" precondition failed for \"%@\"", request.path];
        }
    } else if (ifUnmodifiedSince != nil) {
        NSDate *const limit = WSKParseRFC822(ifUnmodifiedSince);
        NSDate *const lastModified = response.lastModifiedDate;

        // An unparseable date is ignored (RFC 9110 §13.1.4), and so is a response without a
        // modification date — which includes one the timestamp seal is deliberately
        // withholding: inside the bucket a date cannot distinguish two representations, so
        // it cannot be allowed to refuse one either.
        if ((limit != nil) && (lastModified != nil) &&
            (floor(lastModified.timeIntervalSince1970) > floor(limit.timeIntervalSince1970))) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_PreconditionFailed message:@"\"If-Unmodified-Since\" precondition failed for \"%@\"", request.path];
        }
    }

    if (_CompareResources(response.eTag, request.ifNoneMatch, response.lastModifiedDate, request.ifModifiedSince)) {
        WSKResponse *const newResponse = [WSKResponse responseWithStatusCode:kWSKHTTPStatusCode_NotModified];
        newResponse.cacheControlMaxAge = response.cacheControlMaxAge;
        newResponse.lastModifiedDate = response.lastModifiedDate;
        newResponse.eTag = response.eTag;

        // RFC 9110 section 15.4.5: preserve the cache metadata a 200 would have sent.
        // ETag and Last-Modified already use typed properties above. Enumerate because the
        // additional-header dictionary's lookup is case-sensitive, unlike HTTP field names.
        // Do not copy arbitrary headers: payload framing or encoding from the discarded
        // response must not leak into this bodyless 304 (nor cache policy into a 412).
        [response.additionalHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *header, NSString *value, BOOL *stop) {
            NSString *const name = [header lowercaseString];

            if ([name isEqualToString:@"cache-control"] || [name isEqualToString:@"content-location"] ||
                [name isEqualToString:@"date"] || [name isEqualToString:@"expires"] || [name isEqualToString:@"vary"]) {
                [newResponse setValue:value forAdditionalHeader:header];
            }
        }];

        WSK_DCHECK(newResponse);
        return newResponse;
    }

    return response;
}

- (void)abortRequest:(WSKRequest *)request withStatusCode:(NSInteger)statusCode {
    WSK_DCHECK(_responseMessage == NULL);
    WSK_DCHECK((statusCode >= 400) && (statusCode < 600));
    _requestReceived = YES;  // Reading is over either way; only the error response remains
    [self _initializeResponseHeadersWithStatusCode:statusCode];
    if (statusCode == kWSKHTTPStatusCode_ServiceUnavailable) {
        CFHTTPMessageSetHeaderFieldValue(_responseMessage, CFSTR("Retry-After"), CFSTR("1"));
    }
    [self writeHeadersWithCompletionBlock:^(BOOL success) {
        if (success) {
            [self _beginLingeringCloseIfNeeded];
        }
    }];
    WSK_LOG_DEBUG(@"Connection aborted with status code %i on socket %i", (int)statusCode, _socket);
}

// One request's worth of bookkeeping: move its recording into place and write its access-log line.
// Split out of -close, which is a once-per-CONNECTION hook, because a reused connection owes one of
// these per REQUEST — and the last request on such a connection reaches only -close.
- (void)_flushRequestRecordAndLog {
    _requestLogged = YES;  // Cleared when the next request's header block arrives, so -close cannot double-log
#ifdef __WEBSERVERKIT_ENABLE_TESTING__

    if (_requestPath) {
        BOOL success = NO;
        NSError *error = nil;

        if (_requestFD > 0) {
            close(_requestFD);
            NSString *name = [NSString stringWithFormat:@"%03lu-%@.request", (unsigned long)_connectionIndex, _virtualHEAD ? @"HEAD" : _request.method];
            success = [[NSFileManager defaultManager] moveItemAtPath:_requestPath toPath:[[[NSFileManager defaultManager] currentDirectoryPath] stringByAppendingPathComponent:name] error:&error];
        }

        if (!success) {
            WSK_LOG_ERROR(@"Failed saving recorded request: %@", error);
            WSK_DNOT_REACHED();
        }

        unlink([_requestPath fileSystemRepresentation]);
    }

    if (_responsePath) {
        BOOL success = NO;
        NSError *error = nil;

        if (_responseFD > 0) {
            close(_responseFD);
            NSString *name = [NSString stringWithFormat:@"%03lu-%i.response", (unsigned long)_connectionIndex, (int)_statusCode];
            success = [[NSFileManager defaultManager] moveItemAtPath:_responsePath toPath:[[[NSFileManager defaultManager] currentDirectoryPath] stringByAppendingPathComponent:name] error:&error];
        }

        if (!success) {
            WSK_LOG_ERROR(@"Failed saving recorded response: %@", error);
            WSK_DNOT_REACHED();
        }

        unlink([_responsePath fileSystemRepresentation]);
    }

#endif /* ifdef __WEBSERVERKIT_ENABLE_TESTING__ */

    if (_request) {
        WSK_LOG_VERBOSE(@"[%@] %@ %i \"%@ %@\" (%lu | %lu)", self.localAddressString, self.remoteAddressString, (int)_statusCode, _virtualHEAD ? @"HEAD" : _request.method, _request.logPath, (unsigned long)_totalBytesRead, (unsigned long)_totalBytesWritten);
    } else {
        WSK_LOG_VERBOSE(@"[%@] %@ %i \"(invalid request)\" (%lu | %lu)", self.localAddressString, self.remoteAddressString, (int)_statusCode, (unsigned long)_totalBytesRead, (unsigned long)_totalBytesWritten);
    }
}

- (void)close {
    // The connection is ending. Only the request still un-flushed is owed anything here: on a
    // reused connection every earlier one was flushed as its response completed, and flushing again
    // would log a second, emptied-out line for a request that has already been reset away.
    if (!_requestLogged) {
        [self _flushRequestRecordAndLog];
    }
}

@end
