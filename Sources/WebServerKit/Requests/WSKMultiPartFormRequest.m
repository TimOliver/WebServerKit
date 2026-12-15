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

#import "WSKPrivate.h"

#define kMultiPartBufferSize (256 * 1024)

// A part whose Content-Type is "multipart/mixed" spawns a nested sub-parser that is
// fed synchronously (appendBytes: -> _parseDataAtEnd: -> sub-parser appendBytes: -> ...),
// so the parse recursion depth equals the client-chosen nesting depth. Cap it: a
// crafted body of thousands of nested multipart/mixed parts (each only tens of bytes,
// so they fit well within the in-memory buffer cap) would otherwise overflow the
// worker-thread stack and crash the process. Real forms never nest beyond one level.
#define kMultiPartMaxDepth 8

// Upper bound on how many parts a single body may contain. Each completed part costs
// either a retained NSData (an argument) or a temporary file (a file part), and both
// live until the request is deallocated, so an otherwise-legal body made of millions of
// tiny parts would exhaust memory or the temporary directory's inodes. Real forms send
// a handful.
#define kMultiPartMaxParts 1024

// Upper bound on a single part's header block. The strings parsed out of
// these headers are retained per part, so they need bounding just as the content does.
#define kMultiPartMaxHeadersLength (8 * 1024)

// The per-body limits are shared between a parser and every sub-parser it spawns: a
// nested "multipart/mixed" part appends into the same argument and file arrays as its
// parent, so a per-parser counter would let nesting multiply the real ceiling.
@interface WSKMIMEStreamBudget : NSObject {
  @public
    WSKUploadBudget *uploadBudget;
    NSUInteger maximumUploadSize;
    NSUInteger fileBytes;      // Total bytes staged across all file parts
    NSUInteger argumentBytes;  // Total bytes retained by argument parts so far
    NSUInteger partCount;      // Total completed parts (arguments and files) so far
}
@end

@implementation WSKMIMEStreamBudget
@end

typedef enum {
    kParserState_Undefined = 0,
    kParserState_Start,
    kParserState_Headers,
    kParserState_Content,
    kParserState_End
} ParserState;

@interface WSKMIMEStreamParser : NSObject
// Why the last -appendBytes:length: or -finish returned NO.
//
// A full temporary directory or an exhausted memory budget needs a different
// status from malformed input.
@property (nonatomic, readonly) WSKRequestBodyErrorCode failureCode;
@property (nonatomic, readonly, nullable) NSError *failureError;  // Set instead when an errno is the truth (a full disk)
// The feed interface: the request and enclosing parsers push body bytes through here.
- (BOOL)appendBytes:(const void *)bytes length:(NSUInteger)length;
- (BOOL)finish;
@end

static NSData *_newlineData = nil;
static NSData *_newlinesData = nil;

@implementation WSKMultiPart

- (instancetype)initWithControlName:(NSString *_Nonnull)name contentType:(NSString *_Nonnull)type {
    if ((self = [super init])) {
        _controlName = [name copy];
        _contentType = [type copy];
        _mimeType = (NSString *)WSKTruncateHeaderValue(_contentType);
    }

    return self;
}

@end

@implementation WSKMultiPartArgument {
    // Parsing ends before the request's fields are released, and an app can retain a
    // field after releasing the request. Charge each field for its own lifetime so
    // keeping one field does not pin the reservations for all of its siblings.
    WSKMemoryReservation *_reservation;
}

- (instancetype)initWithControlName:(NSString *_Nonnull)name contentType:(NSString *_Nonnull)type data:(NSData *_Nonnull)data reservation:(WSKMemoryReservation *_Nonnull)reservation {
    if ((self = [super initWithControlName:name contentType:type])) {
        _reservation = reservation;
        _data = data;

        if ([self.contentType hasPrefix:@"text/"]) {
            NSString *const charset = WSKExtractHeaderValueParameter(self.contentType, @"charset");
            _string = [[NSString alloc] initWithData:_data encoding:WSKStringEncodingFromCharset(charset)];
        }
    }

    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ | '%@' | %lu bytes>", [self class], self.mimeType, (unsigned long)_data.length];
}

@end

@implementation WSKMultiPartFile {
    // A handler can keep one file alive after releasing its request and siblings.
    WSKUploadBudget *_uploadBudget;
    NSUInteger _reservedBytes;
}

