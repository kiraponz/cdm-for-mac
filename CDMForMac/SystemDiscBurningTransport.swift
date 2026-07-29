@preconcurrency import DiscRecording
import Foundation

@MainActor
protocol DiscBurningTransport: AnyObject {
    func inspectDrive(_ drive: OpticalDrive) throws -> DriveInspection
    func inspectMedia(in drive: OpticalDrive) throws -> BurnMediaSnapshot
    func burn(
        plan: BurnImagePlan,
        to drive: OpticalDrive,
        settings: BurnSettings,
        progress: @escaping @MainActor (BurnProgress) -> Void
    ) async throws
    func erase(
        drive: OpticalDrive,
        type: DiscEraseType,
        progress: @escaping @MainActor (BurnProgress) -> Void
    ) async throws
    func eject(drive: OpticalDrive) -> Bool
    func openTray(drive: OpticalDrive) -> Bool
    func closeTray(drive: OpticalDrive) -> Bool
}

@MainActor
final class SystemDiscBurningTransport: DiscBurningTransport {
    func inspectDrive(_ drive: OpticalDrive) throws -> DriveInspection {
        let device = try resolve(drive)
        let info = device.info() ?? [:]
        let status = device.status() ?? [:]
        let writeInfo = info[DRDeviceWriteCapabilitiesKey] as? [AnyHashable: Any] ?? [:]
        let mediaInfo = status[DRDeviceMediaInfoKey] as? [AnyHashable: Any]
        return DriveInspection(
            drive: drive,
            supportLevel: String(describing: info[DRDeviceSupportLevelKey] ?? "Unknown"),
            interconnectLocation: String(describing: info[DRDevicePhysicalInterconnectLocationKey] ?? "Unknown"),
            writeBufferBytes: number(info[DRDeviceWriteBufferSizeKey])?.int64Value ?? 0,
            canOpenTray: bool(info[DRDeviceLoadingMechanismCanOpenKey]),
            canCloseTray: bool(info[DRDeviceLoadingMechanismCanInjectKey]),
            isBusy: bool(status[DRDeviceIsBusyKey]),
            isTrayOpen: bool(status[DRDeviceIsTrayOpenKey]),
            mediaState: String(describing: status[DRDeviceMediaStateKey] ?? "None"),
            maximumWriteSpeedKB: number(status[DRDeviceMaximumWriteSpeedKey])?.doubleValue,
            currentWriteSpeedKB: number(status[DRDeviceCurrentWriteSpeedKey])?.doubleValue,
            mediaType: mediaInfo.map { Self.displayMediaType($0[DRDeviceMediaTypeKey]) },
            mediaIsBlank: optionalBool(mediaInfo?[DRDeviceMediaIsBlankKey]),
            mediaIsAppendable: optionalBool(mediaInfo?[DRDeviceMediaIsAppendableKey]),
            mediaIsErasable: optionalBool(mediaInfo?[DRDeviceMediaIsErasableKey]),
            mediaIsOverwritable: optionalBool(mediaInfo?[DRDeviceMediaIsOverwritableKey]),
            mediaBlocksFree: number(mediaInfo?[DRDeviceMediaBlocksFreeKey])?.int64Value,
            mediaBlocksUsed: number(mediaInfo?[DRDeviceMediaBlocksUsedKey])?.int64Value,
            mediaTrackCount: number(mediaInfo?[DRDeviceMediaTrackCountKey])?.intValue,
            mediaSessionCount: number(mediaInfo?[DRDeviceMediaSessionCountKey])?.intValue,
            canWriteCDText: bool(writeInfo[DRDeviceCanWriteCDTextKey]),
            canWriteIndexPoints: bool(writeInfo[DRDeviceCanWriteIndexPointsKey]),
            canWriteISRC: bool(writeInfo[DRDeviceCanWriteISRCKey]),
            canUnderrunProtectCD: bool(writeInfo[DRDeviceCanUnderrunProtectCDKey])
        )
    }

