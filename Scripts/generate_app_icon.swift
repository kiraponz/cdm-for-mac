#!/usr/bin/env swift

import AppKit
import Foundation

guard CommandLine.arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: generate_app_icon.swift source.ico output.iconset\n".utf8))
    exit(2)
}

let sourceURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outputURL = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let conversionDirectory = FileManager.default.temporaryDirectory
    .appendingPathComponent("CDMIcon-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: conversionDirectory, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: conversionDirectory) }
let sourcePNG = conversionDirectory.appendingPathComponent("source.png")
let converter = Process()
converter.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
converter.arguments = ["-s", "format", "png", sourceURL.path, "--out", sourcePNG.path]
converter.standardOutput = FileHandle.nullDevice
converter.standardError = FileHandle.nullDevice
try converter.run()
converter.waitUntilExit()
guard converter.terminationStatus == 0,
      let sourceData = try? Data(contentsOf: sourcePNG),
      let source = NSBitmapImageRep(data: sourceData),
      source.bitsPerSample == 8, source.samplesPerPixel == 4,
      !source.isPlanar, let sourceBytes = source.bitmapData else {
    FileHandle.standardError.write(Data("cannot decode \(sourceURL.path)\n".utf8))
    exit(1)
}

try? FileManager.default.removeItem(at: outputURL)
try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)

let outputs: [(name: String, pixels: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1_024)
]

guard let corrected = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: source.pixelsWide,
    pixelsHigh: source.pixelsHigh,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bitmapFormat: .alphaNonpremultiplied,
    bytesPerRow: source.pixelsWide * 4,
    bitsPerPixel: 32
), let correctedBytes = corrected.bitmapData else { exit(1) }

// The original 4-bit ICO is decoded with visible alpha values in the range
// 1...16 instead of 255. Preserve its transparency mask and RGB values, but
// make every visible source pixel fully opaque.
let alphaFirst = source.bitmapFormat.contains(.alphaFirst)
let sourceAlpha = alphaFirst ? 0 : 3
let sourceRed = alphaFirst ? 1 : 0
let sourceGreen = alphaFirst ? 2 : 1
let sourceBlue = alphaFirst ? 3 : 2
for y in 0..<source.pixelsHigh {
    for x in 0..<source.pixelsWide {
        let sourceOffset = y * source.bytesPerRow + x * 4
        let targetOffset = y * corrected.bytesPerRow + x * 4
        correctedBytes[targetOffset] = sourceBytes[sourceOffset + sourceRed]
        correctedBytes[targetOffset + 1] = sourceBytes[sourceOffset + sourceGreen]
        correctedBytes[targetOffset + 2] = sourceBytes[sourceOffset + sourceBlue]
        correctedBytes[targetOffset + 3] = sourceBytes[sourceOffset + sourceAlpha] == 0 ? 0 : 255
    }
}
guard let correctedPNG = corrected.representation(using: .png, properties: [:]) else { exit(1) }
let correctedURL = conversionDirectory.appendingPathComponent("corrected.png")
try correctedPNG.write(to: correctedURL)

// Use the system image scaler after alpha correction so the low-resolution
// original remains recognisable without producing jagged Finder/Dock edges.
for output in outputs {
    let scaler = Process()
    scaler.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
    scaler.arguments = [
        "-z", String(output.pixels), String(output.pixels),
        correctedURL.path, "--out", outputURL.appendingPathComponent(output.name).path
    ]
    scaler.standardOutput = FileHandle.nullDevice
    scaler.standardError = FileHandle.nullDevice
    try scaler.run()
    scaler.waitUntilExit()
    guard scaler.terminationStatus == 0 else { exit(1) }
}
