import Foundation
import XCTest
@testable import CDMForMac

final class AdvancedReadTests: XCTestCase {
    func testParsesQOnlyAndRawPWPackets() throws {
        let packet = makeQPacket(track: 1, index: 1, absoluteLBA: 0)
        let qOnly = packet + Data(repeating: 0, count: 4)
        let raw = interleaveQ(packet)

        let qRow = try XCTUnwrap(SubQParser.parse(sectorData: qOnly, mode: .q, lba: 0))
        let rawRow = try XCTUnwrap(SubQParser.parse(sectorData: raw, mode: .rawPW, lba: 0))
        XCTAssertEqual(qRow, rawRow)
        XCTAssertEqual(qRow.track, 1)
        XCTAssertEqual(qRow.index, 1)
        XCTAssertEqual(qRow.absoluteMSF.lba, 0)
        XCTAssertTrue(qRow.crcValid)
    }

    func testDetectsInvalidQCRC() throws {
        var packet = makeQPacket(track: 1, index: 1, absoluteLBA: 0)
        packet[11] ^= 0xff
        let row = try XCTUnwrap(SubQParser.parse(
            sectorData: packet + Data(repeating: 0, count: 4), mode: .q, lba: 0
        ))
        XCTAssertFalse(row.crcValid)
    }

    func testParsesBUFFALORealQFixture() throws {
        let fixture = Data([
            0x61, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x02, 0x00, 0x11, 0x3f, 0x00, 0x00, 0x00, 0x80
        ])
        let row = try XCTUnwrap(SubQParser.parse(sectorData: fixture, mode: .q, lba: 0))
        XCTAssertEqual(row.track, 1)
        XCTAssertEqual(row.index, 1)
        XCTAssertEqual(row.absoluteMSF.lba, 0)
        XCTAssertTrue(row.crcValid)
    }

    func testCreatesMultiSessionAdvancedImageSet() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = multiSessionSnapshot()
        let transport = MockMMCTransport()
        let imager = AdvancedDiscImager(
            transport: transport, availableCapacityOverride: 100_000_000
        )
        var settings = ReadSettings()
        settings.retryCount = 0
        settings.subchannelMode = .rawPW
        settings.useC2Pointers = true
        let destination = directory.appendingPathComponent("multi.img")

        try await imager.createImage(
            snapshot: snapshot, destination: destination, settings: settings,
            verifyFingerprint: { snapshot.fingerprint }, progress: { _ in }
        )

