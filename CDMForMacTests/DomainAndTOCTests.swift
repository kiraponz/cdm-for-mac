import XCTest
@testable import CDMForMac

final class DomainAndTOCTests: XCTestCase {
    func testMSFAndLBAConversions() {
        XCTAssertEqual(MSFAddress(minute: 0, second: 2, frame: 0).lba, 0)
        XCTAssertEqual(MSFAddress(lba: 0), MSFAddress(minute: 0, second: 2, frame: 0))
        XCTAssertEqual(MSFAddress(lba: 75), MSFAddress(minute: 0, second: 3, frame: 0))
        XCTAssertEqual(MSFAddress(durationFrames: 4_500), MSFAddress(minute: 1, second: 0, frame: 0))
    }

    func testParsesCurrentStyleRawTOC() throws {
        let bytes: [UInt8] = [
            0x00, 0x2e, 0x01, 0x01,
            0x01, 0x16, 0x00, 0xa0, 0x00, 0x00, 0x00, 0x00, 0x01, 0x20, 0x00,
            0x01, 0x16, 0x00, 0xa1, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00,
            0x01, 0x16, 0x00, 0xa2, 0x00, 0x00, 0x00, 0x00, 0x3a, 0x34, 0x25,
            0x01, 0x16, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00
        ]
        let toc = try CDTOCParser.parse(Data(bytes))
        XCTAssertEqual(toc.sessionCount, 1)
        XCTAssertEqual(toc.tracks.count, 1)
        XCTAssertEqual(toc.tracks[0].number, 1)
        XCTAssertEqual(toc.tracks[0].mode, .dataUnknown)
        XCTAssertEqual(toc.tracks[0].startLBA, 0)
        XCTAssertEqual(toc.leadOutLBA, 264_787)
        XCTAssertEqual(toc.tracks[0].endLBA, 264_787)
    }

    func testParsesMixedModeTracks() throws {
        let data = makeTOC(
            sessions: 1...1,
            descriptors: [
                descriptor(session: 1, control: 0x00, point: 1, p: (0, 2, 0)),
                descriptor(session: 1, control: 0x04, point: 2, p: (3, 0, 0)),
                descriptor(session: 1, control: 0x00, point: 0xA2, p: (5, 0, 0))
            ]
        )
        let toc = try CDTOCParser.parse(data)
        XCTAssertEqual(toc.tracks.map(\.mode), [.audio, .dataUnknown])
        XCTAssertEqual(toc.tracks[0].endLBA, toc.tracks[1].startLBA)
        XCTAssertEqual(toc.leadOutLBA, MSFAddress(minute: 5, second: 0, frame: 0).lba)
    }

    func testParsesAudioTrackFlags() throws {
        let data = makeTOC(
            sessions: 1...1,
            descriptors: [
                descriptor(session: 1, control: 0x03, point: 1, p: (0, 2, 0)),
                descriptor(session: 1, control: 0x00, point: 0xA2, p: (1, 0, 0))
            ]
        )
        let track = try XCTUnwrap(CDTOCParser.parse(data).tracks.first)
        XCTAssertEqual(track.digitalCopyPermitted, true)
        XCTAssertEqual(track.preEmphasis, true)
    }

    func testSectorModeDetection() {
        var mode1 = Data(repeating: 0, count: 2_352)
        mode1.replaceSubrange(0..<12, with: [0x00] + Array(repeating: 0xff, count: 10) + [0x00])
        mode1[15] = 1
        XCTAssertEqual(SectorModeDetector.detect(in: mode1, isDataTrack: true), .mode1)

        var mode2 = mode1
        mode2[15] = 2
        XCTAssertEqual(SectorModeDetector.detect(in: mode2, isDataTrack: true), .mode2)
        XCTAssertEqual(SectorModeDetector.detect(in: Data(repeating: 0, count: 2_352), isDataTrack: true), .dataUnknown)
        XCTAssertEqual(SectorModeDetector.detect(in: Data(), isDataTrack: false), .audio)
    }

    func testCueSheetGeneration() throws {
        let drive = testDrive()
        let snapshot = DiscSnapshot(
            drive: drive,
            bsdName: "disk9",
            mediaType: "CD-ROM",
            sessionCount: 1,
            tracks: [
                DiscTrack(session: 1, number: 1, mode: .audio, startLBA: 0, endLBA: 4_500, digitalCopyPermitted: false, preEmphasis: false),
                DiscTrack(session: 1, number: 2, mode: .mode1, startLBA: 4_500, endLBA: 9_000, digitalCopyPermitted: nil, preEmphasis: nil)
            ],
            leadOutLBA: 9_000,
            mediaByteSize: 9_000 * 2_352,
            tocData: Data([1, 2, 3])
        )
        let cue = try CueSheetGenerator.make(snapshot: snapshot, imageFileName: "disc.img")
        XCTAssertEqual(
            cue,
            "FILE \"disc.img\" BINARY\n  TRACK 01 AUDIO\n    INDEX 01 00:00:00\n  TRACK 02 MODE1/2352\n    INDEX 01 01:00:00\n"
        )
    }

    func testCueSheetRejectsUnrepresentableFileName() {
        let snapshot = DiscSnapshot(
            drive: testDrive(),
            bsdName: "disk9",
            mediaType: "CD-ROM",
            sessionCount: 1,
            tracks: [DiscTrack(session: 1, number: 1, mode: .audio, startLBA: 0, endLBA: 75, digitalCopyPermitted: false, preEmphasis: false)],
            leadOutLBA: 75,
            mediaByteSize: 75 * 2_352,
            tocData: Data([1])
        )
        XCTAssertThrowsError(try CueSheetGenerator.make(snapshot: snapshot, imageFileName: "bad\"name.img")) { error in
            XCTAssertEqual(error as? CDMError, .invalidImageName)
        }
    }

    private func makeTOC(sessions: ClosedRange<UInt8>, descriptors: [[UInt8]]) -> Data {
        let length = 2 + descriptors.count * 11
        return Data([UInt8(length >> 8), UInt8(length & 0xff), sessions.lowerBound, sessions.upperBound] + descriptors.flatMap { $0 })
    }

    private func descriptor(session: UInt8, control: UInt8, point: UInt8, p: (UInt8, UInt8, UInt8)) -> [UInt8] {
        [session, 0x10 | control, 0, point, 0, 0, 0, 0, p.0, p.1, p.2]
    }
}

func testDrive() -> OpticalDrive {
    OpticalDrive(id: "test", vendor: "Test", product: "Drive", revision: "1", interconnect: "Virtual", registryPath: "test")
}
