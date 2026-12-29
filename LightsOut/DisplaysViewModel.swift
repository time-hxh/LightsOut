//
//  DisplaysViewModel.swift
//  BlackoutTest

import AppKit
import CoreGraphics
import IOKit
import SwiftUI

@_silgen_name("CGSConfigureDisplayEnabled")
func CGSConfigureDisplayEnabled(_ cid: CGDisplayConfigRef, _ display: UInt32, _ enabled: Bool) -> Int

@_silgen_name("CGSGetDisplayList")
func CGSGetDisplayList(_ maxDisplays: UInt32, _ displays: UnsafeMutablePointer<CGDirectDisplayID>?, _ displayCount: UnsafeMutablePointer<UInt32>?) -> Int32

private typealias CoreDisplayCreateInfoDictionaryFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?

private let coreDisplayCreateInfoDictionary: CoreDisplayCreateInfoDictionaryFn? = {
    guard let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
          let sym = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary") else {
        return nil
    }
    return unsafeBitCast(sym, to: CoreDisplayCreateInfoDictionaryFn.self)
}()

class DisplaysViewModel: ObservableObject {
    @Published var displays: [DisplayInfo] = []
    private var gammaService = GammaUpdateService()
    private var arrengementCache = DisplayArrangementCacheService()
    private var isRecovering = false
    private var reconfigurationWorkItem: DispatchWorkItem?
    private var followupCheckWorkItem: DispatchWorkItem?
    private var safetyWatchdogTimer: Timer?
    private var lastUsableActiveIDs: Set<CGDirectDisplayID> = []
    private var notificationObservers: [NSObjectProtocol] = []
    
    // Keep a strong reference so the C callback can safely reach us
    private static var sharedInstance: DisplaysViewModel?
    
    init() {
        DisplaysViewModel.sharedInstance = self
        fetchDisplays()
        registerDisplayReconfigurationCallback()
        registerSystemNotifications()
        Self.logEvent("init: \(Self.describeDisplaySnapshot())")
    }
    
    deinit {
        reconfigurationWorkItem?.cancel()
        followupCheckWorkItem?.cancel()
        safetyWatchdogTimer?.invalidate()
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        unregisterDisplayReconfigurationCallback()
        if DisplaysViewModel.sharedInstance === self {
            DisplaysViewModel.sharedInstance = nil
        }
    }
    
    // MARK: - Display list
    
