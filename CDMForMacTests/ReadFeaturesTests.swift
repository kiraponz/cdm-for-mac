import Foundation
import XCTest
@testable import CDMForMac

final class ReadFeaturesTests: XCTestCase {
    func testCreatesWaveWithPCMHeader() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var sector = Data(repeating: 0x44, count: 2_352)
        sector.replaceSubrange(0..<4, with: [1, 2, 3, 4])
        let sourceData = sector
        let track = DiscTrack(session: 1, number: 1, mode: .audio, startLBA: 0, endLBA: 1, digitalCopyPermitted: false, preEmphasis: false)
        let snapshot = makeSnapshot(track: track)
        let extractor = TrackExtractor(
            sourceFactory: { _ in BufferSectorSource(data: sourceData) },
            availableCapacityOverride: 100_000_000
        )
        let destination = directory.appendingPathComponent("track.wav")

        try await extractor.extract(
            snapshot: snapshot,
            request: TrackExtractionRequest(track: track, destination: destination, format: .wave),
            settings: ReadSettings(),
            verifyFingerprint: { snapshot.fingerprint },
            progress: { _ in }
        )

        let wave = try Data(contentsOf: destination)
        XCTAssertEqual(wave.count, 44 + 2_352)
        XCTAssertEqual(String(decoding: wave[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wave[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(String(decoding: wave[36..<40], as: UTF8.self), "data")
        XCTAssertEqual(Array(wave[44..<48]), [1, 2, 3, 4])
        XCTAssertEqual(littleEndianUInt32(wave, at: 24), 44_100)
        XCTAssertEqual(littleEndianUInt32(wave, at: 40), 2_352)
    }

    func testSwapsAudioChannelsBySixteenBitSample() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var sector = Data(repeating: 0, count: 2_352)
        sector.replaceSubrange(0..<8, with: [1, 2, 3, 4, 5, 6, 7, 8])
        let sourceData = sector
        let track = DiscTrack(session: 1, number: 2, mode: .audio, startLBA: 0, endLBA: 1, digitalCopyPermitted: nil, preEmphasis: nil)
        let snapshot = makeSnapshot(track: track)
        let extractor = TrackExtractor(sourceFactory: { _ in BufferSectorSource(data: sourceData) }, availableCapacityOverride: 100_000_000)
        var settings = ReadSettings()
        settings.swapAudioChannels = true
        let destination = directory.appendingPathComponent("swap.wav")

        try await extractor.extract(
            snapshot: snapshot,
            request: TrackExtractionRequest(track: track, destination: destination, format: .wave),
            settings: settings,
            verifyFingerprint: { snapshot.fingerprint },
            progress: { _ in }
        )
        let wave = try Data(contentsOf: destination)
        XCTAssertEqual(Array(wave[44..<52]), [3, 4, 1, 2, 7, 8, 5, 6])
    }

    func testExtractsMode1UserDataToISO() async throws {
        let user = Data((0..<2_048).map { UInt8($0 & 0xff) })
        var sector = rawSector(mode: 1)
        sector.replaceSubrange(16..<2_064, with: user)
        let result = try TrackExtractor.userData(from: sector, expectedMode: .mode1, sector: 12)
        XCTAssertEqual(result, user)
    }

    func testExtractsMode2Form1UserDataToISO() throws {
        let user = Data(repeating: 0xA5, count: 2_048)
        var sector = rawSector(mode: 2)
        sector.replaceSubrange(16..<24, with: [1, 2, 0, 4, 1, 2, 0, 4])
        sector.replaceSubrange(24..<2_072, with: user)
        let result = try TrackExtractor.userData(from: sector, expectedMode: .mode2, sector: 20)
        XCTAssertEqual(result, user)
    }

    func testRejectsMode2Form2AndPreservesExistingOutput() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var sector = rawSector(mode: 2)
        sector.replaceSubrange(16..<24, with: [1, 2, 0x20, 4, 1, 2, 0x20, 4])
        let sourceData = sector
        let track = DiscTrack(session: 1, number: 1, mode: .mode2, startLBA: 0, endLBA: 1, digitalCopyPermitted: nil, preEmphasis: nil)
        let snapshot = makeSnapshot(track: track)
        let destination = directory.appendingPathComponent("existing.iso")
        try Data("original".utf8).write(to: destination)
        let extractor = TrackExtractor(sourceFactory: { _ in BufferSectorSource(data: sourceData) }, availableCapacityOverride: 100_000_000)

        do {
            try await extractor.extract(
                snapshot: snapshot,
                request: TrackExtractionRequest(track: track, destination: destination, format: .iso2048),
                settings: ReadSettings(),
                verifyFingerprint: { snapshot.fingerprint },
                progress: { _ in }
            )
            XCTFail("Expected Mode 2 Form 2 rejection")
        } catch let error as CDMError {
            XCTAssertEqual(error, .mode2Form2Unsupported(sector: 0))
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("original".utf8))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.contains("partial") })
    }

    func testRetriesConfiguredNumberAndCreatesRawTrack() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sector = Data(repeating: 0x5A, count: 2_352)
        let source = BufferSectorSource(data: sector, failuresBeforeSuccess: 2)
        let track = DiscTrack(session: 1, number: 1, mode: .mode1, startLBA: 0, endLBA: 1, digitalCopyPermitted: nil, preEmphasis: nil)
        let snapshot = makeSnapshot(track: track)
        let extractor = TrackExtractor(sourceFactory: { _ in source }, availableCapacityOverride: 100_000_000)
        var settings = ReadSettings()
        settings.retryCount = 2
        settings.retryDelayMilliseconds = 0
        let destination = directory.appendingPathComponent("track.bin")

        try await extractor.extract(
            snapshot: snapshot,
            request: TrackExtractionRequest(track: track, destination: destination, format: .raw2352),
            settings: settings,
            verifyFingerprint: { snapshot.fingerprint },
            progress: { _ in }
        )
        XCTAssertEqual(source.readCount, 3)
        XCTAssertEqual(try Data(contentsOf: destination), sector)
    }

    func testAutomaticTrackReadFallsBackToPOSIXForLastSector() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sectors = 17
        let fallback = BufferSectorSource(data: Data(repeating: 0x6C, count: sectors * 2_352))
        let track = DiscTrack(
            session: 1, number: 1, mode: .mode1, startLBA: 0, endLBA: Int64(sectors),
            digitalCopyPermitted: nil, preEmphasis: nil
        )
        let snapshot = makeSnapshot(track: track)
        let extractor = TrackExtractor(
            sourceFactory: { _ in fallback },
            availableCapacityOverride: 100_000_000,
            mmcTransport: TailFailingTrackMMCTransport()
        )
        var settings = ReadSettings()
        settings.chunkSectorCount = 16
        settings.retryCount = 0
        let destination = directory.appendingPathComponent("last-sector.bin")

        try await extractor.extract(
            snapshot: snapshot,
            request: TrackExtractionRequest(track: track, destination: destination, format: .raw2352),
            settings: settings,
            verifyFingerprint: { snapshot.fingerprint },
            progress: { _ in }
        )

        let output = try Data(contentsOf: destination)
        XCTAssertTrue(output.prefix(16 * 2_352).allSatisfy { $0 == 0x22 })
        XCTAssertTrue(output.suffix(2_352).allSatisfy { $0 == 0x6C })
        XCTAssertEqual(fallback.readCount, 1)
    }

    func testTrackReadSplitsFailedChunkWithoutLosingSectors() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = SingleSectorOnlyTrackSource(sectorByte: 0x3A)
        let track = DiscTrack(
            session: 1, number: 1, mode: .mode1, startLBA: 0, endLBA: 4,
            digitalCopyPermitted: nil, preEmphasis: nil
        )
        let snapshot = makeSnapshot(track: track)
        let destination = directory.appendingPathComponent("split-recovery.bin")
        let extractor = TrackExtractor(
            sourceFactory: { _ in source },
            availableCapacityOverride: 100_000_000
        )
        var settings = ReadSettings()
        settings.readMethod = .posixRaw
        settings.retryCount = 0

        try await extractor.extract(
            snapshot: snapshot,
            request: TrackExtractionRequest(track: track, destination: destination, format: .raw2352),
            settings: settings,
            verifyFingerprint: { snapshot.fingerprint },
            progress: { _ in }
        )

        let output = try Data(contentsOf: destination)
        XCTAssertEqual(output.count, 4 * 2_352)
        XCTAssertTrue(output.allSatisfy { $0 == 0x3A })
        XCTAssertEqual(source.readCount, 7)
    }

    func testCancellationRemovesPartialTrack() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sectors = 128
        let source = BufferSectorSource(data: Data(repeating: 0x33, count: sectors * 2_352), delay: 0.03)
        let track = DiscTrack(session: 1, number: 1, mode: .mode1, startLBA: 0, endLBA: Int64(sectors), digitalCopyPermitted: nil, preEmphasis: nil)
        let snapshot = makeSnapshot(track: track)
        let destination = directory.appendingPathComponent("cancel.bin")
        let extractor = TrackExtractor(sourceFactory: { _ in source }, availableCapacityOverride: 100_000_000)
        var settings = ReadSettings()
        settings.chunkSectorCount = 16

        let task = Task {
            try await extractor.extract(
                snapshot: snapshot,
                request: TrackExtractionRequest(track: track, destination: destination, format: .raw2352),
                settings: settings,
                verifyFingerprint: { snapshot.fingerprint },
                progress: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(10))
        task.cancel()
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.contains("partial") })
    }

    func testDetectsMediaChangeBeforeInstallingTrack() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let track = DiscTrack(session: 1, number: 1, mode: .mode1, startLBA: 0, endLBA: 1, digitalCopyPermitted: nil, preEmphasis: nil)
        let snapshot = makeSnapshot(track: track)
        let destination = directory.appendingPathComponent("changed.bin")
        let extractor = TrackExtractor(sourceFactory: { _ in BufferSectorSource(data: Data(repeating: 0, count: 2_352)) }, availableCapacityOverride: 100_000_000)
        do {
            try await extractor.extract(
                snapshot: snapshot,
                request: TrackExtractionRequest(track: track, destination: destination, format: .raw2352),
                settings: ReadSettings(),
                verifyFingerprint: { "changed" },
                progress: { _ in }
            )
            XCTFail("Expected media change")
        } catch let error as CDMError {
            XCTAssertEqual(error, .mediaChanged)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testRejectsInsufficientSpaceBeforeReadingTrack() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = BufferSectorSource(data: Data(repeating: 0, count: 2_352))
        let track = DiscTrack(session: 1, number: 1, mode: .mode1, startLBA: 0, endLBA: 1, digitalCopyPermitted: nil, preEmphasis: nil)
        let snapshot = makeSnapshot(track: track)
        let extractor = TrackExtractor(sourceFactory: { _ in source }, availableCapacityOverride: 1)
        do {
            try await extractor.extract(
                snapshot: snapshot,
                request: TrackExtractionRequest(track: track, destination: directory.appendingPathComponent("full.bin"), format: .raw2352),
                settings: ReadSettings(),
                verifyFingerprint: { snapshot.fingerprint },
                progress: { _ in }
            )
            XCTFail("Expected insufficient space")
        } catch let error as CDMError {
            guard case .insufficientSpace = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(source.readCount, 0)
    }

    @MainActor
    func testReadSettingsPersistAndNormalize() {
        let suite = "CDMReadSettingsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ReadSettingsStore(defaults: defaults)
        var settings = ReadSettings(
            retryCount: 99,
            retryDelayMilliseconds: 99_999,
            chunkSectorCount: 17,
            dataTrackOutput: .raw2352,
            errorPolicy: .zeroFill,
            readMethod: .bsdMMC,
            readSpeed: .x4,
            subchannelMode: .rawPW,
            useC2Pointers: true,
            swapAudioChannels: true,
            verboseLogging: true
        )
        store.save(settings)
        settings = ReadSettingsStore(defaults: defaults).settings
        XCTAssertEqual(settings.retryCount, 10)
        XCTAssertEqual(settings.retryDelayMilliseconds, 5_000)
        XCTAssertEqual(settings.chunkSectorCount, 64)
        XCTAssertEqual(settings.dataTrackOutput, .raw2352)
        XCTAssertEqual(settings.errorPolicy, .zeroFill)
        XCTAssertEqual(settings.readMethod, .bsdMMC)
        XCTAssertEqual(settings.readSpeed, .x4)
        XCTAssertEqual(settings.subchannelMode, .rawPW)
        XCTAssertTrue(settings.useC2Pointers)
        XCTAssertTrue(settings.swapAudioChannels)
        XCTAssertTrue(settings.verboseLogging)
    }

    func testZeroFillPolicyCreatesReadableMode2Form1ISOData() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let track = DiscTrack(session: 1, number: 1, mode: .mode2, startLBA: 0, endLBA: 1, digitalCopyPermitted: nil, preEmphasis: nil)
        let snapshot = makeSnapshot(track: track)
        let source = BufferSectorSource(data: Data(), failuresBeforeSuccess: .max)
        let extractor = TrackExtractor(sourceFactory: { _ in source }, availableCapacityOverride: 100_000_000)
        var settings = ReadSettings()
        settings.retryCount = 0
        settings.errorPolicy = .zeroFill
        let destination = directory.appendingPathComponent("rescued.iso")

        try await extractor.extract(
            snapshot: snapshot,
            request: TrackExtractionRequest(track: track, destination: destination, format: .iso2048),
            settings: settings,
            verifyFingerprint: { snapshot.fingerprint },
            progress: { _ in }
        )
        XCTAssertEqual(try Data(contentsOf: destination), Data(repeating: 0, count: 2_048))
    }

    func testTOCExportsTextCSVHTMLAndCue() throws {
        let track = DiscTrack(session: 1, number: 1, mode: .mode1, startLBA: 0, endLBA: 75, digitalCopyPermitted: true, preEmphasis: false)
        let snapshot = makeSnapshot(track: track)
        let text = try String(decoding: TOCExporter.data(for: snapshot, format: .text, outputFileName: "TOC.txt"), as: UTF8.self)
        let csv = try String(decoding: TOCExporter.data(for: snapshot, format: .csv, outputFileName: "TOC.csv"), as: UTF8.self)
        let html = try String(decoding: TOCExporter.data(for: snapshot, format: .html, outputFileName: "TOC.html"), as: UTF8.self)
        let cue = try String(decoding: TOCExporter.data(for: snapshot, format: .cue, outputFileName: "My Disc.cue"), as: UTF8.self)
        XCTAssertTrue(text.contains("1/1\tMode 1"))
        XCTAssertTrue(csv.hasPrefix("\"Session\",\"Track\""))
        XCTAssertTrue(html.contains("<table>"))
        XCTAssertTrue(cue.hasPrefix("FILE \"My Disc.img\" BINARY\n"))
    }

    private func rawSector(mode: UInt8) -> Data {
        var sector = Data(repeating: 0, count: 2_352)
        sector.replaceSubrange(0..<12, with: [0x00] + Array(repeating: 0xff, count: 10) + [0x00])
        sector[15] = mode
        return sector
    }

    private func makeSnapshot(track: DiscTrack) -> DiscSnapshot {
        DiscSnapshot(
            drive: testDrive(), bsdName: "disk-test", mediaType: "CD-ROM", sessionCount: 1,
            tracks: [track], leadOutLBA: track.endLBA,
            mediaByteSize: track.endLBA * CDConstants.rawSectorSize, tocData: Data([1, 2, 3])
        )
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CDMReadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func littleEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) | UInt32(data[offset + 1]) << 8 | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
    }
}

private final class BufferSectorSource: SectorSource, @unchecked Sendable {
    private let lock = NSLock()
    private let data: Data
    private let failuresBeforeSuccess: Int
    private let delay: TimeInterval
    private var count = 0

    init(data: Data, failuresBeforeSuccess: Int = 0, delay: TimeInterval = 0) {
        self.data = data
        self.failuresBeforeSuccess = failuresBeforeSuccess
        self.delay = delay
    }

    var readCount: Int { lock.withLock { count } }

    func read(startSector: Int64, sectorCount: Int) throws -> Data {
        let current = lock.withLock { () -> Int in
            count += 1
            return count
        }
        if current <= failuresBeforeSuccess { throw CDMError.readFailed(sector: startSector, code: EIO) }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        let start = Int(startSector) * 2_352
        let end = start + sectorCount * 2_352
        guard start >= 0, end <= data.count else { throw CDMError.readFailed(sector: startSector, code: EIO) }
        return data.subdata(in: start..<end)
    }
}

private final class SingleSectorOnlyTrackSource: SectorSource, @unchecked Sendable {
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

private final class TailFailingTrackMMCTransport: MMCTransport, @unchecked Sendable {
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
        return Data(repeating: 0x22, count: sectorCount * 2_352)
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
