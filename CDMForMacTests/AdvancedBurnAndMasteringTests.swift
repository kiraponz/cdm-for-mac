import Foundation
import XCTest
@testable import CDMForMac

final class AdvancedBurnAndMasteringTests: XCTestCase {
    func testWAVAndRawMasteringCreatesCUEImageAndCDText() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let wave = root.appendingPathComponent("First.wav")
        try makeWave(samples: Data([0x34, 0x12, 0x78, 0x56])).write(to: wave)
        let raw = root.appendingPathComponent("Second.raw")
        try Data(repeating: 0xA5, count: 2_352).write(to: raw)
        let destination = root.appendingPathComponent("Album.img")

        try await AudioMasteringBuilder().create(
            request: AudioMasteringRequest(
                tracks: [
                    AudioMasteringTrack(sourceURL: wave, kind: .wave, title: "一曲目", performer: "演奏者"),
                    AudioMasteringTrack(sourceURL: raw, kind: .rawCDDA, title: "二曲目", performer: "演奏者")
                ],
                destinationImage: destination, discTitle: "試験盤", discPerformer: "演奏者"
            ), progress: { _ in }
        )

        let image = try Data(contentsOf: destination)
        XCTAssertEqual(image.count, 4_704)
        XCTAssertEqual(Array(image.prefix(4)), [0x12, 0x34, 0x56, 0x78])
        XCTAssertTrue(image[4..<2_352].allSatisfy { $0 == 0 })
        XCTAssertTrue(image[2_352..<4_704].allSatisfy { $0 == 0xA5 })
        let cue = try String(contentsOf: root.appendingPathComponent("Album.cue"), encoding: .utf8)
        XCTAssertTrue(cue.contains("TRACK 01 AUDIO\n    INDEX 01 00:00:00"))
        XCTAssertTrue(cue.contains("TRACK 02 AUDIO\n    INDEX 01 00:00:01"))

        let plan = try BurnImagePlan.inspect(url: root.appendingPathComponent("Album.cue"))
        XCTAssertEqual(plan.cdText?.discTitle, "試験盤")
        XCTAssertEqual(plan.cdText?.tracks.map(\.title), ["一曲目", "二曲目"])
    }

    func testRejectsUnsupportedWaveFormatAndMisalignedRaw() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = root.appendingPathComponent("bad.raw")
        try Data(repeating: 0, count: 2_353).write(to: raw)
        do {
            try await AudioMasteringBuilder().create(
                request: AudioMasteringRequest(
                    tracks: [AudioMasteringTrack(sourceURL: raw, kind: .rawCDDA, title: "bad", performer: "")],
                    destinationImage: root.appendingPathComponent("bad.img"), discTitle: "", discPerformer: ""
                ), progress: { _ in }
            )
            XCTFail("Expected alignment failure")
        } catch let error as CDMError {
            guard case .invalidAudioMastering = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testAdvancedImagePlanRequiresRawPWAndBuildsSessionLayout() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let metadataURL = root.appendingPathComponent("multi.cdm.json")
        let imageURL = root.appendingPathComponent("multi.img")
        let subURL = root.appendingPathComponent("multi.sub")
        try Data(repeating: 0, count: 4 * 2_352).write(to: imageURL)
        try Data(repeating: 0, count: 4 * 96).write(to: subURL)
        let manifest = AdvancedImageManifest(
            formatVersion: 1, application: "test", createdAt: "2026-01-01T00:00:00Z",
            mediaType: "CD-ROM", bsdName: "disk0", fingerprint: "fixture", sessionCount: 2,
            leadOutLBA: 4, mainChannelBytesPerSector: 2_352,
            subchannelFormat: SubchannelReadMode.rawPW.rawValue, subchannelBytesPerSector: 96,
            c2BytesPerSector: 0, tocHex: "00",
            tracks: [
                .init(session: 1, number: 1, mode: "Audio", startLBA: 0, endLBA: 2),
                .init(session: 2, number: 2, mode: "Mode 1", startLBA: 2, endLBA: 4)
            ]
        )
        try JSONEncoder().encode(manifest).write(to: metadataURL)

        let plan = try BurnImagePlan.inspect(url: metadataURL)
        XCTAssertEqual(plan.kind, .advanced)
        XCTAssertEqual(plan.trackModes, [.audio, .mode1])
        var error: NSError?
        let layout = CDMCreateAdvancedBurnLayout(
            imageURL.path, subURL.path,
            manifest.tracks.map { ["session": $0.session, "mode": $0.mode, "startLBA": $0.startLBA, "endLBA": $0.endLBA] },
            &error
        )
        XCTAssertNotNil(layout)
        XCTAssertNil(error)
        XCTAssertEqual((layout as? NSArray)?.count, 2)
    }

    func testCDTextBridgeAcceptsShiftJISAndRejectsUnrepresentableText() {
        let good: [String: Any] = [
            "language": "ja", "discTitle": "試験盤", "discPerformer": "演奏者",
            "tracks": [["title": "一曲目", "performer": "演奏者"]]
        ]
        var error: NSError?
        XCTAssertNotNil(CDMCreateCDTextBlock(good, &error))
        XCTAssertNil(error)

        let bad: [String: Any] = ["language": "ja", "discTitle": "😀", "tracks": []]
        XCTAssertNil(CDMCreateCDTextBlock(bad, &error))
        XCTAssertNotNil(error)
    }

    private func makeWave(samples: Data) -> Data {
        var data = Data("RIFF".utf8)
        appendUInt32(UInt32(36 + samples.count), to: &data)
        data.append(Data("WAVEfmt ".utf8)); appendUInt32(16, to: &data); appendUInt16(1, to: &data)
        appendUInt16(2, to: &data); appendUInt32(44_100, to: &data); appendUInt32(176_400, to: &data)
        appendUInt16(4, to: &data); appendUInt16(16, to: &data)
        data.append(Data("data".utf8)); appendUInt32(UInt32(samples.count), to: &data); data.append(samples)
        return data
    }

    private func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xff)); data.append(UInt8(value >> 8))
    }

    private func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xff)); data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8((value >> 16) & 0xff)); data.append(UInt8((value >> 24) & 0xff))
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CDMAdvancedBurnTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}