- (instancetype)initWithControlName:(NSString *_Nonnull)name contentType:(NSString *_Nonnull)type fileName:(NSString *_Nonnull)fileName temporaryPath:(NSString *_Nonnull)temporaryPath budget:(WSKUploadBudget *_Nullable)budget {
    if ((self = [super initWithControlName:name contentType:type])) {
        _fileName = [fileName copy];
        _temporaryPath = [temporaryPath copy];
        _uploadBudget = budget;
    }

    return self;
}

- (BOOL)_reserveBytes:(NSUInteger)length {
    if (!_uploadBudget) {
        return YES;
    }
    if (![_uploadBudget reserveBytes:length]) {
        return NO;
    }
    _reservedBytes += length;
    return YES;
}

- (void)dealloc {
    unlink([_temporaryPath fileSystemRepresentation]);
    [_uploadBudget releaseBytes:_reservedBytes];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ | '%@' | '%@>'", [self class], self.mimeType, _fileName];
}

@end

@implementation WSKMIMEStreamParser {
    NSData *_boundary;
    NSString *_defaultcontrolName;
    ParserState _state;
    NSMutableData *_data;
    // Where the next search of _data starts. Every search used to start at zero, so a value
    // arriving a few bytes at a time — or a preamble, or a part header that never ends — was
    // rescanned in full on every append: quadratic in its length, from any client. Only the
    // bytes that could still begin the token being looked for need re-examining. Reset to zero
    // whenever bytes are dropped from the front of the buffer.
    NSUInteger _scanOffset;
    NSUInteger _paddingLength;  // Already checked on an incomplete delimiter line
    NSMutableArray<WSKMultiPartArgument *> *_arguments;
    NSMutableArray<WSKMultiPartFile *> *_files;

    NSString *_controlName;
    NSString *_fileName;
    NSString *_contentType;
    WSKMultiPartFile *_currentFile;
    int _tmpFile;
    WSKMIMEStreamParser *_subParser;
    NSUInteger _depth;                          // Nesting level; 0 for the top-level parser, +1 per multipart/mixed
    WSKMIMEStreamBudget *_budget;               // Shared with every sub-parser
    WSKMemoryReservation *_workingReservation;  // This parser's own working buffer
    WSKRequestBodyErrorCode _failureCode;
    NSError *_failureError;
}

// A sub-parser's failure is the whole body's failure, so the reason has to travel up with it.
- (WSKRequestBodyErrorCode)failureCode {
    if (_subParser && (_subParser.failureCode != kWSKRequestBodyError_Malformed)) {
        return _subParser.failureCode;
    }

    return _failureCode ? _failureCode : kWSKRequestBodyError_Malformed;
}

- (NSError *)failureError {
    return _failureError ? _failureError : _subParser.failureError;
}

+ (void)initialize {
    if (_newlineData == nil) {
        _newlineData = [[NSData alloc] initWithBytes:"\r\n" length:2];
        WSK_DCHECK(_newlineData);
    }

    if (_newlinesData == nil) {
        _newlinesData = [[NSData alloc] initWithBytes:"\r\n\r\n" length:4];
        WSK_DCHECK(_newlinesData);
    }
}

