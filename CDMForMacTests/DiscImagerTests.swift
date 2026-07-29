import Foundation
import Darwin
import XCTest
@testable import CDMForMac

final class DiscImagerTests: XCTestCase {
    func testCreatesImageAndCue() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("test.img")
        let snapshot = makeSnapshot(sectors: 2)
        let source = MockSectorSource(sectorByte: 0x5A)
        let imager = DiscImager(
            sourceFactory: { _ in source },
            availableCapacityOverride: 100_000_000
        )

        try await imager.createImage(
            snapshot: snapshot,
            destination: destination,
            verifyFingerprint: { snapshot.fingerprint },
            progress: { _ in }
        )

        let image = try Data(contentsOf: destination)
        XCTAssertEqual(image.count, 2 * 2_352)
        XCTAssertTrue(image.allSatisfy { $0 == 0x5A })
        let cue = try String(contentsOf: destination.deletingPathExtension().appendingPathExtension("cue"), encoding: .utf8)
        XCTAssertEqual(cue, "FILE \"test.img\" BINARY\n  TRACK 01 MODE1/2352\n    INDEX 01 00:00:00\n")
    }

    func testRetriesThreeTimesBeforeSucceeding() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = makeSnapshot(sectors: 1)
        let source = MockSectorSource(sectorByte: 0x11, failuresBeforeSuccess: 3)
        let imager = DiscImager(sourceFactory: { _ in source }, availableCapacityOverride: 100_000_000)

        try await imager.createImage(
            snapshot: snapshot,
            destination: directory.appendingPathComponent("retry.img"),
            verifyFingerprint: { snapshot.fingerprint },
            progress: { _ in }
        )
        XCTAssertEqual(source.readCount, 4)
    }

    func testAutomaticModeFallsBackToPOSIXForLastSector() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = makeSnapshot(sectors: 17)
        let fallback = MockSectorSource(sectorByte: 0x7B)
        let imager = DiscImager(
            sourceFactory: { _ in fallback },
            availableCapacityOverride: 100_000_000,
            mmcTransport: TailFailingImageMMCTransport()
        )
        var settings = ReadSettings()
        settings.chunkSectorCount = 16
        settings.retryCount = 0
        let destination = directory.appendingPathComponent("last-sector.img")

        try await imager.createImage(
            snapshot: snapshot,
            destination: destination,
            settings: settings,
            verifyFingerprint: { snapshot.fingerprint },
            progress: { _ in }
        )

        let image = try Data(contentsOf: destination)
        XCTAssertEqual(image.count, 17 * 2_352)
        XCTAssertTrue(image.prefix(16 * 2_352).allSatisfy { $0 == 0x11 })
        XCTAssertTrue(image.suffix(2_352).allSatisfy { $0 == 0x7B })
        XCTAssertEqual(fallback.readCount, 1)
    }

    func testSplitsFailedChunkWithoutLosingSectors() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = makeSnapshot(sectors: 4)
        let source = SingleSectorOnlyImageSource(sectorByte: 0x4D)
        let imager = DiscImager(
            sourceFactory: { _ in source },
            availableCapacityOverride: 100_000_000
        )
        var settings = ReadSettings()
        settings.readMethod = .posixRaw
        settings.retryCount = 0
        let destination = directory.appendingPathComponent("split-recovery.img")

        try await imager.createImage(
            snapshot: snapshot,
            destination: destination,
            settings: settings,
            verifyFingerprint: { snapshot.fingerprint },
            progress: { _ in }
        )

        let image = try Data(contentsOf: destination)
        XCTAssertEqual(image.count, 4 * 2_352)
        XCTAssertTrue(image.allSatisfy { $0 == 0x4D })
        XCTAssertEqual(source.readCount, 7)
    }

    func testFailurePreservesExistingFiles() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let imageURL = directory.appendingPathComponent("existing.img")
        let cueURL = directory.appendingPathComponent("existing.cue")
        try Data("old-image".utf8).write(to: imageURL)
        try "old-cue".write(to: cueURL, atomically: true, encoding: .utf8)
        let snapshot = makeSnapshot(sectors: 1)
        let source = MockSectorSource(sectorByte: 0, failuresBeforeSuccess: .max)
        let imager = DiscImager(sourceFactory: { _ in source }, availableCapacityOverride: 100_000_000)

        do {
            try await imager.createImage(
                snapshot: snapshot,
                destination: imageURL,
                verifyFingerprint: { snapshot.fingerprint },
                progress: { _ in }
            )
            XCTFail("Expected an error")
        } catch {}

        XCTAssertEqual(try Data(contentsOf: imageURL), Data("old-image".utf8))
        XCTAssertEqual(try String(contentsOf: cueURL, encoding: .utf8), "old-cue")
        XCTAssertEqual(source.readCount, 4)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.contains("partial") })
    }

    func testCancellationRemovesTemporaryFiles() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("cancelled.img")
        let snapshot = makeSnapshot(sectors: 256)
        let source = MockSectorSource(sectorByte: 0x33, readDelay: 0.1)
        let imager = DiscImager(sourceFactory: { _ in source }, availableCapacityOverride: 100_000_000)

        let task = Task {
            try await imager.createImage(
                snapshot: snapshot,
                destination: destination,
                verifyFingerprint: { snapshot.fingerprint },
                progress: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(25))
        task.cancel()

        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.contains("partial") })
    }

    func testRejectsInsufficientSpace() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = makeSnapshot(sectors: 10)
        let source = MockSectorSource(sectorByte: 0)
        let imager = DiscImager(sourceFactory: { _ in source }, availableCapacityOverride: 1)

        do {
            try await imager.createImage(
                snapshot: snapshot,
                destination: directory.appendingPathComponent("full.img"),
                verifyFingerprint: { snapshot.fingerprint },
                progress: { _ in }
            )
            XCTFail("Expected insufficient space")
        } catch let error as CDMError {
            guard case .insufficientSpace = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testDetectsMediaChangeBeforeInstallingOutput() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("changed.img")
        let snapshot = makeSnapshot(sectors: 1)
        let source = MockSectorSource(sectorByte: 0)
        let imager = DiscImager(sourceFactory: { _ in source }, availableCapacityOverride: 100_000_000)

        do {
            try await imager.createImage(
                snapshot: snapshot,
                destination: destination,
                verifyFingerprint: { "different" },
                progress: { _ in }
            )
            XCTFail("Expected mediaChanged")
        } catch let error as CDMError {
            XCTAssertEqual(error, .mediaChanged)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testRejectsUnalignedMediaSize() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = makeSnapshot(sectors: 1, mediaByteSize: 2_353)
        let imager = DiscImager(sourceFactory: { _ in MockSectorSource(sectorByte: 0) }, availableCapacityOverride: 100_000_000)

        do {
            try await imager.createImage(
                snapshot: snapshot,
                destination: directory.appendingPathComponent("unaligned.img"),
                verifyFingerprint: { snapshot.fingerprint },
                progress: { _ in }
            )
            XCTFail("Expected invalidSectorAlignment")
        } catch let error as CDMError {
            XCTAssertEqual(error, .invalidSectorAlignment(2_353))
        }
    }

    func testRejectsMultiSessionDisc() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = makeSnapshot(sectors: 1, sessionCount: 2)
        let imager = DiscImager(sourceFactory: { _ in MockSectorSource(sectorByte: 0) }, availableCapacityOverride: 100_000_000)

        do {
            try await imager.createImage(
                snapshot: snapshot,
                destination: directory.appendingPathComponent("multi.img"),
                verifyFingerprint: { snapshot.fingerprint },
                progress: { _ in }
            )
            XCTFail("Expected multiSessionUnsupported")
        } catch let error as CDMError {
            XCTAssertEqual(error, .multiSessionUnsupported(2))
        }
    }

    func testZeroFillPolicyCompletesUnreadableMode1Sector() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = makeSnapshot(sectors: 1)
        let source = MockSectorSource(sectorByte: 0, failuresBeforeSuccess: .max)
        let imager = DiscImager(sourceFactory: { _ in source }, availableCapacityOverride: 100_000_000)
        var settings = ReadSettings()
        settings.retryCount = 0
        settings.errorPolicy = .zeroFill
        let destination = directory.appendingPathComponent("rescued.img")

        try await imager.createImage(
            snapshot: snapshot, destination: destination, settings: settings,
            verifyFingerprint: { snapshot.fingerprint }, progress: { _ in }
        )
        let image = try Data(contentsOf: destination)
        XCTAssertEqual(image.count, 2_352)
        XCTAssertEqual(Array(image[0..<12]), [0x00] + Array(repeating: 0xff, count: 10) + [0x00])
        XCTAssertEqual(image[15], 1)
        XCTAssertEqual(source.readCount, 2)
    }

    private func makeSnapshot(
        sectors: Int64,
        sessionCount: Int = 1,
        mediaByteSize: Int64? = nil
    ) -> DiscSnapshot {
        DiscSnapshot(
            drive: testDrive(),
            bsdName: "disk-test",
            mediaType: "CD-ROM",
            sessionCount: sessionCount,
            tracks: [DiscTrack(session: 1, number: 1, mode: .mode1, startLBA: 0, endLBA: sectors, digitalCopyPermitted: nil, preEmphasis: nil)],
            leadOutLBA: sectors,
            mediaByteSize: mediaByteSize ?? sectors * CDConstants.rawSectorSize,
            tocData: Data([0, 1, 2, 3])
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CDMForMacTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

private final class MockSectorSource: SectorSource, @unchecked Sendable {
    private let lock = NSLock()
    private let sectorByte: UInt8
    private let failuresBeforeSuccess: Int
    private let readDelay: TimeInterval
    private var count = 0

    init(sectorByte: UInt8, failuresBeforeSuccess: Int = 0, readDelay: TimeInterval = 0) {
        self.sectorByte = sectorByte
        self.failuresBeforeSuccess = failuresBeforeSuccess
        self.readDelay = readDelay
    }

    var readCount: Int { lock.withLock { count } }

    func read(startSector: Int64, sectorCount: Int) throws -> Data {
        if readDelay > 0 { Thread.sleep(forTimeInterval: readDelay) }
        let current = lock.withLock { () -> Int in
            count += 1
            return count
        }
        if current <= failuresBeforeSuccess {
            throw CDMError.readFailed(sector: startSector, code: EIO)
        }
        return Data(repeating: sectorByte, count: sectorCount * 2_352)
    }
}

private final class SingleSectorOnlyImageSource: SectorSource, @unchecked Sendable {
    private let lock = NSLock()
    private let sectorByte: UInt8
    private var count = 0

    init(sectorByte: UInt8) {
        self.sectorByte = sectorByte
    }

    var readCount: Int { lock.withLock { count } }

    func read(startSector: Int64, sectorCount: Int) throws -> Data {
        lock.withLock { count += 1 }
        guard sectorCount == 1 else {
            throw CDMError.readFailed(sector: startSector, code: EIO)
        }
        return Data(repeating: sectorByte, count: 2_352)
    }
}

private final class TailFailingImageMMCTransport: MMCTransport, @unchecked Sendable {
    func probe(snapshot: DiscSnapshot) -> MMCCapabilities {
        MMCCapabilities(
            canReadMainChannel: true, canReadSubchannelQ: false,
            canReadRawSubchannel: false, canReadC2Pointers: false,
            canSetReadSpeed: false, currentReadSpeedKB: nil,
            maximumTransferSectors: 64, diagnostic: "tail-failing mock"
        )
    }

    func readMainChannel(snapshot: DiscSnapshot, startSector: Int64, sectorCount: Int) throws -> Data {
        if startSector + Int64(sectorCount) == snapshot.leadOutLBA {
            throw CDMError.readFailed(sector: startSector, code: EIO)
        }
        return Data(repeating: 0x11, count: sectorCount * 2_352)
    }

    func readSubchannel(snapshot: DiscSnapshot, startSector: Int64, sectorCount: Int, mode: SubchannelReadMode) throws -> Data {
        throw CDMError.readFailed(sector: startSector, code: ENOTSUP)
    }
    func readC2Pointers(snapshot: DiscSnapshot, startSector: Int64, sectorCount: Int) throws -> Data {
        throw CDMError.readFailed(sector: startSector, code: ENOTSUP)
    }
    func currentReadSpeed(snapshot: DiscSnapshot) throws -> UInt16 { throw CDMError.readFailed(sector: 0, code: ENOTSUP) }
    func setReadSpeed(_ speed: CDReadSpeed, snapshot: DiscSnapshot) throws {}
    func readMCN(snapshot: DiscSnapshot) throws -> String? { nil }
    func readISRC(track: Int, snapshot: DiscSnapshot) throws -> String? { nil }
    func readTOC(format: UInt8, snapshot: DiscSnapshot) throws -> Data { Data() }
}