    func inspectMedia(in drive: OpticalDrive) throws -> BurnMediaSnapshot {
        guard drive.writeCapabilities.canWriteCD else { throw CDMError.burnUnsupported }
        let device = try resolve(drive)
        guard let status = device.status(),
              let mediaInfo = status[DRDeviceMediaInfoKey] as? [AnyHashable: Any] else {
            throw CDMError.noMedia
        }
        let mediaClass = String(describing: mediaInfo[DRDeviceMediaClassKey] ?? "")
        guard mediaClass.contains("CD") else {
            throw CDMError.unsupportedMedia(mediaClass.isEmpty ? "Unknown" : mediaClass)
        }
        let speeds = (status[DRDeviceBurnSpeedsKey] as? [NSNumber])?.map(\.doubleValue).sorted() ?? []
        return BurnMediaSnapshot(
            mediaType: Self.displayMediaType(mediaInfo[DRDeviceMediaTypeKey]),
            isBlank: (mediaInfo[DRDeviceMediaIsBlankKey] as? NSNumber)?.boolValue ?? false,
            isErasable: (mediaInfo[DRDeviceMediaIsErasableKey] as? NSNumber)?.boolValue ?? false,
            isOverwritable: (mediaInfo[DRDeviceMediaIsOverwritableKey] as? NSNumber)?.boolValue ?? false,
            isAppendable: (mediaInfo[DRDeviceMediaIsAppendableKey] as? NSNumber)?.boolValue ?? false,
            freeBlocks: (mediaInfo[DRDeviceMediaBlocksFreeKey] as? NSNumber)?.int64Value ?? 0,
            burnSpeedsKB: speeds
        )
    }

