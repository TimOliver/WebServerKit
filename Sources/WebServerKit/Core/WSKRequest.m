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

#import <zlib.h>

#import "WSKPrivate.h"

NSString *const WSKRequestAttribute_RegexCaptures = @"WSKRequestAttribute_RegexCaptures";

#define kGZipInitialBufferSize (256 * 1024)

@interface WSKBodyDecoder : NSObject <WSKBodyWriter>
@end

@interface WSKGZipDecoder : WSKBodyDecoder
@end

@implementation WSKBodyDecoder {
    WSKRequest *__unsafe_unretained _request;
    id<WSKBodyWriter> __unsafe_unretained _writer;
}

- (instancetype)initWithRequest:(WSKRequest *_Nonnull)request writer:(id<WSKBodyWriter> _Nonnull)writer {
    if ((self = [super init])) {
        _request = request;
        _writer = writer;
    }

    return self;
}

- (BOOL)open:(NSError **)error {
    return [_writer open:error];
}

- (BOOL)writeData:(NSData *)data error:(NSError **)error {
    return [_writer writeData:data error:error];
}

- (BOOL)close:(NSError **)error {
    return [_writer close:error];
}

@end

@implementation WSKGZipDecoder {
    z_stream _stream;
    BOOL _finished;
    NSUInteger _totalDecoded;
    WSKMemoryReservation *_reservation;
}

- (BOOL)open:(NSError **)error {
    int const result = inflateInit2(&_stream, 15 + 16);

    if (result != Z_OK) {
        if (error) {
            *error = [NSError errorWithDomain:kZlibErrorDomain code:result userInfo:nil];
        }

        return NO;
    }

    if (![super open:error]) {
        inflateEnd(&_stream);
        return NO;
    }

    _reservation = [[WSKMemoryReservation alloc] init];
    return YES;
}