- (instancetype)initWithBoundary:(NSString *_Nonnull)boundary defaultControlName:(NSString *_Nullable)name arguments:(NSMutableArray<WSKMultiPartArgument *> *_Nonnull)arguments files:(NSMutableArray<WSKMultiPartFile *> *_Nonnull)files depth:(NSUInteger)depth budget:(WSKMIMEStreamBudget *_Nonnull)budget {
    // [super init] and the fd sentinel are established BEFORE any failure return. Under ARC a
    // nil-returning initializer still deallocates its receiver, so -dealloc runs — and on a
    // zeroed object `_tmpFile` is 0, making its `close(_tmpFile)` a close(0) of a descriptor
    // this object never owned, tearing down whatever live connection was recycled onto it.
    if (!(self = [super init])) {
        return nil;
    }

    _tmpFile = -1;  // fd 0 is legal, so -1 (not 0) is the "no temporary file" sentinel

    // Keep the delimiter search bounded (RFC 2046 §5.1.1). Including the
    // leading CRLF makes a token embedded in a line ordinary payload.
    BOOL const valid = boundary.length && (boundary.length <= 70) && ([boundary rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]].location == NSNotFound);
    NSData *const data = valid ? [[NSString stringWithFormat:@"\r\n--%@", boundary] dataUsingEncoding:NSASCIIStringEncoding] : nil;

    if (!data) {
        // A missing or non-ASCII "boundary" parameter is ordinary malformed client input
        // (the caller passes the value straight from the Content-Type header), so reject
        // it rather than abort in debug.
        WSK_LOG_ERROR(@"Missing or invalid 'boundary' parameter for 'multipart/form-data'");
        return nil;
    }

    // Refuse to nest deeper than the cap: returning nil here surfaces as a parse
    // failure at the sub-parser creation site, so a malicious deeply-nested
    // multipart/mixed body is rejected before it can overflow the stack.
    if (depth > kMultiPartMaxDepth) {
        WSK_LOG_ERROR(@"Rejecting 'multipart/mixed' nested deeper than %i levels", (int)kMultiPartMaxDepth);
        return nil;
    }

    _boundary = data;
    _defaultcontrolName = name;
    _arguments = arguments;
    _files = files;
    _data = [[NSMutableData alloc] initWithCapacity:kMultiPartBufferSize];
    [_data appendData:_newlineData];  // The first delimiter can also start at byte zero.
    _state = kParserState_Start;
    _depth = depth;
    _budget = budget;
    _workingReservation = [[WSKMemoryReservation alloc] init];

    return self;
}

- (void)dealloc {
    if (_tmpFile >= 0) {
        close(_tmpFile);
    }
}

// _scanOffset is the first byte that might still start a delimiter. Bytes
// before it can be streamed now, even if a candidate straddles two writes.
// A closing "--" at the end of a write is ambiguous until EOF or CRLF.
- (NSRange)_nextBoundaryAtEnd:(BOOL)atEnd closing:(BOOL *)closing {
    const uint8_t *const bytes = _data.bytes;
    NSUInteger const length = _data.length;

    while (1) {
        NSRange const range = [_data rangeOfData:_boundary options:0 range:NSMakeRange(_scanOffset, length - _scanOffset)];

        if (range.location == NSNotFound) {
            _scanOffset = MAX(_scanOffset, length - MIN(length, _boundary.length - 1));
            break;
        }

        _scanOffset = range.location;
        NSUInteger cursor = NSMaxRange(range);

        if ((cursor == length) || ((bytes[cursor] == '-') && (length - cursor == 1))) {
            break;
        }

        *closing = (bytes[cursor] == '-') && (bytes[cursor + 1] == '-');

        if (*closing) {
            cursor += 2;
        }

        // Transport padding can span writes. Resume after the bytes already
        // checked so even a long run of spaces is scanned once.
        NSUInteger const paddingStart = cursor;
        cursor += _paddingLength;

        while ((cursor < length) && ((bytes[cursor] == ' ') || (bytes[cursor] == '\t'))) {
            cursor++;
        }

        if ((cursor == length) || ((bytes[cursor] == '\r') && (length - cursor == 1))) {
            if (atEnd && *closing && (cursor == length)) {
                return NSMakeRange(range.location, cursor - range.location);
            }

            _paddingLength = cursor - paddingStart;
            break;
        }

        _paddingLength = 0;

        if ((bytes[cursor] == '\r') && (bytes[cursor + 1] == '\n')) {
            return NSMakeRange(range.location, cursor + 2 - range.location);
        }

        // There is no other CRLF inside the token. Its invalid suffix
        // belongs to the body and may itself start the next delimiter.
        _scanOffset = NSMaxRange(range);
    }

    return NSMakeRange(NSNotFound, 0);
}

