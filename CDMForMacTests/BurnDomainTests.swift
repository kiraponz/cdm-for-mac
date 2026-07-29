import XCTest
@testable import CDMForMac

final class BurnDomainTests: XCTestCase {
    func testParsesMixedModeCueWithPregapIndex() throws {
        let cue = """
        FILE "Disc.img" BINARY
          TRACK 01 AUDIO
            INDEX 01 00:00:00
          TRACK 02 MODE2/2352
            INDEX 00 03:00:00
            INDEX 01 03:02:00
        """
        let document = try CueDocument.parse(cue)
        XCTAssertEqual(document.dataFileName, "Disc.img")
        XCTAssertEqual(document.tracks.count, 2)
        XCTAssertEqual(document.tracks[0].mode, .audio)
        XCTAssertEqual(document.tracks[1].mode, .mode2)
        XCTAssertEqual(document.tracks[1].indices[0].frameOffset, 13_500)
        XCTAssertEqual(document.tracks[1].index01, 13_650)
    }

    func testRejectsMultipleFilesAndUnsafeRelativePaths() {
        XCTAssertThrowsError(try CueDocument.parse("""
        FILE "a.img" BINARY
        FILE "b.img" BINARY
        TRACK 01 AUDIO
        INDEX 01 00:00:00
        """))
        XCTAssertThrowsError(try CueDocument.parse("""
        FILE "../a.img" BINARY
        TRACK 01 AUDIO
        INDEX 01 00:00:00
        """))
    }

    func testRejectsUnsupportedAndNonSequentialTracks() {
        XCTAssertThrowsError(try CueDocument.parse("""
        FILE "a.img" BINARY
        TRACK 01 MODE1/2048
        INDEX 01 00:00:00
        """))
        XCTAssertThrowsError(try CueDocument.parse("""
        FILE "a.img" BINARY
        TRACK 01 AUDIO
        INDEX 01 00:00:00
        INDEX 01 00:00:01
        """))
        XCTAssertThrowsError(try CueDocument.parse("""
        FILE "a.img" BINARY
        TRACK 02 AUDIO
        INDEX 01 00:00:00
        """))
    }

    func testCuePreflightChecksDataAndAlignment() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cueURL = directory.appendingPathComponent("Disc.cue")
        let imageURL = directory.appendingPathComponent("Disc.img")
        try Data(repeating: 0, count: 2_352 * 10).write(to: imageURL)
        try "FILE \"Disc.img\" BINARY\nTRACK 01 MODE1/2352\nINDEX 01 00:00:00\n"
            .write(to: cueURL, atomically: true, encoding: .utf8)

        let plan = try BurnImagePlan.inspect(url: cueURL)
        XCTAssertEqual(plan.kind, .cue)
        XCTAssertEqual(plan.dataURL, imageURL)
        XCTAssertEqual(plan.requiredBlocks, 10)
        XCTAssertEqual(plan.trackCount, 1)

        try Data(repeating: 0, count: 2_353).write(to: imageURL)
        XCTAssertThrowsError(try BurnImagePlan.inspect(url: cueURL)) { error in
            XCTAssertEqual(error as? CDMError, .invalidSectorAlignment(2_353))
        }
    }

    func testISOPreflightRequires2048ByteSectors() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let isoURL = directory.appendingPathComponent("Disc.iso")
        try Data(repeating: 0, count: 2_048 * 20).write(to: isoURL)
        let plan = try BurnImagePlan.inspect(url: isoURL)
        XCTAssertEqual(plan.kind, .iso)
        XCTAssertEqual(plan.requiredBlocks, 20)

        try Data(repeating: 0, count: 2_049).write(to: isoURL)
        XCTAssertThrowsError(try BurnImagePlan.inspect(url: isoURL))
    }

    @MainActor
    func testBurnSettingsPersistence() {
        let suite = "BurnDomainTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = BurnSettingsStore(defaults: defaults)
        let expected = BurnSettings(
            requestedSpeedKB: 1_764,
            verify: false,
            testWrite: true,
            underrunProtection: false,
            ejectWhenFinished: false,
            strategy: .sao,
            appendSession: true,
            leaveAppendable: true
        )
        store.save(expected)
        XCTAssertEqual(BurnSettingsStore(defaults: defaults).settings, expected)
    }

    private func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CDMForMacTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}