- (BOOL)writeData:(NSData *)data error:(NSError **)error {
    // The stream already reported Z_STREAM_END, so these bytes are either padding
    // after the member or a second concatenated member. Refuse rather than discard:
    // silently dropping them hands the handler less data than the client sent while
    // still answering with a success status, and the client has no way to tell.
    if (_finished) {
        if (data.length) {
            WSK_LOG_ERROR(@"Trailing data after the end of the gzip request body");

            if (error) {
                *error = [NSError errorWithDomain:kWSKErrorDomain code:kWSKRequestBodyError_Malformed userInfo:@{NSLocalizedDescriptionKey: @"Trailing data after end of gzip request body"}];
            }

            return NO;
        }

        return YES;
    }

    _stream.next_in = (Bytef *)data.bytes;
    _stream.avail_in = (uInt)data.length;
    NSMutableData *const decodedData = [[NSMutableData alloc] initWithLength:kGZipInitialBufferSize];

    if (decodedData == nil) {
        WSK_DNOT_REACHED();
        return NO;
    }

    // Charge the working buffer against the process-wide budget as soon as it exists,
    // and again below whenever it grows — see the note at the release site for why the
    // charge tracks the live buffer rather than the running total.
    if (![_reservation reserveBytes:decodedData.length]) {
        WSK_LOG_ERROR(@"Refusing to inflate: the server is already holding its %lu byte in-memory limit across all connections", (unsigned long)kWSKMaxTotalInMemoryLength);

        if (error) {
            *error = [NSError errorWithDomain:kWSKErrorDomain code:kWSKRequestBodyError_ServerAtCapacity userInfo:@{NSLocalizedDescriptionKey: @"Server is at its total in-memory capacity"}];
        }

        return NO;
    }

    NSUInteger length = 0;

    while (1) {
        NSUInteger const maxLength = decodedData.length - length;
        _stream.next_out = (Bytef *)((char *)decodedData.mutableBytes + length);
        _stream.avail_out = (uInt)maxLength;
        int const result = inflate(&_stream, Z_NO_FLUSH);

        if ((result != Z_OK) && (result != Z_STREAM_END)) {
            if (error) {
                *error = [NSError errorWithDomain:kZlibErrorDomain code:result userInfo:nil];
            }

            return NO;
        }

        length += maxLength - _stream.avail_out;

        // Bound total inflated output so a small highly-compressible body (a "zip
        // bomb") cannot balloon the output buffer and exhaust memory. Checked inside
        // the loop, before the next doubling, so we stop growing as soon as the cap
        // is crossed rather than after allocating past it.
        if (_totalDecoded + length > WSKMaxDecompressedBodyLength()) {
            WSK_LOG_ERROR(@"Decompressed request body exceeds the %lu byte limit", (unsigned long)WSKMaxDecompressedBodyLength());

            if (error) {
                *error = [NSError errorWithDomain:kWSKErrorDomain code:kWSKRequestBodyError_TooLarge userInfo:@{NSLocalizedDescriptionKey: @"Decompressed request body exceeds maximum size"}];
            }

            return NO;
        }

        // End the pass when zlib has finished the member, when it left output room (so it had
        // nothing more to write), OR when it has consumed all the input it was given. That last
        // clause matters: when the inflated output exactly fills the buffer, avail_out is 0 even
        // though zlib is done with this input — growing the buffer and calling inflate() again
        // with avail_in == 0 returns Z_BUF_ERROR, refusing a perfectly valid body.
        if ((result == Z_STREAM_END) || (_stream.avail_out > 0) || (_stream.avail_in == 0)) {
            if (result == Z_STREAM_END) {
                // Trailing bytes arriving in the SAME read as the end of the member are the
                // same error as trailing bytes in a later one, which the `_finished` guard
                // above already refuses. Without this the verdict depends on how the client
                // happened to split its writes — the invariant is that the same bytes get the
                // same answer whatever the segmentation.
                if (_stream.avail_in > 0) {
                    WSK_LOG_ERROR(@"Trailing data after the end of the gzip request body");

                    if (error) {
                        *error = [NSError errorWithDomain:kWSKErrorDomain code:kWSKRequestBodyError_Malformed userInfo:@{NSLocalizedDescriptionKey: @"Trailing data after end of gzip request body"}];
                    }

                    return NO;
                }

                _finished = YES;
            }

            break;
        }

        // zlib has used all the output buffer, so grow it and try again in case more
        // data is available — but never beyond the decompressed-size budget still
        // remaining for this stream (plus one byte, so the next inflate can cross the
        // cap and be rejected by the check above). Without this clamp a body that
        // inflates to just over the cap first doubles the buffer to twice the cap
        // (128 MB for the 64 MB cap) and commits it before the next check rejects it.
        NSUInteger const maxBufferLength = WSKMaxDecompressedBodyLength() - _totalDecoded + 1;
        NSUInteger const newBufferLength = 2 * decodedData.length;
        NSUInteger const targetBufferLength = (newBufferLength < maxBufferLength) ? newBufferLength : maxBufferLength;

        // Charge the larger buffer before committing to it, not after, so the budget is
        // never briefly exceeded by an allocation we have already made.
        if (![_reservation reserveBytes:targetBufferLength]) {
            WSK_LOG_ERROR(@"Refusing to inflate further: the server is already holding its %lu byte in-memory limit across all connections", (unsigned long)kWSKMaxTotalInMemoryLength);

            if (error) {
                *error = [NSError errorWithDomain:kWSKErrorDomain code:kWSKRequestBodyError_ServerAtCapacity userInfo:@{NSLocalizedDescriptionKey: @"Server is at its total in-memory capacity"}];
            }

            return NO;
        }

        decodedData.length = targetBufferLength;
    }
    _totalDecoded += length;
    decodedData.length = length;
    BOOL const success = length ? [super writeData:decodedData error:error] : YES;  // No need to call writer if we have no data yet

    // Release the working buffer's charge now that the downstream writer has taken
    // whatever it intends to keep and charged that itself. The reservation must track
    // the buffer we are *holding*, not the running total we have inflated — charging
    // the total parks the process-wide budget on memory already handed on and freed.
    [_reservation reserveBytes:0];
    return success;
}

- (BOOL)close:(NSError **)error {
    // A body that satisfied its Content-Length but stopped part-way through the gzip
    // stream arrives here with _finished == NO. Reporting success would hand the
    // handler a truncated body that looks complete, so refuse instead. Close the
    // downstream writer regardless, or its descriptor and staging file outlive the
    // refused transaction.
    inflateEnd(&_stream);

    if (!_finished) {
        WSK_LOG_ERROR(@"Truncated gzip request body");
        [super close:NULL];

        if (error) {
            *error = [NSError errorWithDomain:kWSKErrorDomain code:kWSKRequestBodyError_Malformed userInfo:@{NSLocalizedDescriptionKey: @"Truncated gzip request body"}];
        }

        return NO;
    }

    return [super close:error];
}

