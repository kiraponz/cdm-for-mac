import Foundation

enum TOCExportFormat: String, CaseIterable, Sendable {
    case text = "txt"
    case csv
    case html
    case cue

    var displayName: String {
        switch self {
        case .text: "テキスト"
        case .csv: "CSV"
        case .html: "HTML"
        case .cue: "CUE"
        }
    }
}

enum TOCExporter {
    static func data(
        for snapshot: DiscSnapshot,
        format: TOCExportFormat,
        outputFileName: String
    ) throws -> Data {
        let string: String
        switch format {
        case .text:
            string = text(snapshot)
        case .csv:
            string = csv(snapshot)
        case .html:
            string = html(snapshot)
        case .cue:
            let imageName = URL(fileURLWithPath: outputFileName)
                .deletingPathExtension().lastPathComponent + ".img"
            string = try CueSheetGenerator.make(snapshot: snapshot, imageFileName: imageName)
        }
        guard let result = string.data(using: .utf8) else {
            throw CDMError.writeFailed("UTF-8へ変換できません")
        }
        return result
    }

    private static func text(_ snapshot: DiscSnapshot) -> String {
        var lines = [
            "CDM for Mac TOC",
            "Drive: \(snapshot.drive.displayName)",
            "Media: \(snapshot.mediaType)",
            "Sessions: \(snapshot.sessionCount)",
            "",
            "Session/Track\tType\tStart\tLength\tPregap\tSize\tDigital Copy\tEmphasis"
        ]
        lines.append(contentsOf: snapshot.tracks.map { track in
            [
                "\(track.session)/\(track.number)", track.mode.displayName,
                track.startMSF.dottedDescription, track.lengthMSF.dottedDescription,
                "--:--.--", "\(track.byteSize)", flag(track.digitalCopyPermitted),
                track.preEmphasis == true ? "50/15" : flag(track.preEmphasis)
            ].joined(separator: "\t")
        })
        lines.append("")
        lines.append("Total: \(MSFAddress(durationFrames: snapshot.totalFrames).dottedDescription) / \(snapshot.totalBytes) bytes")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func csv(_ snapshot: DiscSnapshot) -> String {
        var rows = [["Session", "Track", "Type", "Start", "Length", "Pregap", "Size (bytes)", "Digital Copy", "Emphasis"]]
        rows.append(contentsOf: snapshot.tracks.map { track in
            [
                String(track.session), String(track.number), track.mode.displayName,
                track.startMSF.dottedDescription, track.lengthMSF.dottedDescription,
                "--:--.--", String(track.byteSize), flag(track.digitalCopyPermitted),
                track.preEmphasis == true ? "50/15" : flag(track.preEmphasis)
            ]
        })
        rows.append(["", "", "Total", "", MSFAddress(durationFrames: snapshot.totalFrames).dottedDescription, "", String(snapshot.totalBytes), "", ""])
        return rows.map { $0.map(csvField).joined(separator: ",") }.joined(separator: "\n") + "\n"
    }

    private static func html(_ snapshot: DiscSnapshot) -> String {
        let body = snapshot.tracks.map { track in
            "<tr><td>\(track.session)</td><td>\(track.number)</td><td>\(escape(track.mode.displayName))</td>" +
            "<td>\(track.startMSF.dottedDescription)</td><td>\(track.lengthMSF.dottedDescription)</td>" +
            "<td>--:--.--</td><td>\(track.byteSize)</td><td>\(escape(flag(track.digitalCopyPermitted)))</td>" +
            "<td>\(escape(track.preEmphasis == true ? "50/15" : flag(track.preEmphasis)))</td></tr>"
        }.joined(separator: "\n")
        return """
        <!doctype html>
        <html lang="ja"><head><meta charset="utf-8"><title>CDM for Mac TOC</title>
        <style>body{font-family:-apple-system,sans-serif;margin:2em}table{border-collapse:collapse}th,td{border:1px solid #aaa;padding:.35em .6em;text-align:left}th{background:#eee}</style></head>
        <body><h1>CDM for Mac TOC</h1><p>Drive: \(escape(snapshot.drive.displayName))<br>Media: \(escape(snapshot.mediaType))<br>Sessions: \(snapshot.sessionCount)</p>
        <table><thead><tr><th>Session</th><th>Track</th><th>Type</th><th>Start</th><th>Length</th><th>Pregap</th><th>Size (bytes)</th><th>Digital Copy</th><th>Emphasis</th></tr></thead>
        <tbody>\(body)</tbody></table>
        <p>Total: \(MSFAddress(durationFrames: snapshot.totalFrames).dottedDescription) / \(snapshot.totalBytes) bytes</p></body></html>
        """ + "\n"
    }

    private static func flag(_ value: Bool?) -> String {
        guard let value else { return "----" }
        return value ? "あり" : "なし"
    }

    private static func csvField(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}
