@preconcurrency import DiscRecording
import Darwin
import Foundation
import IOKit
import IOKit.storage

actor SystemOpticalDriveTransport: OpticalDriveTransport {
    func scanDrives() async -> [OpticalDrive] {
        let devices = (DRDevice.devices() ?? []).compactMap { $0 as? DRDevice }
        return devices.compactMap(Self.mapDrive).sorted { $0.displayName < $1.displayName }
    }

    func loadDisc(in drive: OpticalDrive) async throws -> DiscSnapshot {
        guard let device = DRDevice(forIORegistryEntryPath: drive.registryPath), device.isValid() else {
            throw CDMError.driveNotFound
        }
        guard let status = device.status(),
              let mediaInfo = status[DRDeviceMediaInfoKey] as? [AnyHashable: Any],
              let bsdName = mediaInfo[DRDeviceMediaBSDNameKey] as? String else {
            throw CDMError.noMedia
        }
        let mediaClass = String(describing: mediaInfo[DRDeviceMediaClassKey] ?? "")
        guard mediaClass.contains("CD") else {
            throw CDMError.unsupportedMedia(mediaClass.isEmpty ? "Unknown" : mediaClass)
        }
        let mediaType = Self.displayMediaType(mediaInfo[DRDeviceMediaTypeKey])
        let mediaDetails = try Self.cdMediaDetails(bsdName: bsdName)
        let properties = mediaDetails.properties
        guard let tocData = properties[kIOCDMediaTOCKey] as? Data else {
            throw CDMError.tocUnavailable
        }
        guard let sizeNumber = properties[kIOMediaSizeKey] as? NSNumber else {
            throw CDMError.invalidTOC("media sizeがありません")
        }
        let mediaByteSize = sizeNumber.int64Value
        let parsed = try CDTOCParser.parse(tocData)
        var snapshot = DiscSnapshot(
            drive: drive,
            bsdName: bsdName,
            mediaType: mediaType,
            sessionCount: parsed.sessionCount,
            tracks: parsed.tracks,
            leadOutLBA: parsed.leadOutLBA,
            mediaByteSize: mediaByteSize,
            tocData: tocData
        )
        snapshot = try Self.detectTrackModes(in: snapshot, partitionModes: mediaDetails.partitionModes)
        return snapshot
    }

    private static func mapDrive(_ device: DRDevice) -> OpticalDrive? {
        guard let info = device.info(),
              let registryPath = info[DRDeviceIORegistryEntryPathKey] as? String else { return nil }
        let vendor = (info[DRDeviceVendorNameKey] as? String) ?? ""
        let product = (info[DRDeviceProductNameKey] as? String) ?? ""
        let revision = (info[DRDeviceFirmwareRevisionKey] as? String) ?? ""
        let interconnect = String(describing: info[DRDevicePhysicalInterconnectKey] ?? "Unknown")
        let writeInfo = info[DRDeviceWriteCapabilitiesKey] as? [AnyHashable: Any] ?? [:]
        let writeCapabilities = DriveWriteCapabilities(
            canWriteCDR: bool(writeInfo[DRDeviceCanWriteCDRKey]),
            canWriteCDRW: bool(writeInfo[DRDeviceCanWriteCDRWKey]),
            canTestWriteCD: bool(writeInfo[DRDeviceCanTestWriteCDKey]),
            canWriteTAO: bool(writeInfo[DRDeviceCanWriteCDTAOKey]),
            canWriteSAO: bool(writeInfo[DRDeviceCanWriteCDSAOKey]),
            canWriteRaw: bool(writeInfo[DRDeviceCanWriteCDRawKey]),
            canEject: bool(info[DRDeviceLoadingMechanismCanEjectKey])
        )
        return OpticalDrive(
            id: registryPath,
            vendor: vendor,
            product: product,
            revision: revision,
            interconnect: interconnect,
            registryPath: registryPath,
            writeCapabilities: writeCapabilities
        )
    }

    private static func bool(_ value: Any?) -> Bool {
        if let value = value as? NSNumber { return value.boolValue }
        return value as? Bool ?? false
    }

    private static func displayMediaType(_ value: Any?) -> String {
        let raw = String(describing: value ?? "CD")
        if raw.contains("CDRW") { return "CD-RW" }
        if raw.contains("CDR") { return "CD-R" }
        if raw.contains("CDROM") { return "CD-ROM" }
        return "CD"
    }

    private struct CDMediaDetails {
        let properties: [String: Any]
        let partitionModes: [TrackMode]
    }

    private static func cdMediaDetails(bsdName: String) throws -> CDMediaDetails {
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching(kIOCDMediaClass),
            &iterator
        )
        guard result == KERN_SUCCESS else { throw CDMError.tocUnavailable }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            var rawProperties: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &rawProperties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let properties = rawProperties?.takeRetainedValue() as? [String: Any],
               properties[kIOBSDNameKey] as? String == bsdName {
                let modes = partitionModes(below: service)
                IOObjectRelease(service)
                return CDMediaDetails(properties: properties, partitionModes: modes)
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        throw CDMError.tocUnavailable
    }

    private static func partitionModes(below service: io_service_t) -> [TrackMode] {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            service,
            kIOServicePlane,
            IOOptionBits(kIORegistryIterateRecursively),
            &iterator
        ) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var result: [(partition: Int, mode: TrackMode)] = []
        var child = IOIteratorNext(iterator)
        while child != 0 {
            var rawProperties: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(child, &rawProperties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let properties = rawProperties?.takeRetainedValue() as? [String: Any] {
                let content = String(describing: properties[kIOMediaContentKey] ?? "")
                let mode: TrackMode?
                if content.localizedCaseInsensitiveContains("CD_DA") {
                    mode = .audio
                } else if content.localizedCaseInsensitiveContains("Mode_1") {
                    mode = .mode1
                } else if content.localizedCaseInsensitiveContains("Mode_2") {
                    mode = .mode2
                } else {
                    mode = nil
                }
                if let mode {
                    let partition = (properties["Partition ID"] as? NSNumber)?.intValue ?? result.count + 1
                    result.append((partition, mode))
                }
            }
            IOObjectRelease(child)
            child = IOIteratorNext(iterator)
        }
        return result.sorted { $0.partition < $1.partition }.map(\.mode)
    }

    private static func detectTrackModes(in snapshot: DiscSnapshot, partitionModes: [TrackMode]) throws -> DiscSnapshot {
        var tracks = snapshot.tracks
        guard tracks.contains(where: { $0.mode == .dataUnknown }) else { return snapshot }

        let unknownIndices = tracks.indices.filter { tracks[$0].mode == .dataUnknown }
        let dataPartitionModes = partitionModes.filter { $0 != .audio && $0 != .dataUnknown }
        if dataPartitionModes.count == unknownIndices.count {
            for (trackIndex, mode) in zip(unknownIndices, dataPartitionModes) {
                tracks[trackIndex].mode = mode
            }
        }

        guard tracks.contains(where: { $0.mode == .dataUnknown }) else {
            return replacingTracks(in: snapshot, with: tracks)
        }

        let descriptor = open(snapshot.rawDeviceURL.path, O_RDONLY)
        guard descriptor >= 0 else { return snapshot }
        defer { close(descriptor) }

        for index in tracks.indices where tracks[index].mode == .dataUnknown {
            var detected: TrackMode = .dataUnknown
            for delta in 0..<16 {
                let lba = tracks[index].startLBA + Int64(delta)
                var bytes = [UInt8](repeating: 0, count: Int(CDConstants.rawSectorSize))
                let count = bytes.withUnsafeMutableBytes { rawBuffer in
                    pread(descriptor, rawBuffer.baseAddress, rawBuffer.count, off_t(lba * CDConstants.rawSectorSize))
                }
                if count == bytes.count {
                    detected = SectorModeDetector.detect(in: Data(bytes), isDataTrack: true)
                    if detected != .dataUnknown { break }
                }
            }
            tracks[index].mode = detected
        }

        return replacingTracks(in: snapshot, with: tracks)
    }

    private static func replacingTracks(in snapshot: DiscSnapshot, with tracks: [DiscTrack]) -> DiscSnapshot {
        DiscSnapshot(
            drive: snapshot.drive,
            bsdName: snapshot.bsdName,
            mediaType: snapshot.mediaType,
            sessionCount: snapshot.sessionCount,
            tracks: tracks,
            leadOutLBA: snapshot.leadOutLBA,
            mediaByteSize: snapshot.mediaByteSize,
            tocData: snapshot.tocData
        )
    }
}
