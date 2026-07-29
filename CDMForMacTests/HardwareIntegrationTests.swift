import Foundation
import XCTest
@testable import CDMForMac

final class HardwareIntegrationTests: XCTestCase {
    private let transport = SystemOpticalDriveTransport()

    func testConnectedCDCanBeRecognized() async throws {
        let snapshot = try await connectedSnapshot()

        XCTAssertFalse(snapshot.bsdName.isEmpty)
        XCTAssertFalse(snapshot.tracks.isEmpty)
        XCTAssertGreaterThan(snapshot.leadOutLBA, 0)
        XCTAssertEqual(snapshot.mediaByteSize % CDConstants.rawSectorSize, 0)
        XCTAssertEqual(snapshot.mediaByteSize, snapshot.totalBytes)
        if snapshot.tracks.contains(where: { $0.mode == .dataUnknown }) {
            throw XCTSkip("raw sectorへのアクセスが許可されていないため、mode判定をスキップします")
        }

        if let expectedBytesText = ProcessInfo.processInfo.environment["CDM_EXPECTED_DISC_BYTES"],
           let expectedBytes = Int64(expectedBytesText) {
            XCTAssertEqual(snapshot.mediaByteSize, expectedBytes)
        }
    }

    func testCreatesImageFromConnectedCD() async throws {
        try requireEnvironmentFlag("CDM_RUN_FULL_DISC_IMAGE")
        let snapshot = try await connectedSnapshot()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CDMForMac-Hardware-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("HardwareTest.img")
        let imager = DiscImager()

        try await imager.createImage(
            snapshot: snapshot,
            destination: destination,
            verifyFingerprint: { [transport] in
                try await transport.loadDisc(in: snapshot.drive).fingerprint
            },
            progress: { _ in }
        )

        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual((attributes[.size] as? NSNumber)?.int64Value, snapshot.totalBytes)
        let cueURL = destination.deletingPathExtension().appendingPathExtension("cue")
        let cue = try String(contentsOf: cueURL, encoding: .utf8)
        XCTAssertTrue(cue.hasPrefix("FILE \"HardwareTest.img\" BINARY\n"))
        XCTAssertTrue(cue.hasSuffix("\n"))
    }

    func testConnectedDriveMMCReadCapabilities() async throws {
        let snapshot = try await connectedSnapshot()
        let mmc = BSDMMCTransport()
        let capabilities = mmc.probe(snapshot: snapshot)
        guard capabilities.canReadMainChannel else {
            do { _ = try mmc.readMainChannel(snapshot: snapshot, startSector: 0, sectorCount: 1) }
            catch { throw XCTSkip("同時アクセスまたはUSB bridgeによりMMC probeを利用できません: \(capabilities.diagnostic), \(error.localizedDescription)") }
            throw XCTSkip("MMC probeが不安定です: \(capabilities.diagnostic)")
        }
        if capabilities.canReadSubchannelQ {
            let q = try mmc.readSubchannel(snapshot: snapshot, startSector: 0, sectorCount: 1, mode: .q)
            XCTAssertEqual(q.count, 16)
            let row = try XCTUnwrap(SubQParser.parse(sectorData: q, mode: .q, lba: 0))
            XCTAssertTrue(row.crcValid)
        }
        if capabilities.canReadRawSubchannel {
            let raw = try mmc.readSubchannel(snapshot: snapshot, startSector: 0, sectorCount: 1, mode: .rawPW)
            XCTAssertEqual(raw.count, 96)
            let row = try XCTUnwrap(SubQParser.parse(sectorData: raw, mode: .rawPW, lba: 0))
            XCTAssertTrue(row.crcValid)
        }
    }

    func testConnectedDiscLastValidSectorCanBeReadInAutomaticMode() async throws {
        let snapshot = try await connectedSnapshot()
        let mmc = BSDMMCTransport()
        let capabilities = mmc.probe(snapshot: snapshot)
        let selection: SectorSourceSelection
        do {
            selection = try SectorSourceSelector.select(
                method: .automatic,
                snapshot: snapshot,
                capabilities: capabilities,
                mmcTransport: mmc,
                posixFactory: { try POSIXRawSectorSource(url: $0.rawDeviceURL) }
            )
        } catch CDMError.sourceUnavailable {
            throw XCTSkip("raw sectorへのアクセスが許可されていません")
        }

        let lastLBA = snapshot.leadOutLBA - 1
        let data = try selection.source.read(startSector: lastLBA, sectorCount: 1)
        XCTAssertEqual(data.count, Int(CDConstants.rawSectorSize))
    }

    func testConnectedDiscTrackTailCanBeReadInPOSIXChunks() async throws {
        let snapshot = try await connectedSnapshot()
        guard let track = snapshot.tracks.first else {
            throw XCTSkip("読取り対象のトラックがありません")
        }
        let source: POSIXRawSectorSource
        do {
            source = try POSIXRawSectorSource(url: snapshot.rawDeviceURL)
        } catch CDMError.sourceUnavailable {
            throw XCTSkip("raw sectorへのアクセスが許可されていません")
        }

        let lastAlignedChunk = ((track.endLBA - 1) / 64) * 64
        let start = max(track.startLBA, lastAlignedChunk - 256)
        var lba = start
        while lba < track.endLBA {
            let count = min(64, Int(track.endLBA - lba))
            let data = try source.read(startSector: lba, sectorCount: count)
            XCTAssertEqual(data.count, count * Int(CDConstants.rawSectorSize), "LBA \(lba)")
            lba += Int64(count)
        }
    }

    @MainActor
    func testConnectedWriterCapabilitiesAndMediaPreflight() async throws {
        let drives = await transport.scanDrives()
        guard let drive = drives.first(where: {
            $0.vendor.localizedCaseInsensitiveContains("BUFFALO") ||
                $0.product.localizedCaseInsensitiveContains("BUFFALO")
        }) else { throw XCTSkip("受入試験対象のBUFFALO書込みドライブがありません") }
        XCTAssertTrue(drive.writeCapabilities.canWriteCD)
        XCTAssertTrue(
            drive.writeCapabilities.canWriteTAO ||
                drive.writeCapabilities.canWriteSAO ||
                drive.writeCapabilities.canWriteRaw
        )
        let media: BurnMediaSnapshot
        do {
            media = try SystemDiscBurningTransport().inspectMedia(in: drive)
        } catch CDMError.noMedia {
            throw XCTSkip("BUFFALOドライブにCDメディアがありません")
        }
        XCTAssertTrue(media.mediaType.hasPrefix("CD"))
    }

    private func connectedSnapshot() async throws -> DiscSnapshot {
        let drives = await transport.scanDrives()
        guard let drive = drives.first else { throw XCTSkip("接続中の光学ドライブがありません") }
        do {
            return try await transport.loadDisc(in: drive)
        } catch CDMError.noMedia {
            throw XCTSkip("光学ドライブにCDがありません")
        }
    }

    private func requireEnvironmentFlag(_ name: String) throws {
        guard ProcessInfo.processInfo.environment[name] == "1" else {
            throw XCTSkip("\(name)=1 のときだけ実行します")
        }
    }
}
