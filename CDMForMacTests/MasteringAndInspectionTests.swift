import Foundation
import XCTest
@testable import CDMForMac

final class MasteringAndInspectionTests: XCTestCase {
    func testCreatesISO9660ImageFromFolder() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("CDM for Mac\n".utf8).write(to: source.appendingPathComponent("README.txt"))
        let destination = root.appendingPathComponent("master.iso")

        let builder = ISOImageBuilder()
        try await builder.createISO(
            request: MasteringRequest(
                sourceDirectory: source,
                destinationISO: destination,
                volumeName: "CDM_TEST",
                includeJoliet: true
            ),
            progress: { _ in }
        )

        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        let size = try XCTUnwrap((attributes[.size] as? NSNumber)?.int64Value)
        XCTAssertGreaterThan(size, 0)
        XCTAssertEqual(size % 2_048, 0)
        let plan = try BurnImagePlan.inspect(url: destination)
        XCTAssertEqual(plan.kind, .iso)
    }

    func testMasteringFailurePreservesExistingISO() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data([1]).write(to: source.appendingPathComponent("one.bin"))
        let destination = root.appendingPathComponent("existing.iso")
        let original = Data("original".utf8)
        try original.write(to: destination)
        let builder = ISOImageBuilder(executableURL: URL(fileURLWithPath: "/usr/bin/false"))

        do {
            try await builder.createISO(
                request: MasteringRequest(sourceDirectory: source, destinationISO: destination, volumeName: "FAIL_TEST"),
                progress: { _ in }
            )
            XCTFail("Expected mastering failure")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: destination), original)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.contains("CDMForMac-") })
    }

    func testRejectsInvalidVolumeName() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let builder = ISOImageBuilder()
        do {
            try await builder.createISO(
                request: MasteringRequest(sourceDirectory: root, destinationISO: root.appendingPathComponent("bad.iso"), volumeName: "BAD/NAME"),
                progress: { _ in }
            )
            XCTFail("Expected invalid volume name")
        } catch let error as CDMError {
            guard case .writeFailed = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testRawTOCHexDumpIsStable() {
        let dump = RawTOCFormatter.hexDump(Data([0x00, 0x41, 0x7e, 0xff]), bytesPerLine: 4)
        XCTAssertEqual(dump, "0000  00 41 7E FF  .A~.\n")
    }

    func testDriveInspectionDescriptionIncludesCapabilities() {
        let inspection = DriveInspection(
            drive: testDrive(), supportLevel: "Apple Supported", interconnectLocation: "External",
            writeBufferBytes: 2_097_152, canOpenTray: true, canCloseTray: true,
            isBusy: false, isTrayOpen: false, mediaState: "MediaPresent",
            maximumWriteSpeedKB: 7_056, currentWriteSpeedKB: 3_528,
            mediaType: "CD-RW", mediaIsBlank: true, mediaIsAppendable: true,
            mediaIsErasable: true, mediaIsOverwritable: false,
            mediaBlocksFree: 100, mediaBlocksUsed: 20, mediaTrackCount: 1,
            mediaSessionCount: 1, canWriteCDText: true, canWriteIndexPoints: true,
            canWriteISRC: true, canUnderrunProtectCD: true
        )
        XCTAssertTrue(inspection.textDescription.contains("CD-RW"))
        XCTAssertTrue(inspection.textDescription.contains("CD-TEXT: 対応"))
        XCTAssertTrue(inspection.textDescription.contains("sessions: 1"))
    }

    func testMetadataServiceSelectsDriveAndCommand() async throws {
        let service = DiscMetadataService(executableURL: URL(fileURLWithPath: "/bin/echo"))
        let output = try await service.query(.subchannel, drive: testDrive())
        XCTAssertEqual(output, "-drive Drive subchannel")
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CDMMasteringTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
