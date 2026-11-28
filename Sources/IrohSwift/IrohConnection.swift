import Foundation
import IrohSwiftFFI

/// A reusable QUIC connection to one remote node on the iroh-blobs ALPN.
///
/// Open one with `IrohNode.connect(toNode:relayUrl:directAddrs:options:)` and
/// issue any number of sequential or concurrent verified ranged reads
/// (`fetchRange(...)`) or whole-blob file downloads (`fetch(hash:to:...)`)
/// without repeating hostname resolution or the QUIC handshake.
///
/// Every request opens its own QUIC bidirectional stream and verifies every
/// received chunk (and the blob's total size) against the blob's BLAKE3 hash
/// (bao-tree) as it arrives. Per-stream errors (such as `IrohError.notFound`,
/// `IrohError.timeout`, `IrohError.sizeLimitExceeded`, or `CancellationError`)
/// leave the connection open and reusable.
///
/// Connection reuse caveats:
/// - An idle QUIC connection can be closed by the peer or QUIC idle timeout;
///   callers pooling connections should check `isClosed` (or handle
///   `IrohError.connectionClosed`) and reconnect when needed.
/// - Opening more concurrent streams than the peer's QUIC stream concurrency
///   limit queues in stream open, and that wait counts against each request's
///   `timeout`.
///
/// Call `close()` when finished to close the QUIC connection promptly; any
/// connection still open when deallocated is closed automatically.
public final class IrohConnection: Sendable {
    /// The QUIC-authenticated remote endpoint ID (64 lowercase hex characters).
    public let remoteNodeId: String

    private let handle: ConnectionHandleBox

    init(node: IrohNode, pointer: UnsafeMutablePointer<IrohConnectionHandle>) {
        self.remoteNodeId = takeFFIString(iroh_connection_remote_id(pointer))
        self.handle = ConnectionHandleBox(node: node, pointer: pointer)
    }

    /// Whether this connection is closed locally, by the remote peer / QUIC
    /// idle timeout, or because the owning `IrohNode` was closed.
    public var isClosed: Bool {
        iroh_connection_is_closed(handle.pointer)
    }

    /// Proactively close the QUIC connection and abort any in-flight requests
    /// on it with `IrohError.connectionClosed`.
    ///
    /// Thread-safe and idempotent. Safe to call from `defer`.
    public func close() {
        iroh_connection_close(handle.pointer)
    }

    /// Fetch a verified byte range `[offset, offset + length)` of raw blob `hash`
    /// over this QUIC connection.
    ///
    /// Sends a ranged `GetRequest` on a fresh QUIC stream and verifies every
    /// received chunk group against `hash` (BLAKE3 / bao-tree) before returning
    /// the exact requested slice alongside the verified total `blobSize`. Nothing
    /// is added to the local blob store.
    ///
    /// Range edge cases:
    /// - `length == 0`: verifies the blob's existence and returns empty `data`
    ///   with the cryptographically verified `blobSize`.
    /// - `offset >= blobSize`: returns empty `data` with the verified `blobSize`.
    /// - `offset + length > blobSize`: clamps the end to `blobSize` and returns
    ///   `[offset, blobSize)` with `blobSize`.
    /// - `offset + length` overflowing `UInt64`: throws `IrohError.fetchFailed`.
    ///
    /// Cancelling the calling task or hitting `timeout` aborts only this stream
    /// and leaves the connection open for subsequent requests.
    ///
    /// - Parameters:
    ///   - hash: The blob's BLAKE3 hash, 64 hex characters.
    ///   - offset: Starting byte offset in the blob.
    ///   - length: Maximum number of bytes to read.
    ///   - maxBlobSize: Optional cap on the total announced blob size in bytes,
    ///     checked at the 8-byte size header before any content chunks are read
    ///     (matching `fetch`'s `maxSize` check). Defaults to `UInt64.max`.
    ///   - maxSize: Optional additional cap on the returned slice length in bytes.
    ///     Defaults to `UInt64.max` (bounded by `length`).
    ///   - timeout: Optional timeout for this single range request. `nil` means no timeout.
    ///   - progress: Called with cumulative `(downloaded, total)` bytes within the
    ///     requested slice. Runs on a background thread and must return quickly.
    /// - Returns: Verified bytes for the requested slice and total blob size.
    /// - Throws: `IrohError.notFound` if the remote does not have the blob,
    ///           `IrohError.sizeLimitExceeded(size)` if the announced blob size
    ///             exceeds `maxBlobSize` or the effective slice exceeds `maxSize`,
    ///           `IrohError.timeout` if `timeout` elapses,
    ///           `IrohError.connectionClosed` if this connection is or gets closed,
    ///           `IrohError.nodeClosed` if the owning node is or gets closed,
    ///           `CancellationError` if the task was cancelled,
    ///           `IrohError.fetchFailed` for invalid arguments, verification, or I/O errors.
    public func fetchRange(
        hash: String,
        offset: UInt64,
        length: UInt64,
        maxBlobSize: UInt64 = .max,
        maxSize: UInt64 = .max,
        timeout: Duration? = nil,
        progress: (@Sendable (_ downloaded: UInt64, _ total: UInt64) -> Void)? = nil
    ) async throws -> BlobRange {
        try Task.checkCancellation()
        let options = OperationOptions(timeout: timeout)
        if options.isImmediatelyExpired {
            throw IrohError.timeout
        }

        let token = CancelTokenBox()
        let handle = self.handle
        let timeoutMs = options.timeoutMs

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<BlobRange, Error>) in
                let context = FetchRangeContext(continuation: continuation, progress: progress)
                let userdata = Unmanaged.passRetained(context).toOpaque()