        XCTAssertEqual(try Data(contentsOf: destination).count, 2 * 2_352)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("multi.sub")).count, 2 * 96)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("multi.c2")).count, 2 * 294)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("multi.cue").path))
        let manifestData = try Data(contentsOf: directory.appendingPathComponent("multi.cdm.json"))
        let manifest = try JSONDecoder().decode(AdvancedImageManifest.self, from: manifestData)
        XCTAssertEqual(manifest.sessionCount, 2)
        XCTAssertEqual(manifest.subchannelFormat, SubchannelReadMode.rawPW.rawValue)
        XCTAssertEqual(manifest.subchannelBytesPerSector, 96)
        XCTAssertEqual(manifest.c2BytesPerSector, 294)
        let inspected = try AdvancedImageSet.inspect(metadataURL: directory.appendingPathComponent("multi.cdm.json"))
        XCTAssertEqual(inspected.manifest, manifest)
        XCTAssertEqual(inspected.imageURL, destination)
        let errors = try String(contentsOf: directory.appendingPathComponent("multi.errors.txt"), encoding: .utf8)
        XCTAssertTrue(errors.contains("No read or C2 errors"))
    }

    func testAdvancedImageFallsBackToPOSIXAtLeadOut() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = multiSessionSnapshot()
        let fallback = AdvancedFallbackSource(byte: 0x5C)
        let imager = AdvancedDiscImager(
            transport: MockMMCTransport(failAtLeadOut: true),
            mainChannelFallbackFactory: { _ in fallback },
            availableCapacityOverride: 100_000_000
        )
        var settings = ReadSettings()
        settings.retryCount = 0
        settings.subchannelMode = .rawPW
        let destination = directory.appendingPathComponent("fallback.img")

        try await imager.createImage(
            snapshot: snapshot,
            destination: destination,
            settings: settings,
            verifyFingerprint: { snapshot.fingerprint },
            progress: { _ in }
        )

        let image = try Data(contentsOf: destination)
        XCTAssertEqual(image.count, 2 * 2_352)
        XCTAssertTrue(image.allSatisfy { $0 == 0x5C })
        XCTAssertEqual(fallback.readCount, 1)
    }

    func testAdvancedFailurePreservesExistingFiles() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("existing.img")
        let original = Data("original".utf8)
        try original.write(to: destination)
        let snapshot = multiSessionSnapshot()
        let transport = MockMMCTransport(failMain: true)
        let imager = AdvancedDiscImager(transport: transport, availableCapacityOverride: 100_000_000)
        var settings = ReadSettings()
        settings.retryCount = 0
        settings.subchannelMode = .q

        do {
            try await imager.createImage(
                snapshot: snapshot, destination: destination, settings: settings,
                verifyFingerprint: { snapshot.fingerprint }, progress: { _ in }
            )
            XCTFail("Expected read failure")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: destination), original)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.contains("partial") })
    }

    private func makeQPacket(track: Int, index: Int, absoluteLBA: Int64) -> Data {
        let absolute = MSFAddress(lba: absoluteLBA)
        var bytes: [UInt8] = [
            0x41, SubQParser.encodeBCD(track), SubQParser.encodeBCD(index),
            0x00, 0x00, 0x00, 0x00,
            SubQParser.encodeBCD(absolute.minute), SubQParser.encodeBCD(absolute.second),
            SubQParser.encodeBCD(absolute.frame)
        ]
        let crc = SubQParser.crc(bytes)
        bytes += [UInt8(crc >> 8), UInt8(crc & 0xff)]
        return Data(bytes)
    }

    private func interleaveQ(_ packet: Data) -> Data {
        let q = [UInt8](packet)
        var raw = [UInt8](repeating: 0, count: 96)
        for byteIndex in 0..<12 {
            for bitIndex in 0..<8 {
                let bit = (q[byteIndex] >> (7 - bitIndex)) & 1
                raw[byteIndex * 8 + bitIndex] |= bit << 6
            }
        }
        return Data(raw)
    }

    private func multiSessionSnapshot() -> DiscSnapshot {
        DiscSnapshot(
            drive: testDrive(), bsdName: "disk-test", mediaType: "CD-ROM", sessionCount: 2,
            tracks: [
                DiscTrack(session: 1, number: 1, mode: .audio, startLBA: 0, endLBA: 1, digitalCopyPermitted: false, preEmphasis: false),
                DiscTrack(session: 2, number: 2, mode: .mode1, startLBA: 1, endLBA: 2, digitalCopyPermitted: nil, preEmphasis: nil)
            ],
            leadOutLBA: 2, mediaByteSize: 2 * CDConstants.rawSectorSize,
            tocData: Data([0, 2, 1, 2])
        )
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CDMAdvancedTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

private final class MockMMCTransport: MMCTransport, @unchecked Sendable {
    let failMain: Bool
    let failAtLeadOut: Bool
    init(failMain: Bool = false, failAtLeadOut: Bool = false) {
        self.failMain = failMain
        self.failAtLeadOut = failAtLeadOut
    }

    func probe(snapshot: DiscSnapshot) -> MMCCapabilities {
        MMCCapabilities(
            canReadMainChannel: true, canReadSubchannelQ: true,
            canReadRawSubchannel: true, canReadC2Pointers: true,
            canSetReadSpeed: true, currentReadSpeedKB: 1_411,
            maximumTransferSectors: 64, diagnostic: "mock"
        )
    }

    func readMainChannel(snapshot: DiscSnapshot, startSector: Int64, sectorCount: Int) throws -> Data {
        if failMain || (failAtLeadOut && startSector + Int64(sectorCount) == snapshot.leadOutLBA) {
            throw CDMError.readFailed(sector: startSector, code: EIO)
        }
        return Data(repeating: UInt8(startSector & 0xff), count: sectorCount * 2_352)
    }

    func readSubchannel(snapshot: DiscSnapshot, startSector: Int64, sectorCount: Int, mode: SubchannelReadMode) throws -> Data {
        Data(repeating: 0, count: sectorCount * mode.bytesPerSector)
    }

    func readC2Pointers(snapshot: DiscSnapshot, startSector: Int64, sectorCount: Int) throws -> Data {
        Data(repeating: 0, count: sectorCount * 294)
    }

    func currentReadSpeed(snapshot: DiscSnapshot) throws -> UInt16 { 1_411 }
    func setReadSpeed(_ speed: CDReadSpeed, snapshot: DiscSnapshot) throws {}
    func readMCN(snapshot: DiscSnapshot) throws -> String? { "1234567890123" }
    func readISRC(track: Int, snapshot: DiscSnapshot) throws -> String? { "JPABC1234567" }
    func readTOC(format: UInt8, snapshot: DiscSnapshot) throws -> Data { Data() }
}

private final class AdvancedFallbackSource: SectorSource, @unchecked Sendable {
    private let byte: UInt8
    private let lock = NSLock()
    private var count = 0

    init(byte: UInt8) { self.byte = byte }

    var readCount: Int { lock.withLock { count } }

    func read(startSector: Int64, sectorCount: Int) throws -> Data {
        lock.withLock { count += 1 }
        return Data(repeating: byte, count: sectorCount * 2_352)
    }
}