@end

// Parse an unsigned header value strictly: ASCII digits only, at least one, no overflow —
// a lenient parse ("5abc", " 5", clamped overflow) lets the framing the server uses differ
// from what the header literally says. Used for "Content-Length" and both halves of a
// "Range". NSUIntegerMax itself is refused: it is the "no body" sentinel for _contentLength.
static BOOL _ParseUnsignedHeaderValue(NSString *header, NSUInteger *outLength) {
    if (header.length == 0) {
        return NO;
    }

    unsigned long long value = 0;

    for (NSUInteger i = 0; i < header.length; i++) {
        unichar const character = [header characterAtIndex:i];

        if ((character < '0') || (character > '9')) {
            return NO;
        }

        unsigned long long digit = (unsigned long long)(character - '0');

        if (value > (ULLONG_MAX - digit) / 10) {
            return NO;
        }

        value = value * 10 + digit;
    }

    if (value >= (unsigned long long)NSUIntegerMax) {
        return NO;
    }

    *outLength = (NSUInteger)value;
    return YES;
}

// The one tokenizer for a "Transfer-Encoding" list, shared by the framing decision below and by
// WSKTransferEncodingIsUnsupported so the two can never read the same header differently.
static NSArray<NSString *> *_TransferCodingTokens(NSString *header) {
    NSMutableArray<NSString *> *const codings = [[NSMutableArray alloc] init];

    for (NSString *coding in [header componentsSeparatedByString:@","]) {
        NSString *token = coding;
        NSRange const parameters = [token rangeOfString:@";"];  // Transfer-parameters play no part in framing

        if (parameters.location != NSNotFound) {
            token = [token substringToIndex:parameters.location];
        }

        token = [[token stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] lowercaseString];

        if (token.length) {
            [codings addObject:token];
        }
    }

    return codings;
}

// Does the list name a transfer coding this server does not implement at all? That case owes
// 501 (RFC 9112 §6.1) rather than the 400 a malformed APPLICATION of an implemented coding
// gets, and the connection can only tell the two apart by asking — the initializer below has
// already collapsed both into a nil request by the time the refusal is written.
BOOL WSKTransferEncodingIsUnsupported(NSString *header) {
    for (NSString *token in _TransferCodingTokens(header)) {
        if (![token isEqualToString:@"chunked"] && ![token isEqualToString:@"identity"]) {
            return YES;
        }
    }

    return NO;
}

// Parse a "Transfer-Encoding" list (RFC 7230 §3.3.1). Returns YES when the body uses
// chunked framing; sets *outRejected when the framing cannot be honoured at all. A real
// list parse, not a string comparison: legal spellings like "chunked;a=b" and
// "gzip, chunked" must be refused rather than read as "no body" — the caller must never
// mistake an unread body for an empty one.
static BOOL _ParseTransferEncoding(NSString *header, BOOL *outRejected) {
    *outRejected = NO;
    NSArray<NSString *> *const codings = _TransferCodingTokens(header);

    if (codings.count == 0) {
        *outRejected = YES;
        return NO;
    }

    // HTTP/1.1 requires the last transfer coding of a request to be chunked.
    // A Content-Length cannot restore framing for the obsolete identity coding.
    if (codings.count == 1 && [codings.firstObject isEqualToString:@"chunked"]) {
        return YES;
    }

    *outRejected = YES;
    return NO;
}