- (BOOL)_writeFileBytes:(const void *)bytes length:(NSUInteger)length {
    // Charge both streamed chunks and the final bytes of every file to
    // the same request, including files inside multipart/mixed parts.
    if (_budget->maximumUploadSize && (length > _budget->maximumUploadSize - _budget->fileBytes)) {
        _failureCode = kWSKRequestBodyError_TooLarge;
        return NO;
    }
    if (![_currentFile _reserveBytes:length]) {
        _failureCode = kWSKRequestBodyError_ServerAtCapacity;
        return NO;
    }

    const uint8_t *cursor = bytes;

    while (length) {
        ssize_t const result = write(_tmpFile, cursor, length);

        if (result <= 0) {
            int const writeErrno = (result < 0) ? errno : EIO;

            if (writeErrno == EINTR) {
                continue;
            }

            WSK_LOG_ERROR(@"Failed writing part of 'multipart/form-data' to disk: %s (%i)", strerror(writeErrno), writeErrno);
            _failureError = WSKMakePosixError(writeErrno);
            return NO;
        }

        _budget->fileBytes += (NSUInteger)result;
        cursor += result;
        length -= (NSUInteger)result;
    }

    return YES;
}

- (BOOL)_finishPartWithLength:(NSUInteger)dataLength {
    if (!_controlName) {
        return NO;
    }

    if (_subParser) {
        if (![_subParser appendBytes:_data.bytes length:dataLength] || ![_subParser finish]) {
            return NO;  // Keep the child alive to propagate its failure code or errno.
        }

        _subParser = nil;
        return YES;
    }

    if (_currentFile) {
        if (![self _writeFileBytes:_data.bytes length:dataLength]) {
            return NO;  // -dealloc closes and unlinks the incomplete file.
        }

        int const file = _tmpFile;
        _tmpFile = -1;

        if (close(file) != 0) {
            _failureError = WSKMakePosixError(errno);
            return NO;
        }

        [_files addObject:_currentFile];
        _currentFile = nil;
    } else {
        if (_budget->argumentBytes + dataLength > WSKMaxInMemoryBodyLength()) {
            WSK_LOG_ERROR(@"Multipart form arguments retained in memory exceed the %lu byte limit", (unsigned long)WSKMaxInMemoryBodyLength());
            _failureCode = kWSKRequestBodyError_TooLarge;
            return NO;
        }

        // Both the working buffer and copied field exist during the copy.
        // The field keeps its reservation after parser teardown.
        WSKMemoryReservation *const reservation = [[WSKMemoryReservation alloc] init];

        if (![reservation reserveBytes:dataLength]) {
            WSK_LOG_ERROR(@"Refusing multipart argument: the server is already holding its %lu byte in-memory limit across all connections", (unsigned long)kWSKMaxTotalInMemoryLength);
            _failureCode = kWSKRequestBodyError_ServerAtCapacity;
            return NO;
        }

        _budget->argumentBytes += dataLength;
        NSData *const data = [_data subdataWithRange:NSMakeRange(0, dataLength)];
        [_arguments addObject:[[WSKMultiPartArgument alloc] initWithControlName:_controlName contentType:_contentType data:data reservation:reservation]];
    }

    _budget->partCount++;
    return YES;
}