    func fetchDisplays() {
        print("Fetching displays.")
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        var activeDisplays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        if displayCount > 0 {
            CGGetActiveDisplayList(displayCount, &activeDisplays, &displayCount)
        }
        let activeSet = Set(activeDisplays)
        
        var allCount: UInt32 = 0
        var allDisplays = [CGDirectDisplayID](repeating: 0, count: 32)
        if CGSGetDisplayList(32, &allDisplays, &allCount) != 0 {
            allCount = 0
        }
        let knownDisplays = Array(allDisplays.prefix(Int(allCount)))
        
        let primaryDisplayID = CGMainDisplayID()
        let clamshellClosed = Self.isClamshellClosed()
        let existingByID = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0) })
        var updatedByID: [CGDirectDisplayID: DisplayInfo] = [:]
        
        // 1. Add all currently active, usable (non-placeholder) displays
        var usableActiveIDs: Set<CGDirectDisplayID> = []
        for displayID in activeDisplays {
            guard CGDisplayIsOnline(displayID) != 0,
                  !Self.isVirtualPlaceholderDisplay(displayID) else {
                continue
            }
            usableActiveIDs.insert(displayID)
            let displayName = Self.resolveDisplayName(for: displayID)
            let isPrimary = (displayID == primaryDisplayID)
            if let existing = existingByID[displayID] {
                existing.name = displayName
                existing.state = .active
                existing.isPrimary = isPrimary
                updatedByID[displayID] = existing
            } else {
                updatedByID[displayID] = DisplayInfo(
                    id: displayID,
                    name: displayName,
                    state: .active,
                    isPrimary: isPrimary
                )
            }
        }
        lastUsableActiveIDs = usableActiveIDs
        
        // 2. Preserve off/pending displays already tracked in memory (unless re-enabled or lid closed)
        for display in displays where display.state.isOff() || display.state == .pending {
            guard updatedByID[display.id] == nil else { continue }
            if CGDisplayIsBuiltin(display.id) != 0 && clamshellClosed {
                continue
            }
            display.isPrimary = false
            updatedByID[display.id] = display
        }
        
        // 3. Discover any disabled real physical displays via CGSGetDisplayList
        //    (e.g. built-in display disabled prior to app launch or across topology changes)
        for displayID in knownDisplays where updatedByID[displayID] == nil && !activeSet.contains(displayID) {
            if CGDisplayIsBuiltin(displayID) != 0 && clamshellClosed {
                continue
            }
            guard !Self.isVirtualPlaceholderDisplay(displayID) else { continue }
            let displayName = Self.resolveDisplayName(for: displayID)
            updatedByID[displayID] = DisplayInfo(
                id: displayID,
                name: displayName,
                state: .disconnected,
                isPrimary: false
            )
        }
        
        displays = Array(updatedByID.values).sorted {
            if $0.isPrimary {
                return true
            }
            if $1.isPrimary {
                return false
            }
            return $0.id < $1.id
        }
        
        updateSafetyWatchdog()
        try! arrengementCache.cache()
    }
    
    /// Returns true for empty framebuffer slots or synthetic headless placeholder displays
    /// that WindowServer creates when all real physical displays are disconnected/disabled.
    private static func isVirtualPlaceholderDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        let vendor = CGDisplayVendorNumber(displayID)
        let model = CGDisplayModelNumber(displayID)
        // 0, 0xffffffff, and 0x756e6b6e ('unkn') indicate empty/invalid/headless placeholder displays
        if vendor == 0 || vendor == UInt32.max || vendor == 0x756e6b6e || model == UInt32.max {
            return true
        }
        if let createInfo = coreDisplayCreateInfoDictionary,
           let dict = createInfo(displayID)?.takeRetainedValue() as? [String: Any] {
            let isVirtual = (dict["kCGDisplayIsVirtualDevice"] as? Int ?? 0) != 0
            let isAirPlay = (dict["kCGDisplayIsAirPlay"] as? Int ?? 0) != 0
            if isVirtual && !isAirPlay {
                return true
            }
            if let uuid = dict["kCGDisplayUUID"] as? String,
               uuid == "00000000-0000-0000-0000-000000000000" {
                return true
            }
            if CGDisplayIsBuiltin(displayID) == 0 && !isAirPlay {
                let location = dict["IODisplayLocation"] as? String ?? ""
                if location.isEmpty {
                    return true
                }
            }
        }
        return false
    }
    
    private static func isClamshellClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }
        if let prop = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool {
            return prop
        }
        return false
    }
    
    private static func resolveDisplayName(for displayID: CGDirectDisplayID) -> String {
        if let screen = NSScreen.screens.first(where: { $0.displayID == displayID }) {
            return screen.localizedName
        }
        if let createInfo = coreDisplayCreateInfoDictionary,
           let dict = createInfo(displayID)?.takeRetainedValue() as? [String: Any],
           let names = dict["DisplayProductName"] as? [String: String] {
            for lang in Locale.preferredLanguages {
                let normalized = lang.replacingOccurrences(of: "-", with: "_")
                if let name = names[normalized], !name.isEmpty { return name }
                if let prefix = normalized.split(separator: "_").first,
                   let match = names.first(where: { $0.key.hasPrefix(String(prefix)) && !$0.value.isEmpty }) {
                    return match.value
                }
            }
            if let en = names["en_US"], !en.isEmpty { return en }
            if let any = names.values.first(where: { !$0.isEmpty }) { return any }
        }
        if CGDisplayIsBuiltin(displayID) != 0 {
            return "Built-in Display"
        }
        return "Display \(displayID)"
    }
    
    // MARK: - Disable / Enable
    
    /// Returns the number of displays that are currently in `.active` state.
    private var activeDisplayCount: Int {
        displays.filter { $0.state == .active }.count
    }
    
    func disconnectDisplay(display: DisplayInfo) throws(DisplayError) {
        // P0: never allow turning off the last remaining active display
        guard activeDisplayCount > 1 else {
            throw DisplayError(msg: "Cannot disable the last active display.", requiresReset: false)
        }
        
        display.state = .pending
        var cid: CGDisplayConfigRef?
        let beginStatus = CGBeginDisplayConfiguration(&cid)
        
        guard beginStatus == .success, let config = cid else {
            throw DisplayError(msg: "Failed to begin configuring '\(display.name)'.")
        }
        
        let status = CGSConfigureDisplayEnabled(config, display.id, false)
        guard status == 0 else {
            CGCancelDisplayConfiguration(config)
            throw DisplayError(msg: "Failed to disconnect '\(display.name)'.")
        }
        
        let completeStatus = CGCompleteDisplayConfiguration(config, .forAppOnly)
        guard completeStatus == .success else {
            throw DisplayError(msg: "Failed to finish configuring '\(display.name)'.")
        }
        
        display.state = .disconnected
        unRegisterMirrors(display: display)
        updateSafetyWatchdog()
    }

    
    func disableDisplay(display: DisplayInfo) throws(DisplayError) {
        // P0: never allow turning off the last remaining active display
        guard activeDisplayCount > 1 else {
            throw DisplayError(msg: "Cannot disable the last active display.", requiresReset: false)
        }
        
        display.state = .pending
        
        do {
            try mirrorDisplay(display)
            gammaService.setZeroGamma(for: display)
        } catch {
            throw DisplayError(msg: "Faild to apply a mirror-based disable to '\(display.name)'.")
        }
        display.state = .mirrored
        unRegisterMirrors(display: display)
        updateSafetyWatchdog()
    }
    
    func turnOnDisplay(display: DisplayInfo) throws(DisplayError) {
        switch display.state {
        case .disconnected:
            try reconnectDisplay(display: display)
        case .mirrored:
            try enableDisplay(display: display)
        default:
            break
        }
    }
    
    func resetAllDisplays() {
        isRecovering = true
        Self.logEvent("resetAllDisplays triggered; current=\(Self.describeDisplaySnapshot())")
        
        // Collect all displays that should be brought back online
        var targets = displays.filter { $0.state.isOff() }
        let existingTargetIDs = Set(targets.map { $0.id })
        let clamshellClosed = Self.isClamshellClosed()
        var allCount: UInt32 = 0
        var allDisplays = [CGDirectDisplayID](repeating: 0, count: 32)
        if CGSGetDisplayList(32, &allDisplays, &allCount) == 0 {
            for displayID in allDisplays.prefix(Int(allCount))
            where !existingTargetIDs.contains(displayID) && CGDisplayIsActive(displayID) == 0 {
                if CGDisplayIsBuiltin(displayID) != 0 && clamshellClosed { continue }
                guard !Self.isVirtualPlaceholderDisplay(displayID) else { continue }
                targets.append(
                    DisplayInfo(
                        id: displayID,
                        name: Self.resolveDisplayName(for: displayID),
                        state: .disconnected,
                        isPrimary: false
                    )
                )
            }
        }
        
        CGDisplayRestoreColorSyncSettings()
        CGRestorePermanentDisplayConfiguration()
        for display in targets {
            try? turnOnDisplay(display: display)
        }
        
        // Verify after 0.5s in case WindowServer ignored the first enable during unplug teardown
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self else { return }
            let stillClosed = Self.isClamshellClosed()
            for display in targets where CGDisplayIsActive(display.id) == 0 {
                if CGDisplayIsBuiltin(display.id) != 0 && stillClosed { continue }
                Self.logEvent("resetAllDisplays retry enabling display \(display.id) (\(display.name))")
                try? self.applyDisplayEnabled(display: display, option: .forSession)
                if CGDisplayIsActive(display.id) == 0 {
                    try? self.applyDisplayEnabled(display: display, option: .permanently)
                }
            }
            self.fetchDisplays()
            Self.logEvent("resetAllDisplays post-retry; snapshot=\(Self.describeDisplaySnapshot())")
        }
        
        // Refresh list immediately and clear recovering flag once settled
        fetchDisplays()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.fetchDisplays()
            self?.isRecovering = false
        }
    }
    
    func unRegisterMirrors(display: DisplayInfo) {
        for mirror in display.mirroredTo {
            mirror.state = .active
        }
    }
    
    // MARK: - Display reconfiguration observer & safety watchdog (P0)
    
    private func registerDisplayReconfigurationCallback() {
        let userData = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback(DisplaysViewModel.reconfigurationCallback, userData)
    }
    
    private func unregisterDisplayReconfigurationCallback() {
        let userData = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRemoveReconfigurationCallback(DisplaysViewModel.reconfigurationCallback, userData)
    }
    
    private func registerSystemNotifications() {
        let screenObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleReconfigurationCheck(reason: "didChangeScreenParameters")
        }
        let wakeObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleReconfigurationCheck(reason: "workspaceDidWake")
        }
        let screenWakeObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleReconfigurationCheck(reason: "screensDidWake")
        }
        notificationObservers = [screenObs, wakeObs, screenWakeObs]
    }
    
    /// Runs a lightweight 1s check ONLY while at least one display is software-disabled,
    /// ensuring recovery even if macOS drops or delays reconfiguration notifications on unplug.
    private func updateSafetyWatchdog() {
        let hasSoftwareDisabled = displays.contains { $0.state.isOff() }
        if hasSoftwareDisabled {
            guard safetyWatchdogTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.watchdogTick()
            }
            RunLoop.main.add(timer, forMode: .common)
            safetyWatchdogTimer = timer
        } else {
            safetyWatchdogTimer?.invalidate()
            safetyWatchdogTimer = nil
        }
    }
    
    private func watchdogTick() {
        guard !isRecovering else { return }
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        var activeDisplays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        if displayCount > 0 {
            CGGetActiveDisplayList(displayCount, &activeDisplays, &displayCount)
        }
        let currentUsableActive = Set(
            activeDisplays.filter {
                CGDisplayIsOnline($0) != 0 && !Self.isVirtualPlaceholderDisplay($0)
            }
        )
        if currentUsableActive.isEmpty || currentUsableActive != lastUsableActiveIDs {
            handleDisplayReconfiguration(reason: "watchdog")
        }
    }
    
    private func scheduleReconfigurationCheck(reason: String) {
        reconfigurationWorkItem?.cancel()
        followupCheckWorkItem?.cancel()
        
        let first = DispatchWorkItem { [weak self] in
            self?.handleDisplayReconfiguration(reason: reason)
        }
        reconfigurationWorkItem = first
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: first)
        
        // Secondary check after 1.2s in case external display teardown finishes slowly
        let followup = DispatchWorkItem { [weak self] in
            self?.handleDisplayReconfiguration(reason: "\(reason)-followup")
        }
        followupCheckWorkItem = followup
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: followup)
    }
    
    /// C callback – must be static / free function compatible
    private static let reconfigurationCallback: CGDisplayReconfigurationCallBack = { displayID, flags, userInfo in
        // Only react after the configuration change has finished
        guard !flags.contains(.beginConfigurationFlag) else { return }
        
        guard let userInfo = userInfo else { return }
        let viewModel = Unmanaged<DisplaysViewModel>.fromOpaque(userInfo).takeUnretainedValue()
        
        let flagRaw = flags.rawValue
        DispatchQueue.main.async {
            viewModel.scheduleReconfigurationCheck(reason: "cgCallback(id=\(displayID),flags=0x\(String(flagRaw, radix: 16)))")
        }
    }
    
    /// Called whenever the system reports a display topology change
    /// (hot-plug, unplug, lid close/open, sleep/wake, etc.)
    private func handleDisplayReconfiguration(reason: String) {
        // Avoid re-entrancy while we are already recovering
        guard !isRecovering else { return }
        
        fetchDisplays()
        
        let trulyActive = displays.filter { $0.state == .active }
        let softwareDisabled = displays.filter { $0.state.isOff() }
        
        Self.logEvent("reconfig[\(reason)]: active=\(trulyActive.map(\.id)) disabled=\(softwareDisabled.map(\.id)) snapshot=\(Self.describeDisplaySnapshot())")
        
        // Dangerous state: system has 0 usable real active displays while we still hold
        // software-disabled displays (e.g. the last active external monitor was unplugged).
        // Force recovery so the user is not left with a completely black desktop.
        if trulyActive.isEmpty && !softwareDisabled.isEmpty {
            Self.logEvent("Dangerous display state detected (active=0, software-disabled=\(softwareDisabled.count)). Forcing recovery.")
            resetAllDisplays()
        }
    }
    
    private static func describeDisplaySnapshot() -> String {
        var activeCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &activeCount)
        var active = [CGDirectDisplayID](repeating: 0, count: Int(activeCount))
        if activeCount > 0 { CGGetActiveDisplayList(activeCount, &active, &activeCount) }
        var allCount: UInt32 = 0
        var all = [CGDirectDisplayID](repeating: 0, count: 32)
        _ = CGSGetDisplayList(32, &all, &allCount)
        let allIDs = Array(Set(active + all.prefix(Int(allCount)))).sorted()
        let items = allIDs.map { id -> String in
            let v = CGDisplayVendorNumber(id)
            let m = CGDisplayModelNumber(id)
            let act = CGDisplayIsActive(id) != 0
            let onl = CGDisplayIsOnline(id) != 0
            let bi = CGDisplayIsBuiltin(id) != 0
            let vp = isVirtualPlaceholderDisplay(id)
            return "\(id)(v=0x\(String(v, radix: 16)),m=0x\(String(m, radix: 16)),act=\(act),onl=\(onl),bi=\(bi),virt=\(vp))"
        }
        return "clamshell=\(isClamshellClosed()) active=\(active) all=[\(items.joined(separator: ", "))]"
    }
    
    private static func logEvent(_ message: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
        print("[LightsOut] \(message)")
        guard let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
        let logsDir = libraryURL.appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let logFile = logsDir.appendingPathComponent("LightsOut.log")
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logFile.path),
               let handle = try? FileHandle(forWritingTo: logFile) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: logFile)
            }
        }
    }
    
}