// Does "Accept-Encoding" permit this coding? (RFC 9110 §12.5.3.) A token-exact parse
// with q-values: a substring search says YES to "gzip;q=0" — a client explicitly refusing
// it — which is wrong in the direction that sends a body the client cannot read. "x-gzip"
// is the RFC 9110 §8.4.1 synonym the request-decoding side below already honours.
// Identity is acceptable unless excluded. For gzip, retain the conservative public API's
// requirement for affirmative acceptance, including when the header is absent or empty.
static double _CodingQuality(NSString *header, NSString *coding, double defaultQuality, BOOL useWildcard) {
    if (header.length == 0) {
        return defaultQuality;
    }

    double wildcardQuality = -1.0;

    for (NSString *element in [header componentsSeparatedByString:@","]) {
        NSArray<NSString *> *const parts = [element componentsSeparatedByString:@";"];
        NSString *const token = [[parts.firstObject stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] lowercaseString];

        BOOL const matches = [token isEqualToString:coding] || ([coding isEqualToString:@"gzip"] && [token isEqualToString:@"x-gzip"]);

        if (!matches && ![token isEqualToString:@"*"]) {
            continue;
        }

        double quality = 1.0;

        for (NSUInteger i = 1; i < parts.count; i++) {
            NSString *const parameter = [[parts[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] lowercaseString];

            if ([parameter hasPrefix:@"q="]) {
                quality = [[parameter substringFromIndex:2] doubleValue];
                if (!(quality >= 0.0 && quality <= 1.0)) {
                    quality = 0.0;
                }
            }
        }

        // An explicit coding beats a wildcard, regardless of their order in the field.
        if ([token isEqualToString:@"*"]) {
            wildcardQuality = MAX(wildcardQuality, quality);
        } else {
            return quality;
        }
    }

    return useWildcard && wildcardQuality >= 0.0 ? wildcardQuality : defaultQuality;
}

// Parse a "Content-Encoding" list (RFC 9110 §8.4). Returns NO when the coding cannot be
// undone, in which case the caller MUST refuse the request — storing still-ENCODED octets
// as the entity answers 201/204 with nothing to say the bytes on disk are not the bytes
// the client sent. "x-gzip" is decoded rather than refused: RFC 9110 §8.4.1 makes it
// equivalent to "gzip", so treating it as unknown trades a silent-corruption bug for an
// interop one. More than one coding is refused because only a single gzip member can be
// undone here.
static BOOL _ParseContentEncoding(NSString *header, BOOL *outGZip) {
    *outGZip = NO;

    if (header == nil) {
        return YES;
    }

    NSMutableArray<NSString *> *const codings = [[NSMutableArray alloc] init];

    for (NSString *coding in [header componentsSeparatedByString:@","]) {
        NSString *const token = [[coding stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] lowercaseString];

        if (token.length) {
            [codings addObject:token];
        }
    }

    if (codings.count == 0) {
        return YES;  // A present but empty value is no coding at all
    }

    if (codings.count > 1) {
        return NO;
    }

    NSString *const coding = codings.firstObject;

    if ([coding isEqualToString:@"gzip"] || [coding isEqualToString:@"x-gzip"]) {
        *outGZip = YES;
        return YES;
    }

    return [coding isEqualToString:@"identity"];
}

// Only hold the lock while updating counters. Never serialize writes to disk.
@implementation WSKUploadBudget {
    NSUInteger _limit;
    NSUInteger _usedBytes;
}

- (instancetype)initWithLimit:(NSUInteger)limit {
    if ((self = [super init])) {
        _limit = limit;
    }
    return self;
}

- (NSUInteger)usedBytes {
    @synchronized(self) {
        return _usedBytes;
    }
}

- (NSUInteger)remainingBytes {
    return _limit - self.usedBytes;
}

- (BOOL)_reserveBytes:(NSUInteger)bytes {
    @synchronized(self) {
        if (bytes > _limit - _usedBytes) {
            return NO;
        }
        _usedBytes += bytes;
        return YES;
    }
}

- (void)_releaseBytes:(NSUInteger)bytes {
    @synchronized(self) {
        WSK_DCHECK(bytes <= _usedBytes);
        _usedBytes -= bytes;
    }
}

@end

@implementation WSKRequest {
    NSUInteger _stagedFileBytes;
    BOOL _opened;
    double _gzipQuality;
    NSMutableArray<WSKBodyDecoder *> *_decoders;
    id<WSKBodyWriter> __unsafe_unretained _writer;
    NSMutableDictionary<NSString *, id> *_attributes;
}

- (instancetype)initWithMethod:(NSString *)method url:(NSURL *)url headers:(NSDictionary<NSString *, NSString *> *)headers path:(NSString *)path query:(NSDictionary<NSString *, NSString *> *)query {
    if ((self = [super init])) {
        _method = [method copy];
        _URL = url;
        _headers = headers;
        _path = [path copy];
        _query = query;

        _contentType = WSKNormalizeHeaderValue(_headers[@"Content-Type"]);
        NSString *const transferEncodingHeader = _headers[@"Transfer-Encoding"];

        if (transferEncodingHeader) {
            BOOL rejected = NO;
            _usesChunkedTransferEncoding = _ParseTransferEncoding(transferEncodingHeader, &rejected);

            if (rejected) {
                WSK_LOG_WARNING(@"Unsupported 'Transfer-Encoding' header '%@' for '%@' request on \"%@\"", transferEncodingHeader, _method, _URL);
                return nil;
            }
        }

        NSString *const lengthHeader = _headers[@"Content-Length"];

        if (lengthHeader) {
            NSUInteger length = 0;

            // Both a "Content-Length" and a chunked "Transfer-Encoding" is a framing
            // conflict the client controls entirely, so reject it — but without aborting in
            // debug, since it is remote input rather than an unreachable state.
            if (_usesChunkedTransferEncoding || !_ParseUnsignedHeaderValue(lengthHeader, &length)) {
                WSK_LOG_WARNING(@"Invalid 'Content-Length' header '%@' for '%@' request on \"%@\"", lengthHeader, _method, _URL);
                return nil;
            }

            _contentLength = length;

            if (_contentType == nil) {
                _contentType = kWSKDefaultMimeType;
            }
        } else if (_usesChunkedTransferEncoding) {
            if (_contentType == nil) {
                _contentType = kWSKDefaultMimeType;
            }

            _contentLength = NSUIntegerMax;
        } else {
            if (_contentType) {
                WSK_LOG_WARNING(@"Ignoring 'Content-Type' header for '%@' request on \"%@\"", _method, _URL);
                _contentType = nil;  // Content-Type without Content-Length or chunked-encoding doesn't make sense
            }

            _contentLength = NSUIntegerMax;
        }

        NSString *const modifiedHeader = _headers[@"If-Modified-Since"];

        if (modifiedHeader) {
            _ifModifiedSince = [WSKParseRFC822(modifiedHeader) copy];
        }

        _ifNoneMatch = _headers[@"If-None-Match"];
        _ifRange = [_method isEqualToString:@"GET"] ? _headers[@"If-Range"] : nil;

        _byteRange = NSMakeRange(NSUIntegerMax, 0);
        NSString *const rangeHeader = [_method isEqualToString:@"GET"] ? WSKNormalizeHeaderValue(_headers[@"Range"]) : nil;

        if (rangeHeader) {
            if ([rangeHeader hasPrefix:@"bytes="]) {
                NSArray *components = [[rangeHeader substringFromIndex:6] componentsSeparatedByString:@","];

                if (components.count == 1) {
                    components = [(NSString *)[components firstObject] componentsSeparatedByString:@"-"];

                    if (components.count == 2) {
                        // Both halves are parsed strictly, the same way Content-Length is,
                        // so the range served cannot differ from the one the header asked for.
                        NSString *const startString = components[0];
                        NSString *const endString = components[1];
                        NSUInteger startValue = 0;
                        NSUInteger endValue = 0;
                        BOOL const hasStart = _ParseUnsignedHeaderValue(startString, &startValue);
                        BOOL const hasEnd = _ParseUnsignedHeaderValue(endString, &endValue);

                        if (hasStart && hasEnd && (endValue >= startValue)) {  // The second 500 bytes: "500-999"
                            _byteRange.location = startValue;
                            _byteRange.length = endValue - startValue + 1;  // endValue < NSUIntegerMax, so this cannot overflow
                        } else if (hasStart && (endString.length == 0)) {   // The bytes after 9500 bytes: "9500-"
                            _byteRange.location = startValue;
                            _byteRange.length = NSUIntegerMax;
                        } else if (hasEnd && (startString.length == 0) && (endValue > 0)) {  // The final 500 bytes: "-500"
                            _byteRange.location = NSUIntegerMax;
                            _byteRange.length = endValue;
                        }
                    }
                }
            }

            if ((_byteRange.location == NSUIntegerMax) && (_byteRange.length == 0)) {  // Ignore "Range" header if syntactically invalid
                WSK_LOG_WARNING(@"Failed to parse 'Range' header \"%@\" for url: %@", rangeHeader, url);
            }
        }

        _gzipQuality = _CodingQuality(_headers[@"Accept-Encoding"], @"gzip", 0, YES);
        _acceptsGzipContentEncoding = _gzipQuality > 0;

        _decoders = [[NSMutableArray alloc] init];
        _attributes = [[NSMutableDictionary alloc] init];
    }

    return self;
}

- (BOOL)acceptsIdentityContentEncoding {
    return _CodingQuality(_headers[@"Accept-Encoding"], @"identity", 1, YES) > 0;
}

- (BOOL)prefersGzipContentEncoding {
    // Only an explicit preference for identity should defeat acceptable gzip.
    return _acceptsGzipContentEncoding && _gzipQuality >= _CodingQuality(_headers[@"Accept-Encoding"], @"identity", 0, NO);
}

// Decoded paths may contain line breaks even when the wire request line
// is well-formed. Only the logging surface should see this substitution.
- (NSString *)logPath {
    static NSCharacterSet *unsafe;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *const controls = [[NSCharacterSet controlCharacterSet] mutableCopy];
        [controls formUnionWithCharacterSet:[NSCharacterSet newlineCharacterSet]];
        unsafe = [controls copy];
    });
    return [_path rangeOfCharacterFromSet:unsafe].location == NSNotFound ? _path : [[_path componentsSeparatedByCharactersInSet:unsafe] componentsJoinedByString:@"?"];
}