// http://www.w3.org/TR/html401/interact/forms.html#h-17.13.4.2
- (BOOL)_parseDataAtEnd:(BOOL)atEnd {
    // Iterate over the parts rather than recursing once per part: a body made of
    // many tiny parts delivered in a single read would otherwise recurse thousands
    // of frames deep and overflow the worker-thread stack.
    while (1) {
        if (_scanOffset > _data.length) {
            _scanOffset = 0;
        }

        if (_state == kParserState_Headers) {
            NSRange const range = [_data rangeOfData:_newlinesData options:0 range:NSMakeRange(_scanOffset, _data.length - _scanOffset)];

            if (range.location != NSNotFound) {
                // Bound the part's header block. The budget below charges only part *content*,
                // but the control name, file name and content type parsed out of these headers
                // are retained for the life of the request too — so without this a body of parts
                // each carrying a multi-megabyte name=".…" grows memory without limit while the
                // budget still reads zero. Real part headers are a few hundred bytes.
                if (range.location > kMultiPartMaxHeadersLength) {
                    WSK_LOG_ERROR(@"Headers of a part of 'multipart/form-data' exceed the %i byte limit", (int)kMultiPartMaxHeadersLength);
                    _failureCode = kWSKRequestBodyError_TooLarge;
                    return NO;
                }

                _controlName = nil;
                _fileName = nil;
                _contentType = nil;
                _currentFile = nil;
                _subParser = nil;
                NSString *const headers = [[NSString alloc] initWithData:[_data subdataWithRange:NSMakeRange(0, range.location)] encoding:NSUTF8StringEncoding];

                if (headers) {
                    // Literal split/search: the string forms honour composed sequences, so a
                    // combining mark after a "\r\n" or ":" hides it (see WSKPathComponentsSeparatedBySlash).
                    NSCharacterSet *const crlf = [NSCharacterSet characterSetWithCharactersInString:@"\r\n"];

                    for (NSString *header in [headers componentsSeparatedByCharactersInSet:crlf]) {
                        NSRange const subRange = [header rangeOfString:@":" options:NSLiteralSearch];

                        if (subRange.location != NSNotFound) {
                            NSString *const name = [header substringToIndex:subRange.location];
                            NSString *const value = [[header substringFromIndex:(subRange.location + subRange.length)] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];

                            if ([name caseInsensitiveCompare:@"Content-Type"] == NSOrderedSame) {
                                _contentType = WSKNormalizeHeaderValue(value);
                            } else if ([name caseInsensitiveCompare:@"Content-Disposition"] == NSOrderedSame) {
                                NSString *const contentDisposition = WSKNormalizeHeaderValue(value);

                                if ([WSKTruncateHeaderValue(contentDisposition) isEqualToString:@"form-data"]) {
                                    _controlName = WSKExtractHeaderValueParameter(contentDisposition, @"name");
                                    _fileName = WSKExtractHeaderValueParameter(contentDisposition, @"filename");
                                } else if ([WSKTruncateHeaderValue(contentDisposition) isEqualToString:@"file"]) {
                                    _controlName = _defaultcontrolName;
                                    _fileName = WSKExtractHeaderValueParameter(contentDisposition, @"filename");
                                }
                            }
                        }  // A header line without a colon is malformed client input: skip it
                    }

                    if (_contentType == nil) {
                        _contentType = @"text/plain";
                    }
                } else {
                    // Part headers that are not valid UTF-8 are ordinary malformed input, not an
                    // unreachable state; leaving _controlName nil fails the parse just below.
                    WSK_LOG_ERROR(@"Failed decoding headers in part of 'multipart/form-data'");
                }

                if (_controlName) {
                    if ([WSKTruncateHeaderValue(_contentType) isEqualToString:@"multipart/mixed"]) {
                        NSString *const boundary = WSKExtractHeaderValueParameter(_contentType, @"boundary");
                        _subParser = [[WSKMIMEStreamParser alloc] initWithBoundary:boundary defaultControlName:_controlName arguments:_arguments files:_files depth:(_depth + 1) budget:_budget];

                        if (_subParser == nil) {
                            // A nil sub-parser is now an expected rejection (nesting past the
                            // depth cap, or a missing/invalid child boundary), not an
                            // unreachable state — so fail the parse rather than WSK_DNOT_REACHED
                            // (which aborts in debug builds).
                            return NO;
                        }
                    } else if (_fileName) {
                        NSString *const path = WSKOwnedTemporaryPath(NSTemporaryDirectory(), @"body");
                        _tmpFile = open([path fileSystemRepresentation], O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR);

                        if (_tmpFile >= 0) {
                            _currentFile = [[WSKMultiPartFile alloc] initWithControlName:_controlName contentType:_contentType fileName:_fileName temporaryPath:path budget:_budget->uploadBudget];
                        } else {
                            int const openErrno = errno;  // Logging can change the thread's errno.
                            // A full or unwritable temporary directory is an environment condition
                            // rather than an unreachable state.
                            WSK_LOG_ERROR(@"Failed creating temporary file for part of 'multipart/form-data': %s (%i)", strerror(openErrno), openErrno);
                            // The environment, not the client. Carrying the errno is what lets a full
                            // volume reach WSKServerErrorStatusCodeForError's 507 rather than being
                            // reported as malformed input the client must never send again.
                            _failureError = WSKMakePosixError(openErrno);
                            return NO;
                        }
                    }
                } else {
                    // A part with no usable Content-Disposition "name" parameter — malformed
                    // client input, so fail the parse rather than abort in debug.
                    WSK_LOG_ERROR(@"Missing control name in part of 'multipart/form-data'");
                    return NO;
                }

                [_data replaceBytesInRange:NSMakeRange(0, range.location + range.length) withBytes:NULL length:0];
                _scanOffset = 0;
                _state = kParserState_Content;
            } else {
                // Apply the cap even without a blank line. The last three
                // bytes might still belong to a split CRLFCRLF terminator.
                if (_data.length > kMultiPartMaxHeadersLength + _newlinesData.length - 1) {
                    WSK_LOG_ERROR(@"Headers of a part of 'multipart/form-data' exceed the %i byte limit", (int)kMultiPartMaxHeadersLength);
                    _failureCode = kWSKRequestBodyError_TooLarge;
                    return NO;
                }

                _scanOffset = (_data.length > 3) ? (_data.length - 3) : 0;  // Only the last three bytes can still begin the four-byte terminator
            }
        }

        if ((_state == kParserState_Start) || (_state == kParserState_Content)) {
            BOOL closing = NO;
            NSRange const range = [self _nextBoundaryAtEnd:atEnd closing:&closing];

            if (range.location != NSNotFound) {
                if ((_state == kParserState_Content) && ![self _finishPartWithLength:range.location]) {
                    return NO;
                }

                if (closing) {
                    _state = kParserState_End;
                    _data.length = 0;  // Discard any epilogue.
                    return YES;
                }

                // A non-closing delimiter promises another part. Refuse it
                // before opening or streaming a file that cannot be accepted.
                if (_budget->partCount >= kMultiPartMaxParts) {
                    WSK_LOG_ERROR(@"'multipart/form-data' body exceeds the %i part limit", (int)kMultiPartMaxParts);
                    _failureCode = kWSKRequestBodyError_TooLarge;
                    return NO;
                }

                [_data replaceBytesInRange:NSMakeRange(0, NSMaxRange(range)) withBytes:NULL length:0];
                _scanOffset = 0;
                _state = kParserState_Headers;
                continue;
            }

            // Only a field must stay in memory. Drain confirmed bytes of
            // file parts, nested bodies and the ignored preamble.
            if (_scanOffset && (_subParser || _currentFile || (_state == kParserState_Start))) {
                if (_subParser && ![_subParser appendBytes:_data.bytes length:_scanOffset]) {
                    return NO;
                }

                if (_currentFile && ![self _writeFileBytes:_data.bytes length:_scanOffset]) {
                    return NO;
                }

                [_data replaceBytesInRange:NSMakeRange(0, _scanOffset) withBytes:NULL length:0];
                _scanOffset = 0;
            }
        }
        break;  // No further complete part was found in this pass: wait for more data.
    }

    return YES;
}