// MARK: - TurnOn logic

extension DisplaysViewModel {
    fileprivate func reconnectDisplay(display: DisplayInfo) throws(DisplayError) {
        try applyDisplayEnabled(display: display, option: .forAppOnly)
        // If the display was disabled outside this app's .forAppOnly scope (e.g. previous session
        // or persisted by WindowServer), escalate to .forSession then .permanently.
        if CGDisplayIsActive(display.id) == 0 {
            try applyDisplayEnabled(display: display, option: .forSession)
        }
        if CGDisplayIsActive(display.id) == 0 {
            try applyDisplayEnabled(display: display, option: .permanently)
        }
        display.state = .active
        updateSafetyWatchdog()
    }
    
    private func applyDisplayEnabled(display: DisplayInfo, option: CGConfigureOption) throws(DisplayError) {
        var cid: CGDisplayConfigRef?
        let beginStatus = CGBeginDisplayConfiguration(&cid)
        guard beginStatus == .success, let config = cid else {
            throw DisplayError(
                msg: "Failed to begin configuration for '\(display.name)'."
            )
        }
        
        let status = CGSConfigureDisplayEnabled(config, display.id, true)
        guard status == 0 else {
            CGCancelDisplayConfiguration(config)
            throw DisplayError(
                msg: "Failed to reconnect '\(display.name)'."
            )
        }
        
        let completeStatus = CGCompleteDisplayConfiguration(config, option)
        guard completeStatus == .success else {
            throw DisplayError(
                msg: "Failed to complete configuration for '\(display.name)'."
            )
        }
    }
    