                let onProgress: (@convention(c) (UnsafeMutableRawPointer?, UInt64, UInt64) -> Void)?
                if progress != nil {
                    onProgress = { userdata, downloaded, total in
                        let context = Unmanaged<FetchRangeContext>
                            .fromOpaque(userdata!)
                            .takeUnretainedValue()
                        context.progress?(downloaded, total)
                    }
                } else {
                    onProgress = nil
                }

                let callback = IrohFetchRangeCallback(
                    userdata: userdata,
                    on_progress: onProgress,
                    on_success: { userdata, ownedBytes, blobSize in
                        let context = Unmanaged<FetchRangeContext>
                            .fromOpaque(userdata!)
                            .takeRetainedValue()
                        let data = takeFFIBytes(ownedBytes)
                        context.continuation.resume(
                            returning: BlobRange(data: data, blobSize: blobSize)
                        )
                    },
                    on_failure: { userdata, code, size, errorPtr in
                        let context = Unmanaged<FetchRangeContext>
                            .fromOpaque(userdata!)
                            .takeRetainedValue()
                        let message = takeFFIString(errorPtr)
                        context.continuation.resume(
                            throwing: fetchError(code: code, size: size, message: message)
                        )
                    }
                )

                hash.withCString { hashPtr in
                    iroh_connection_fetch_range(
                        handle.pointer,
                        hashPtr,
                        offset,
                        length,
                        maxBlobSize,
                        maxSize,
                        timeoutMs,
                        token.pointer,
                        callback
                    )
                }
            }
        } onCancel: {
            token.cancel()
        }
    }

    /// Fetch a verified half-open byte range `range` (`start..<end`) of raw blob `hash`
    /// over this QUIC connection.
    public func fetchRange(
        hash: String,
        range: Range<UInt64>,
        maxBlobSize: UInt64 = .max,
        maxSize: UInt64 = .max,
        timeout: Duration? = nil,
        progress: (@Sendable (_ downloaded: UInt64, _ total: UInt64) -> Void)? = nil
    ) async throws -> BlobRange {
        try await fetchRange(
            hash: hash,
            offset: range.lowerBound,
            length: range.upperBound - range.lowerBound,
            maxBlobSize: maxBlobSize,
            maxSize: maxSize,
            timeout: timeout,
            progress: progress
        )
    }

    /// Fetch the cryptographically verified total size in bytes of raw blob `hash`
    /// over this QUIC connection without downloading the full blob.
    public func blobSize(
        hash: String,
        timeout: Duration? = nil
    ) async throws -> UInt64 {
        try await fetchRange(
            hash: hash,
            offset: 0,
            length: 0,
            timeout: timeout
        ).blobSize
    }

    /// Download the whole raw blob `hash` straight into `destination` over this
    /// reusable QUIC connection.
    ///
    /// Same BLAKE3 verification, atomic sibling temp-file rename, and `maxSize`
    /// enforcement as `IrohNode.fetch(hash:fromNode:...)`, without opening or
    /// closing the QUIC connection.
    ///
    /// - Parameters:
    ///   - hash: The blob's BLAKE3 hash, 64 hex characters.
    ///   - destination: File URL to write the blob to. Its directory must exist.
    ///   - maxSize: Largest blob size, in bytes, to accept.
    ///   - timeout: Optional timeout for this transfer. `nil` means no timeout.
    ///   - progress: Called with cumulative `(downloaded, total)` byte counts.
    public func fetch(
        hash: String,
        to destination: URL,
        maxSize: UInt64,
        timeout: Duration? = nil,
        progress: (@Sendable (_ downloaded: UInt64, _ total: UInt64) -> Void)? = nil
    ) async throws -> UInt64 {
        try Task.checkCancellation()
        let options = OperationOptions(timeout: timeout)
        if options.isImmediatelyExpired {
            throw IrohError.timeout
        }
        guard destination.isFileURL else {
            throw IrohError.fetchFailed("destination must be a file URL: \(destination)")
        }

        let token = CancelTokenBox()
        let destinationPath = destination.standardizedFileURL.path
        let handle = self.handle
        let timeoutMs = options.timeoutMs

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt64, Error>) in
                let context = FetchContext(continuation: continuation, progress: progress)
                let userdata = Unmanaged.passRetained(context).toOpaque()

                let onProgress: (@convention(c) (UnsafeMutableRawPointer?, UInt64, UInt64) -> Void)?
                if progress != nil {
                    onProgress = { userdata, downloaded, total in
                        let context = Unmanaged<FetchContext>
                            .fromOpaque(userdata!)
                            .takeUnretainedValue()
                        context.progress?(downloaded, total)
                    }
                } else {
                    onProgress = nil
                }

                let callback = IrohFetchCallback(
                    userdata: userdata,
                    on_progress: onProgress,
                    on_success: { userdata, size in
                        let context = Unmanaged<FetchContext>
                            .fromOpaque(userdata!)
                            .takeRetainedValue()
                        context.continuation.resume(returning: size)
                    },
                    on_failure: { userdata, code, size, errorPtr in
                        let context = Unmanaged<FetchContext>
                            .fromOpaque(userdata!)
                            .takeRetainedValue()
                        let message = takeFFIString(errorPtr)
                        context.continuation.resume(
                            throwing: fetchError(code: code, size: size, message: message)
                        )
                    }
                )

                hash.withCString { hashPtr in
                    destinationPath.withCString { destinationPtr in
                        iroh_connection_fetch_to_path(
                            handle.pointer,
                            hashPtr,
                            destinationPtr,
                            maxSize,
                            timeoutMs,
                            token.pointer,
                            callback
                        )
                    }
                }
            }
        } onCancel: {
            token.cancel()
        }
    }
}

/// Owns an `IrohConnectionHandle` and retains the parent `IrohNode` so
/// `iroh_connection_destroy` always runs in `deinit` before `node` is released.
private final class ConnectionHandleBox: @unchecked Sendable {
    private let node: IrohNode
    let pointer: UnsafeMutablePointer<IrohConnectionHandle>

    init(node: IrohNode, pointer: UnsafeMutablePointer<IrohConnectionHandle>) {
        self.node = node
        self.pointer = pointer
    }

    deinit {
        iroh_connection_destroy(pointer)
    }
}

/// Context for ranged fetch callbacks: the continuation and optional progress handler.
private final class FetchRangeContext: Sendable {
    let continuation: CheckedContinuation<BlobRange, Error>
    let progress: (@Sendable (UInt64, UInt64) -> Void)?

    init(
        continuation: CheckedContinuation<BlobRange, Error>,
        progress: (@Sendable (UInt64, UInt64) -> Void)?
    ) {
        self.continuation = continuation
        self.progress = progress
    }
}