- (BOOL)appendBytes:(const void *)bytes length:(NSUInteger)length {
    // Feed bounded slices so a large socket read can drain to disk without
    // being mistaken for a large retained field.
    const unsigned char *cursor = (const unsigned char *)bytes;
    NSUInteger remaining = length;

    while (remaining && (_state != kParserState_End)) {
        NSUInteger const slice = MIN(remaining, (NSUInteger)kMultiPartBufferSize);

        if (_data.length + slice > WSKMaxInMemoryBodyLength()) {
            WSK_LOG_ERROR(@"Multipart form data buffered in memory exceeds the %lu byte limit", (unsigned long)WSKMaxInMemoryBodyLength());
            _failureCode = kWSKRequestBodyError_TooLarge;
            return NO;
        }

        if (![_workingReservation reserveBytes:(_data.length + slice)]) {
            WSK_LOG_ERROR(@"Refusing multipart data: the server is already holding its %lu byte in-memory limit across all connections", (unsigned long)kWSKMaxTotalInMemoryLength);
            _failureCode = kWSKRequestBodyError_ServerAtCapacity;
            return NO;
        }

        [_data appendBytes:cursor length:slice];
        BOOL const success = [self _parseDataAtEnd:NO];
        // Return the reservation for the bytes just drained.
        [_workingReservation reserveBytes:_data.length];

        if (!success) {
            return NO;
        }

        cursor += slice;
        remaining -= slice;
    }

    return YES;
}

- (BOOL)finish {
    return (_state == kParserState_End) || ([self _parseDataAtEnd:YES] && (_state == kParserState_End));
}

@end

@interface WSKMultiPartFormRequest ()
@property (nonatomic) NSMutableArray<WSKMultiPartArgument *> *arguments;
@property (nonatomic) NSMutableArray<WSKMultiPartFile *> *files;
@end

@implementation WSKMultiPartFormRequest {
    WSKMIMEStreamParser *_parser;
    BOOL _writeFailed;
}