    fileprivate func enableDisplay(display: DisplayInfo) throws(DisplayError) {
        gammaService.restoreGamma(for: display)
        
        do {
            try unmirrorDisplay(display)
            try arrengementCache.restore()
            print("Unmirrored display \(display.name)!")
        } catch {
            throw DisplayError(
                msg: "Failed to enable '\(display.name)'."
            )
        }
        
        display.state = .active
        updateSafetyWatchdog()
    }
}

// MARK: - Mirroring Extention

extension DisplaysViewModel {
    fileprivate func mirrorDisplay(_ display: DisplayInfo) throws {
        let targetDisplayID = display.id
        
        guard let alternateDisplay = selectAlternateDisplay(excluding: targetDisplayID) else {
            throw DisplayError(msg: "No suitable alternate display found for mirroring.")
        }
        
        var configRef: CGDisplayConfigRef?
        let beginConfigError = CGBeginDisplayConfiguration(&configRef)
        guard beginConfigError == .success, let config = configRef else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(beginConfigError.rawValue), userInfo: [
                NSLocalizedDescriptionKey: "Failed to begin display configuration."
            ])
        }
        
        let mirrorError = CGConfigureDisplayMirrorOfDisplay(config, targetDisplayID, alternateDisplay.id)
        guard mirrorError == .success else {
            CGCancelDisplayConfiguration(config)
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(mirrorError.rawValue), userInfo: [
                NSLocalizedDescriptionKey: "Failed to mirror display \(alternateDisplay.name) to display \(display.name)."
            ])
        }
        
        let completeConfigError = CGCompleteDisplayConfiguration(config, .forAppOnly)
        guard completeConfigError == .success else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(completeConfigError.rawValue), userInfo: [
                NSLocalizedDescriptionKey: "Failed to complete display configuration."
            ])
        }
        
        alternateDisplay.mirroredTo.append(display)
        print("Successfully mirrored display \(display.name) to \(alternateDisplay.name).")
    }
    
    fileprivate func unmirrorDisplay(_ display: DisplayInfo) throws {
        var configRef: CGDisplayConfigRef?
        let beginConfigError = CGBeginDisplayConfiguration(&configRef)
        guard beginConfigError == .success, let config = configRef else {
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(beginConfigError.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "Failed to begin display configuration."]
            )
        }

        let unmirrorError = CGConfigureDisplayMirrorOfDisplay(config, display.id, kCGNullDirectDisplay)
        guard unmirrorError == .success else {
            CGCancelDisplayConfiguration(config)
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(unmirrorError.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "Failed to unmirror display \(display.name)."]
            )
        }

        let completeConfigError = CGCompleteDisplayConfiguration(config, .forAppOnly)
        guard completeConfigError == .success else {
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(completeConfigError.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "Failed to complete display configuration."]
            )
        }

        // Update the mirroredTo and mirrorSource relationships
        display.mirrorSource?.mirroredTo.remove(at: display.mirrorSource!.mirroredTo.firstIndex(of: display)!)

        print("Successfully unmirrored display \(display.name).")
    }
    
    private func selectAlternateDisplay(excluding currentDisplayID: CGDirectDisplayID) -> DisplayInfo? {
        return displays.first { $0.id != currentDisplayID && $0.state == .active}
    }
}

// MARK: - NScreen Extentrion

extension NSScreen {
    var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (deviceDescription[key] as? CGDirectDisplayID) ?? 0
    }
}
