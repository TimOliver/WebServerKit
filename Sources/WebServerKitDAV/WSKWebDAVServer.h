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

#if __has_include(<WebServerKit/WSKWebServer.h>)
#import <WebServerKit/WSKWebServer.h>
#else
#import "WSKWebServer.h"
#endif

NS_ASSUME_NONNULL_BEGIN

@class WSKWebDAVServer;

/**
 *  Delegate methods for WSKWebDAVServer.
 *
 *  @warning These methods are always called on the main thread in a serialized way.
 */
@protocol WSKWebDAVServerDelegate <WSKDelegate>
@optional

/**
 *  Called after the server finishes sending a file body. Each successful GET
 *  counts once, including a partial download (206). HEAD and aborted transfers
 *  do not trigger this callback.
 */
- (void)davServer:(WSKWebDAVServer *)server didDownloadFileAtPath:(NSString *)path;

/**
 *  This method is called whenever a file has been uploaded.
 */
- (void)davServer:(WSKWebDAVServer *)server didUploadFileAtPath:(NSString *)path;

/**
 *  This method is called whenever a file or directory has been moved.
 */
- (void)davServer:(WSKWebDAVServer *)server didMoveItemFromPath:(NSString *)fromPath toPath:(NSString *)toPath;

/**
 *  This method is called whenever a file or directory has been copied.
 */
- (void)davServer:(WSKWebDAVServer *)server didCopyItemFromPath:(NSString *)fromPath toPath:(NSString *)toPath;

/**
 *  This method is called whenever a file or directory has been deleted.
 */
- (void)davServer:(WSKWebDAVServer *)server didDeleteItemAtPath:(NSString *)path;

/**
 *  This method is called whenever a directory has been created.
 */
- (void)davServer:(WSKWebDAVServer *)server didCreateDirectoryAtPath:(NSString *)path;

@end

/**
 *  WSKWebDAVServer provides WebDAV class 1 operations and advertises partial
 *  class 2 support to macOS Finder. Finder can acquire, refresh and release
 *  exclusive Depth: 0 write locks on existing resources. A server instance
 *  holds up to 256 locks in memory, each for up to 600 seconds per grant.
 *  All DAV clients must submit the matching token in the If header to change
 *  locked resources, including children removed by a collection operation.
 *  These locks coordinate writes through this instance only. Other servers
 *  and direct filesystem changes are outside their scope.
 *
 *  PROPFIND accepts Depth: 0 or 1. A Depth: 1 listing returns 507 if it
 *  exceeds 32,768 directory entries or 8 MiB of XML. A Depth: 0 request
 *  reads only the target. XML request bodies are limited to 256 KiB after
 *  decoding. PROPPATCH stores up to 64 KiB of serialized properties per item.
 *
 *  Absolute COPY and MOVE destinations must match the request origin or an
 *  alias in WSKOption_AllowedOrigins. MOVE requires an explicit Overwrite: T
 *  to replace an existing item. COPY permits replacement by default.
 *  Neither method can overwrite an ancestor of the source. MOVE requires
 *  a single filesystem. Replacing a nonempty collection requires filesystem
 *  support for an atomic exchange.
 *
 *  See the README.md file for more information about the features of WSKWebDAVServer.
 */
@interface WSKWebDAVServer : WSKWebServer

/**
 *  Returns the upload directory as specified when the server was initialized.
 */
@property (nonatomic, readonly) NSString *uploadDirectory;

/**
 *  Sets the delegate for the server.
 */
@property (nonatomic, weak, nullable) id<WSKWebDAVServerDelegate> delegate;

/**
 *  Sets which files are allowed to be operated on depending on their extension.
 *
 *  The default value is nil i.e. all file extensions are allowed.
 */
@property (atomic, copy, nullable) NSArray<NSString *> *allowedFileExtensions;

/**
 *  Sets if files and directories whose name start with a period are allowed to
 *  be operated on.
 *
 *  The default value is NO.
 */
@property (nonatomic) BOOL allowHiddenItems;

/**
 *  This method is the designated initializer for the class.
 */
- (instancetype)initWithUploadDirectory:(NSString *)path NS_DESIGNATED_INITIALIZER;

/**
 *  A WebDAV server without an upload directory has nothing to serve; use
 *  -initWithUploadDirectory:.
 */
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

@end

/**
 *  Hooks to customize the behavior of WSKWebDAVServer.
 *
 *  @warning These methods can be called on any GCD thread.
 */
@interface WSKWebDAVServer (Subclassing)

/**
 *  This method is called to check if a file upload is allowed to complete.
 *  The uploaded file is available for inspection at "tempPath".
 *
 *  The default implementation returns YES.
 */
- (BOOL)shouldUploadFileAtPath:(NSString *)path withTemporaryFile:(NSString *)tempPath;

/**
 *  This method is called to check if a file or directory is allowed to be moved.
 *
 *  The default implementation returns YES.
 */
- (BOOL)shouldMoveItemFromPath:(NSString *)fromPath toPath:(NSString *)toPath;

/**
 *  This method is called to check if a file or directory is allowed to be copied.
 *
 *  The default implementation returns YES.
 */
- (BOOL)shouldCopyItemFromPath:(NSString *)fromPath toPath:(NSString *)toPath;

/**
 *  This method is called to check if a file or directory is allowed to be deleted.
 *
 *  The default implementation returns YES.
 */
- (BOOL)shouldDeleteItemAtPath:(NSString *)path;

/**
 *  This method is called to check if a directory is allowed to be created.
 *
 *  The default implementation returns YES.
 */
- (BOOL)shouldCreateDirectoryAtPath:(NSString *)path;

@end

NS_ASSUME_NONNULL_END