- (BOOL)reserveUploadBytes:(NSUInteger)bytes {
    if (!_uploadBudget) {
        return YES;
    }
    if (![_uploadBudget _reserveBytes:bytes]) {
        return NO;
    }
    _stagedFileBytes += bytes;
    return YES;
}

- (void)dealloc {
    [_uploadBudget _releaseBytes:_stagedFileBytes];
}

- (BOOL)hasEncodedBody {
    return _decoders.count > 0;
}

- (NSUInteger)maximumBodyLength {
    return 0;
}

- (void)setVirtualHEAD:(BOOL)virtualHEAD {
    _virtualHEAD = virtualHEAD;
    if (virtualHEAD) {
        _byteRange = NSMakeRange(NSUIntegerMax, 0);
        _ifRange = nil;
    }
}

- (BOOL)hasBody {
    return _contentType ? YES : NO;
}

- (BOOL)hasByteRange {
    return WSKIsValidByteRange(_byteRange);
}

- (id)attributeForKey:(NSString *)key {
    return _attributes[key];
}

- (BOOL)open:(NSError **)error {
    return YES;
}

- (BOOL)writeData:(NSData *)data error:(NSError **)error {
    return YES;
}

- (BOOL)close:(NSError **)error {
    return YES;
}

- (BOOL)prepareForWriting {
    _writer = self;

    BOOL gzip = NO;

    if (!_ParseContentEncoding(self.headers[@"Content-Encoding"], &gzip)) {
        return NO;
    }

    if (gzip) {
        WSKGZipDecoder *const decoder = [[WSKGZipDecoder alloc] initWithRequest:self writer:_writer];
        [_decoders addObject:decoder];
        _writer = decoder;
    }

    return YES;
}