+ (NSString *)mimeType {
    return @"multipart/form-data";
}

- (instancetype)initWithMethod:(NSString *)method url:(NSURL *)url headers:(NSDictionary<NSString *, NSString *> *)headers path:(NSString *)path query:(NSDictionary<NSString *, NSString *> *)query {
    if ((self = [super initWithMethod:method url:url headers:headers path:path query:query])) {
        _arguments = [[NSMutableArray alloc] init];
        _files = [[NSMutableArray alloc] init];
    }

    return self;
}

// Preserve distinctions between malformed input, resource limits and I/O errors.
- (NSError *)_errorForParserFailure:(NSString *)description {
    if (_parser == nil) {
        // No parser to ask: either the boundary parameter was missing or unusable, or the body
        // ended mid-part. Both are the client's data. Stated explicitly because messaging a nil
        // parser would return a ZEROED code that matches no case and silently degrade to 500.
        return [NSError errorWithDomain:kWSKErrorDomain code:kWSKRequestBodyError_Malformed userInfo:@{NSLocalizedDescriptionKey: description}];
    }

    NSError *const underlying = _parser.failureError;

    if (underlying) {
        return underlying;  // An errno is the truth; WSKServerErrorStatusCodeForError maps a full volume to 507.
    }

    return [NSError errorWithDomain:kWSKErrorDomain code:_parser.failureCode userInfo:@{NSLocalizedDescriptionKey: description}];
}

- (BOOL)open:(NSError **)error {
    NSString *const boundary = WSKExtractHeaderValueParameter(self.contentType, @"boundary");

    WSKMIMEStreamBudget *const budget = [[WSKMIMEStreamBudget alloc] init];
    budget->uploadBudget = self.uploadBudget;
    budget->maximumUploadSize = self.effectiveUploadLimit;
    _parser = [[WSKMIMEStreamParser alloc] initWithBoundary:boundary defaultControlName:nil arguments:_arguments files:_files depth:0 budget:budget];

    if (_parser == nil) {
        if (error) {
            *error = [self _errorForParserFailure:@"Failed starting to parse multipart form data"];
        }

        return NO;
    }

    return YES;
}

- (BOOL)writeData:(NSData *)data error:(NSError **)error {
    if (_writeFailed || ![_parser appendBytes:data.bytes length:data.length]) {
        _writeFailed = YES;

        if (error) {
            *error = [self _errorForParserFailure:@"Failed continuing to parse multipart form data"];
        }

        return NO;
    }

    return YES;
}

- (BOOL)close:(NSError **)error {
    BOOL const atEnd = !_writeFailed && [_parser finish];

    if (!atEnd) {
        // Built BEFORE _parser is released: it is the only thing that knows why. Releasing first
        // left the helper messaging nil and reporting every truncated body as generically
        // malformed, losing a disk-full or capacity reason recorded during the parse.
        NSError *const failure = [self _errorForParserFailure:@"Failed finishing to parse multipart form data"];
        _parser = nil;

        if (error) {
            *error = failure;
        }

        return NO;
    }

    _parser = nil;

    return YES;
}

- (WSKMultiPartArgument *)firstArgumentForControlName:(NSString *)name {
    for (WSKMultiPartArgument *argument in _arguments) {
        if ([argument.controlName isEqualToString:name]) {
            return argument;
        }
    }

    return nil;
}

- (WSKMultiPartFile *)firstFileForControlName:(NSString *)name {
    for (WSKMultiPartFile *file in _files) {
        if ([file.controlName isEqualToString:name]) {
            return file;
        }
    }

    return nil;
}

- (NSString *)description {
    NSMutableString *const description = [NSMutableString stringWithString:[super description]];

    if (_arguments.count) {
        [description appendString:@"\n"];

        for (WSKMultiPartArgument *argument in _arguments) {
            [description appendFormat:@"\n%@ (%@)\n", argument.controlName, argument.contentType];
            [description appendString:WSKDescribeData(argument.data, argument.contentType)];
        }
    }

    if (_files.count) {
        [description appendString:@"\n"];

        for (WSKMultiPartFile *file in _files) {
            [description appendFormat:@"\n%@ (%@): %@\n{%@}", file.controlName, file.contentType, file.fileName, file.temporaryPath];
        }
    }

    return description;
}

@end