    func burn(
        plan: BurnImagePlan,
        to drive: OpticalDrive,
        settings: BurnSettings,
        progress: @escaping @MainActor (BurnProgress) -> Void
    ) async throws {
        let media = try inspectMedia(in: drive)
        if settings.appendSession {
            guard !media.isBlank, media.isAppendable else { throw CDMError.appendUnsupported }
        } else {
            guard media.isBlank else { throw CDMError.blankMediaRequired }
        }
        let requiredWithMargin = plan.requiredBlocks + 300
        guard media.freeBlocks == 0 || media.freeBlocks >= requiredWithMargin else {
            throw CDMError.burnCapacityInsufficient(required: requiredWithMargin, available: media.freeBlocks)
        }
        guard !settings.testWrite || drive.writeCapabilities.canTestWriteCD else {
            throw CDMError.burnFailed("このドライブはテスト書込みに対応していません")
        }
        let device = try resolve(drive)
        let layout = try makeLayout(plan: plan, drive: drive)
        guard let burn = DRBurn(for: device) else {
            throw CDMError.burnFailed("書込み処理を初期化できません")
        }
        var properties: [AnyHashable: Any] = [
            DRBurnVerifyDiscKey: NSNumber(value: settings.verify && !settings.testWrite),
            DRBurnTestingKey: NSNumber(value: settings.testWrite),
            DRBurnUnderrunProtectionKey: NSNumber(value: settings.underrunProtection),
            DRBurnCompletionActionKey: settings.ejectWhenFinished ? DRBurnCompletionActionEject : DRBurnCompletionActionMount
        ]
        properties[DRBurnOverwriteDiscKey] = NSNumber(value: !settings.appendSession)
        properties[DRBurnAppendableKey] = NSNumber(value: settings.leaveAppendable)
        if let cdText = plan.cdText {
            guard try inspectDrive(drive).canWriteCDText else {
                throw CDMError.burnFailed("このドライブはCD-TEXT書込みに対応していません")
            }
            properties[DRCDTextKey] = try makeCDTextBlock(cdText)
        }
        if let speed = settings.requestedSpeedKB { properties[DRBurnRequestedSpeedKey] = NSNumber(value: speed) }
        switch settings.strategy {
        case .automatic: break
        case .sao:
            guard drive.writeCapabilities.canWriteSAO else { throw CDMError.burnFailed("SAOに対応していません") }
            properties[DRBurnStrategyKey] = DRBurnStrategyCDSAO
            properties[DRBurnStrategyIsRequiredKey] = true
        case .tao:
            guard drive.writeCapabilities.canWriteTAO else { throw CDMError.burnFailed("TAOに対応していません") }
            properties[DRBurnStrategyKey] = DRBurnStrategyCDTAO
            properties[DRBurnStrategyIsRequiredKey] = true
        }
        if plan.kind == .advanced {
            guard drive.writeCapabilities.canWriteRaw else { throw CDMError.rawSubchannelWriteUnsupported }
            properties[DRBurnStrategyKey] = DRBurnStrategyCDSAO
            properties[DRBurnStrategyIsRequiredKey] = true
        }
        burn.setProperties(properties)
        progress(BurnProgress(phase: .preparing, fraction: 0, currentTrack: nil, totalTracks: plan.trackCount, speedX: nil))
        burn.writeLayout(layout)

        while true {
            if Task.isCancelled {
                burn.abort()
                throw CancellationError()
            }
            let status = burn.status() ?? [:]
            let mapped = Self.progress(from: status, fallbackTrackCount: plan.trackCount)
            progress(mapped)
            switch mapped.phase {
            case .done: return
            case .failed: throw CDMError.burnFailed(Self.errorMessage(from: status))
            default: break
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private func makeLayout(plan: BurnImagePlan, drive: OpticalDrive) throws -> Any {
        if let advanced = plan.advancedImage {
            guard drive.writeCapabilities.canWriteRaw else { throw CDMError.rawSubchannelWriteUnsupported }
            guard let subchannel = advanced.subchannelURL else { throw CDMError.rawSubchannelWriteUnsupported }
            let tracks: [[String: Any]] = advanced.manifest.tracks.map {
                ["session": $0.session, "mode": $0.mode, "startLBA": $0.startLBA, "endLBA": $0.endLBA]
            }
            var bridgeError: NSError?
            guard let layout = CDMCreateAdvancedBurnLayout(
                advanced.imageURL.path, subchannel.path, tracks, &bridgeError
            ) else {
                throw CDMError.burnFailed(bridgeError?.localizedDescription ?? "raw subchannel layoutを作成できません")
            }
            return layout
        }
        guard let layout = DRBurn.layout(forImageFile: plan.layoutURL.path) else {
            throw CDMError.burnFailed("DiscRecordingが入力イメージを解釈できません")
        }
        return layout
    }

    private func makeCDTextBlock(_ metadata: CDTextMetadata) throws -> Any {
        let data = try JSONEncoder().encode(metadata)
        guard let dictionary = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CDMError.invalidCDText("内部データを変換できません")
        }
        var bridgeError: NSError?
        guard let block = CDMCreateCDTextBlock(dictionary, &bridgeError) else {
            throw CDMError.invalidCDText(bridgeError?.localizedDescription ?? "DiscRecording blockを生成できません")
        }
        return block
    }

    func erase(
        drive: OpticalDrive,
        type: DiscEraseType,
        progress: @escaping @MainActor (BurnProgress) -> Void
    ) async throws {
        let media = try inspectMedia(in: drive)
        guard media.isErasable else { throw CDMError.eraseUnsupported }
        let device = try resolve(drive)
        guard let erase = DRErase(for: device) else {
            throw CDMError.eraseFailed("消去処理を初期化できません")
        }
        erase.setEraseType(type == .quick ? DREraseTypeQuick : DREraseTypeComplete)
        progress(BurnProgress(phase: .preparing, fraction: 0, currentTrack: nil, totalTracks: nil, speedX: nil))
        erase.start()
        while true {
            let status = erase.status() ?? [:]
            let mapped = Self.progress(from: status, fallbackTrackCount: nil)
            progress(mapped.phase == .writing ? BurnProgress(
                phase: .erasing, fraction: mapped.fraction, currentTrack: nil, totalTracks: nil, speedX: nil
            ) : mapped)
            switch mapped.phase {
            case .done: return
            case .failed: throw CDMError.eraseFailed(Self.errorMessage(from: status))
            default: break
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    func eject(drive: OpticalDrive) -> Bool {
        guard let device = DRDevice(forIORegistryEntryPath: drive.registryPath), device.isValid() else { return false }
        return device.ejectMedia()
    }

    func openTray(drive: OpticalDrive) -> Bool {
        guard let device = DRDevice(forIORegistryEntryPath: drive.registryPath), device.isValid() else { return false }
        return device.openTray()
    }

    func closeTray(drive: OpticalDrive) -> Bool {
        guard let device = DRDevice(forIORegistryEntryPath: drive.registryPath), device.isValid() else { return false }
        return device.closeTray()
    }

    private func resolve(_ drive: OpticalDrive) throws -> DRDevice {
        guard let device = DRDevice(forIORegistryEntryPath: drive.registryPath), device.isValid() else {
            throw CDMError.driveNotFound
        }
        return device
    }

    private static func progress(from status: [AnyHashable: Any], fallbackTrackCount: Int?) -> BurnProgress {
        let state = status[DRStatusStateKey] as? String
        let phase: BurnPhase
        switch state {
        case DRStatusStatePreparing: phase = .preparing
        case DRStatusStateSessionOpen: phase = .openingSession
        case DRStatusStateTrackOpen: phase = .openingTrack
        case DRStatusStateTrackWrite: phase = .writing
        case DRStatusStateTrackClose: phase = .closingTrack
        case DRStatusStateSessionClose: phase = .closingSession
        case DRStatusStateFinishing: phase = .finishing
        case DRStatusStateVerifying: phase = .verifying
        case DRStatusStateErasing: phase = .erasing
        case DRStatusStateDone: phase = .done
        case DRStatusStateFailed: phase = .failed
        default: phase = .preparing
        }
        let details = status[DRStatusProgressInfoKey] as? [AnyHashable: Any]
        return BurnProgress(
            phase: phase,
            fraction: min(max((status[DRStatusPercentCompleteKey] as? NSNumber)?.doubleValue ?? 0, 0), 1),
            currentTrack: (status[DRStatusCurrentTrackKey] as? NSNumber)?.intValue,
            totalTracks: (status[DRStatusTotalTracksKey] as? NSNumber)?.intValue ?? fallbackTrackCount,
            speedX: (details?[DRStatusProgressCurrentXFactor] as? NSNumber)?.doubleValue
        )
    }

    private static func errorMessage(from status: [AnyHashable: Any]) -> String {
        guard let error = status[DRErrorStatusKey] as? [AnyHashable: Any] else { return "原因不明" }
        let parts = [
            error[DRErrorStatusErrorStringKey] as? String,
            error[DRErrorStatusErrorInfoStringKey] as? String,
            error[DRErrorStatusSenseCodeStringKey] as? String,
            error[DRErrorStatusAdditionalSenseStringKey] as? String
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? "DiscRecording error \((error[DRErrorStatusErrorKey] as? NSNumber)?.intValue ?? -1)" : parts.joined(separator: " / ")
    }

    private static func displayMediaType(_ value: Any?) -> String {
        let raw = String(describing: value ?? "CD")
        if raw.contains("CDRW") { return "CD-RW" }
        if raw.contains("CDR") { return "CD-R" }
        if raw.contains("CDROM") { return "CD-ROM" }
        return "CD"
    }

    private func bool(_ value: Any?) -> Bool { Self.optionalBool(value) ?? false }
    private func optionalBool(_ value: Any?) -> Bool? { Self.optionalBool(value) }
    private func number(_ value: Any?) -> NSNumber? { value as? NSNumber }

    private static func optionalBool(_ value: Any?) -> Bool? {
        if let number = value as? NSNumber { return number.boolValue }
        return value as? Bool
    }
}