- (BOOL)performOpen:(NSError **)error {
    WSK_DCHECK(_contentType);
    WSK_DCHECK(_writer);

    if (_opened) {
        WSK_DNOT_REACHED();
        return NO;
    }

    _opened = YES;
    return [_writer open:error];
}

- (BOOL)performWriteData:(NSData *)data error:(NSError **)error {
    WSK_DCHECK(_opened);
    return [_writer writeData:data error:error];
}

- (BOOL)performClose:(NSError **)error {
    WSK_DCHECK(_opened);
    return [_writer close:error];
}

- (void)setAttribute:(id)attribute forKey:(NSString *)key {
    [_attributes setValue:attribute forKey:key];
}

- (NSString *)localAddressString {
    return WSKStringFromSockAddr(_localAddressData.bytes, YES);
}

- (NSString *)remoteAddressString {
    return WSKStringFromSockAddr(_remoteAddressData.bytes, YES);
}

- (NSString *)description {
    NSMutableString *const description = [NSMutableString stringWithFormat:@"%@ %@", _method, _path];

    for (NSString *argument in [[_query allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        [description appendFormat:@"\n  %@ = %@", argument, _query[argument]];
    }

    [description appendString:@"\n"];

    for (NSString *header in [[_headers allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        [description appendFormat:@"\n%@: %@", header, _headers[header]];
    }

    return description;
}

@end
