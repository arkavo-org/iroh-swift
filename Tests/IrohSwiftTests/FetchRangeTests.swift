import Foundation
import os
import Testing
@testable import IrohSwift

/// Tests for reusable QUIC connections (`IrohConnection`) and ranged verified
/// `GetRequest` bindings (`fetchRange`).
struct FetchRangeTests {
    private struct TestNode {
        let node: IrohNode
        let dir: URL

        func close() async {
            try? await node.close()
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func makeNode(servesBlobs: Bool) async throws -> TestNode {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("iroh-range-\(UUID().uuidString)", isDirectory: true)
        let node = try await IrohNode(
            config: IrohConfig(
                storagePath: dir,
                relayEnabled: false,
                servesBlobs: servesBlobs
            )
        )
        return TestNode(node: node, dir: dir)
    }

    private func testData(count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 % 251) ^ ($0 / 251)) })
    }

    private final class ProgressLog: Sendable {
        private let entries = OSAllocatedUnfairLock<[(UInt64, UInt64)]>(initialState: [])
        func append(_ downloaded: UInt64, _ total: UInt64) {
            entries.withLock { $0.append((downloaded, total)) }
        }
        var all: [(UInt64, UInt64)] { entries.withLock { $0 } }
    }

    @Test("reusable QUIC connection serves multiple verified byte ranges across chunk boundaries")
    func reusableConnectionMultipleRanges() async throws {
        let server = try await makeNode(servesBlobs: true)
        let client = try await makeNode(servesBlobs: false)

        let data = testData(count: 200_000 + 37)
        let blobSize = UInt64(data.count)
        _ = try await server.node.put(data)
        let hash = IrohBLAKE3.hex(data)

        let emptyData = Data()
        _ = try await server.node.put(emptyData)
        let emptyHash = IrohBLAKE3.hex(emptyData)

        let serverID = try await server.node.endpointID()
        let addrs = try await server.node.info().directAddrs

        let conn = try await client.node.connect(toNode: serverID, directAddrs: addrs)
        defer { conn.close() }
        #expect(conn.remoteNodeId == serverID)
        #expect(!conn.isClosed)

        let cases: [(UInt64, UInt64)] = [
            (0, 1),
            (7, 500),
            (1_020, 10),
            (16_380, 100),
            (10_000, 100_000),
            (blobSize - 37, 37),
            (blobSize - 50, 500),
            (blobSize, 100),
            (blobSize + 50_000, 100),
            (0, 0),
            (500, 0),
            (0, blobSize),
        ]

        for (offset, length) in cases {
            let result = try await conn.fetchRange(hash: hash, offset: offset, length: length)
            let start = Int(min(offset, blobSize))
            let end = Int(min(offset + length, blobSize))
            #expect(result.blobSize == blobSize, "offset=\(offset) length=\(length)")
            #expect(result.data == data[start..<end], "offset=\(offset) length=\(length)")
        }

        // Half-open Range<UInt64> overload and blobSize probe.
        let slice = try await conn.fetchRange(hash: hash, range: 16_380..<16_480)
        #expect(slice.blobSize == blobSize)
        #expect(slice.data == data[16_380..<16_480])

        let probedSize = try await conn.blobSize(hash: hash)
        #expect(probedSize == blobSize)

        // Empty blob on the same connection.
        let emptyRange = try await conn.fetchRange(hash: emptyHash, offset: 0, length: 64)
        #expect(emptyRange == BlobRange(data: Data(), blobSize: 0))
        #expect(try await conn.blobSize(hash: emptyHash) == 0)

        #expect(!conn.isClosed)

        await client.close()
        await server.close()
    }

    @Test("concurrent ranged reads multiplex cleanly over a single IrohConnection")
    func concurrentRangesOnSingleConnection() async throws {
        let server = try await makeNode(servesBlobs: true)
        let client = try await makeNode(servesBlobs: false)

        let blobA = testData(count: 256 * 1024 + 19)
        let blobB = testData(count: 128 * 1024 + 77)
        _ = try await server.node.put(blobA)
        _ = try await server.node.put(blobB)
        let hashA = IrohBLAKE3.hex(blobA)
        let hashB = IrohBLAKE3.hex(blobB)

        let conn = try await client.node.connect(
            toNode: try await server.node.endpointID(),
            directAddrs: try await server.node.info().directAddrs
        )
        defer { conn.close() }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<16 {
                let isA = (i % 2 == 0)
                let hash = isA ? hashA : hashB
                let source = isA ? blobA : blobB
                let offset = UInt64(i * 4_099)
                let length: UInt64 = 12_345

                group.addTask {
                    let result = try await conn.fetchRange(
                        hash: hash,
                        offset: offset,
                        length: length
                    )
                    let total = UInt64(source.count)
                    let start = Int(min(offset, total))
                    let end = Int(min(offset + length, total))
                    #expect(result.blobSize == total)
                    #expect(result.data == source[start..<end])
                }
            }
            try await group.waitForAll()
        }

        #expect(!conn.isClosed)

        await client.close()
        await server.close()
    }

    @Test("ranged fetch reports monotonic progress and supports whole-blob fetch on the same connection")
    func progressAndWholeBlobFetchOnSameConnection() async throws {
        let server = try await makeNode(servesBlobs: true)
        let client = try await makeNode(servesBlobs: false)
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("iroh-range-out-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: out) }

        let data = testData(count: 3 * 1024 * 1024 + 99)
        _ = try await server.node.put(data)
        let hash = IrohBLAKE3.hex(data)

        let conn = try await client.node.connect(
            toNode: try await server.node.endpointID(),
            directAddrs: try await server.node.info().directAddrs
        )
        defer { conn.close() }

        let offset: UInt64 = 500_000
        let length: UInt64 = 1_500_000
        let log = ProgressLog()
        let ranged = try await conn.fetchRange(
            hash: hash,
            offset: offset,
            length: length,
            progress: { log.append($0, $1) }
        )
        #expect(ranged.blobSize == UInt64(data.count))
        #expect(ranged.data == data[Int(offset)..<Int(offset + length)])

        let entries = log.all
        #expect(entries.count > 2)
        #expect(entries.first.map { $0 == (0, length) } == true)
        #expect(entries.last.map { $0 == (length, length) } == true)
        #expect(zip(entries, entries.dropFirst()).allSatisfy { $0.0 <= $1.0 })
        #expect(entries.allSatisfy { $0.1 == length })

        // Whole-blob download to disk over the exact same connection, including timeout check.
        let destination = out.appendingPathComponent("full.bin")
        let expiredFetchErr = await #expect(throws: IrohError.self) {
            try await conn.fetch(
                hash: hash,
                to: destination,
                maxSize: UInt64(data.count),
                timeout: .zero
            )
        }
        #expect(expiredFetchErr?.isTimeout == true)

        let written = try await conn.fetch(hash: hash, to: destination, maxSize: UInt64(data.count))
        #expect(written == UInt64(data.count))
        #expect(try Data(contentsOf: destination) == data)

        await client.close()
        await server.close()
    }

    @Test("per-stream errors leave IrohConnection open and reusable")
    func perStreamErrorsPreserveConnection() async throws {
        let server = try await makeNode(servesBlobs: true)
        let client = try await makeNode(servesBlobs: false)

        let data = testData(count: 64 * 1024)
        _ = try await server.node.put(data)
        let hash = IrohBLAKE3.hex(data)
        let missing = IrohBLAKE3.hex(Data("never stored".utf8))

        let conn = try await client.node.connect(
            toNode: try await server.node.endpointID(),
            directAddrs: try await server.node.info().directAddrs
        )
        defer { conn.close() }

        let notFoundErr = await #expect(throws: IrohError.self) {
            try await conn.fetchRange(hash: missing, offset: 0, length: 64)
        }
        #expect(notFoundErr?.isNotFound == true)
        #expect(!conn.isClosed)

        let rejectedLog = ProgressLog()
        do {
            _ = try await conn.fetchRange(
                hash: hash,
                offset: 0,
                length: 16,
                maxBlobSize: UInt64(data.count - 1),
                progress: { rejectedLog.append($0, $1) }
            )
            Issue.record("expected sizeLimitExceeded for maxBlobSize")
        } catch IrohError.sizeLimitExceeded(let size) {
            #expect(size == UInt64(data.count))
        }
        #expect(rejectedLog.all.isEmpty)
        #expect(!conn.isClosed)

        do {
            _ = try await conn.fetchRange(hash: hash, offset: 100, length: 10_000, maxSize: 5_000)
            Issue.record("expected sizeLimitExceeded")
        } catch IrohError.sizeLimitExceeded(let size) {
            #expect(size == 10_000)
        }
        #expect(!conn.isClosed)

        let overflowErr = await #expect(throws: IrohError.self) {
            try await conn.fetchRange(hash: hash, offset: UInt64.max - 5, length: 10)
        }
        #expect(overflowErr?.isFetchFailed == true)

        let badHashErr = await #expect(throws: IrohError.self) {
            try await conn.fetchRange(hash: "not-hex", offset: 0, length: 10)
        }
        #expect(badHashErr?.isFetchFailed == true)

        for expired in [Duration.zero, Duration.milliseconds(-10)] {
            let timeoutErr = await #expect(throws: IrohError.self) {
                try await conn.fetchRange(hash: hash, offset: 0, length: 10, timeout: expired)
            }
            #expect(timeoutErr?.isTimeout == true)
        }

        // Connection still works after all per-stream failures, including exact maxBlobSize.
        let ok = try await conn.fetchRange(
            hash: hash,
            offset: 4_096,
            length: 2_048,
            maxBlobSize: UInt64(data.count)
        )
        #expect(ok.blobSize == UInt64(data.count))
        #expect(ok.data == data[4_096..<6_144])

        await client.close()
        await server.close()
    }

    @Test("explicit close, peer shutdown, and node shutdown report structured errors")
    func closeAndShutdownLifecycle() async throws {
        let server = try await makeNode(servesBlobs: true)
        let client = try await makeNode(servesBlobs: false)

        let data = testData(count: 32_000)
        _ = try await server.node.put(data)
        let hash = IrohBLAKE3.hex(data)
        let serverID = try await server.node.endpointID()
        let addrs = try await server.node.info().directAddrs

        // 1. Local close() is idempotent and fails subsequent fetches with connectionClosed.
        let conn1 = try await client.node.connect(toNode: serverID, directAddrs: addrs)
        conn1.close()
        conn1.close()
        #expect(conn1.isClosed)

        let localClosedErr = await #expect(throws: IrohError.self) {
            try await conn1.fetchRange(hash: hash, offset: 0, length: 16)
        }
        #expect(localClosedErr?.isConnectionClosed == true)

        // 2. Peer shutdown fails fetches on a live connection with connectionClosed.
        let conn2 = try await client.node.connect(toNode: serverID, directAddrs: addrs)
        let conn3 = try await client.node.connect(toNode: serverID, directAddrs: addrs)
        await server.close()

        let peerClosedErr = await #expect(throws: IrohError.self) {
            try await conn2.fetchRange(hash: hash, offset: 0, length: 16)
        }
        #expect(peerClosedErr?.isConnectionClosed == true)
        #expect(conn2.isClosed)

        // 3. Closing owning IrohNode fails fetches on held connection with nodeClosed.
        try await client.node.close()
        #expect(conn3.isClosed)
        let nodeClosedErr = await #expect(throws: IrohError.self) {
            try await conn3.fetchRange(hash: hash, offset: 0, length: 16)
        }
        #expect(nodeClosedErr?.isNodeClosed == true)
        conn3.close()
        try? FileManager.default.removeItem(at: client.dir)
    }

    @Test("one-shot fetchRange, connect timeout, and cancellation work cleanly")
    func oneShotTimeoutAndCancellation() async throws {
        let server = try await makeNode(servesBlobs: true)
        let client = try await makeNode(servesBlobs: false)

        let data = testData(count: 80_000)
        _ = try await server.node.put(data)
        let hash = IrohBLAKE3.hex(data)
        let serverID = try await server.node.endpointID()
        let addrs = try await server.node.info().directAddrs

        // One-shot fetchRange with both overloads (literal direct addresses, offline-safe).
        let r1 = try await client.node.fetchRange(
            hash: hash,
            fromNode: serverID,
            directAddrs: addrs,
            offset: 1_000,
            length: 2_500
        )
        #expect(r1.blobSize == UInt64(data.count))
        #expect(r1.data == data[1_000..<3_500])

        let r2 = try await client.node.fetchRange(
            hash: hash,
            fromNode: serverID,
            directAddrs: addrs,
            range: 70_000..<90_000
        )
        #expect(r2.blobSize == UInt64(data.count))
        #expect(r2.data == data[70_000..<data.count])

        // Use an unseen closed peer ID so the client endpoint has no cached route to it.
        let absent = try await makeNode(servesBlobs: true)
        let absentID = try await absent.node.endpointID()
        await absent.close()

        // Connect timeout against blackhole TEST-NET-1 address.
        let blackhole = ["192.0.2.1:9"]
        let timeoutErr = await #expect(throws: IrohError.self) {
            try await client.node.connect(
                toNode: absentID,
                directAddrs: blackhole,
                options: OperationOptions(timeout: .milliseconds(300))
            )
        }
        #expect(timeoutErr?.isTimeout == true)

        // Cancel connect in flight.
        let started = ContinuousClock.now
        let connectTask = Task {
            try await client.node.connect(toNode: absentID, directAddrs: blackhole)
        }
        try await Task.sleep(for: .milliseconds(150))
        connectTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await connectTask.value
        }
        #expect(ContinuousClock.now - started < .seconds(5))

        await client.close()
        await server.close()
    }
}
