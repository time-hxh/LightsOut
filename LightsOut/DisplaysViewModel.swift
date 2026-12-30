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
    private var lastActiveHadExternal = false
    private var notificationObservers: [NSObjectProtocol] = []
    
    // Keep a strong reference so the C callback can safely reach us
    private static var sharedInstance: DisplaysViewModel?
    
    init() {
        DisplaysViewModel.sharedInstance = self
        fetchDisplays()
        registerDisplayReconfigurationCallback()
        registerSystemNotifications()
        let activeSummary = displays.filter { $0.state == .active }.map { "\($0.id)(\($0.name))" }
        let disabledSummary = displays.filter { $0.state.isOff() }.map { "\($0.id)(\($0.name))" }
        Self.logEvent("init: active=\(activeSummary) disabled=\(disabledSummary) \(Self.describeDisplaySnapshot())")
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
        var usableActiveHadExternal = false
        for displayID in activeDisplays {
            guard Self.isDisplayOnline(displayID),
                  !Self.isVirtualPlaceholderDisplay(displayID) else {
                continue
            }
            usableActiveIDs.insert(displayID)
            let isBuiltin = Self.isDisplayBuiltin(displayID)
            if !isBuiltin {
                usableActiveHadExternal = true
            }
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
                    isPrimary: isPrimary,
                    isBuiltin: isBuiltin
                )
            }
        }
        lastUsableActiveIDs = usableActiveIDs
        lastActiveHadExternal = usableActiveHadExternal
        
        // 2. Preserve off/pending displays already tracked in memory (unless re-enabled or lid closed)
        for display in displays where display.state.isOff() || display.state == .pending {
            guard updatedByID[display.id] == nil else { continue }
            if (display.isBuiltin || Self.isDisplayBuiltin(display.id)) && clamshellClosed {
                continue
            }
            display.isPrimary = false
            updatedByID[display.id] = display
        }
        
        // 3. Discover any disabled real physical displays via CGSGetDisplayList
        //    (e.g. displays disabled prior to app launch or across topology changes)
        for displayID in knownDisplays where updatedByID[displayID] == nil && !activeSet.contains(displayID) {
            let isBuiltin = Self.isDisplayBuiltin(displayID)
            if isBuiltin && clamshellClosed {
                continue
            }
            guard Self.isDiscoverableDisabledPhysicalDisplay(displayID) else { continue }
            let displayName = Self.resolveDisplayName(for: displayID)
            updatedByID[displayID] = DisplayInfo(
                id: displayID,
                name: displayName,
                state: .disconnected,
                isPrimary: false,
                isBuiltin: isBuiltin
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
    
    /// CoreGraphics `CGDisplayIs*` functions return `boolean_t` (`0` = false, `1` = true),
    /// but return `-1` for invalid or temporarily absent display IDs (e.g. during clamshell
    /// headless transitions). Always compare strictly against `1`.
    private static func isDisplayActive(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayIsActive(displayID) == 1
    }
    
    private static func isDisplayOnline(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayIsOnline(displayID) == 1
    }
    
    private static func isDisplayBuiltin(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayIsBuiltin(displayID) == 1
    }
    
    private static func displayInfoDictionary(for displayID: CGDirectDisplayID) -> [String: Any]? {
        guard let createInfo = coreDisplayCreateInfoDictionary else { return nil }
        return createInfo(displayID)?.takeRetainedValue() as? [String: Any]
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
        if let dict = displayInfoDictionary(for: displayID) {
            let isVirtual = (dict["kCGDisplayIsVirtualDevice"] as? Int ?? 0) != 0
            let isAirPlay = (dict["kCGDisplayIsAirPlay"] as? Int ?? 0) != 0
            if isVirtual && !isAirPlay {
                return true
            }
            if !isDisplayBuiltin(displayID) && !isAirPlay {
                let location = dict["IODisplayLocation"] as? String ?? ""
                if location.isEmpty {
                    return true
                }
            }
        }
        return false
    }
    
    /// Returns true when an inactive display from `CGSGetDisplayList` is backed by a real,
    /// currently attached physical monitor (i.e. software-disabled rather than physically unplugged).
    private static func isDiscoverableDisabledPhysicalDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        guard !isVirtualPlaceholderDisplay(displayID) else { return false }
        if isDisplayBuiltin(displayID) || isDisplayOnline(displayID) {
            return true
        }
        guard let dict = displayInfoDictionary(for: displayID) else {
            return false
        }
        if let uuid = dict["kCGDisplayUUID"] as? String,
           !uuid.isEmpty,
           uuid != "00000000-0000-0000-0000-000000000000" {
            return true
        }
        // When WindowServer disables an external physical display via CGSConfigureDisplayEnabled(false),
        // it zeroes kCGDisplayUUID and marks it offline, while physically unplugged slots also retain
        // stale vendor/model IDs. Check IORegistry hardware attachment to distinguish the two.
        guard let location = dict["IODisplayLocation"] as? String, !location.isEmpty else {
            return false
        }
        return isHardwareDisplayAttached(atIODisplayLocation: location)
    }
    
    private static func dcpExternalPipeName(from location: String, framebufferEntry: io_registry_entry_t) -> String? {
        for segment in location.split(separator: "/") {
            let base = segment.split(separator: "@", maxSplits: 1).first.map(String.init) ?? String(segment)
            if base.hasPrefix("dispext") {
                return base
            }
        }
        if framebufferEntry != IO_OBJECT_NULL,
           let matched = IORegistryEntryCreateCFProperty(framebufferEntry, "IONameMatched" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
            let base = matched.split(separator: ",", maxSplits: 1).first.map(String.init) ?? matched
            if base.hasPrefix("dispext") {
                return base
            }
        }
        return nil
    }
    
    private static func isHardwareDisplayAttached(atIODisplayLocation location: String) -> Bool {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, location)
        defer {
            if entry != IO_OBJECT_NULL {
                IOObjectRelease(entry)
            }
        }
        
        // Apple Silicon DCP external display pipes publish DCPAVVideoInterfaceProxy / DCPAVServiceProxy
        // dynamically on physical plug-in and tear them down on physical unplug, even while disabled.
        if let pipeName = dcpExternalPipeName(from: location, framebufferEntry: entry) {
            let token = "/\(pipeName):"
            for serviceClass in ["DCPAVVideoInterfaceProxy", "DCPAVServiceProxy"] {
                var iter: io_iterator_t = 0
                guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(serviceClass), &iter) == KERN_SUCCESS else {
                    continue
                }
                defer { IOObjectRelease(iter) }
                var pathBuf = [CChar](repeating: 0, count: 1024)
                while case let service = IOIteratorNext(iter), service != IO_OBJECT_NULL {
                    defer { IOObjectRelease(service) }
                    if IORegistryEntryGetPath(service, kIOServicePlane, &pathBuf) == KERN_SUCCESS {
                        let path = String(cString: pathBuf)
                        if path.contains(token) {
                            return true
                        }
                    }
                }
            }
            return false
        }
        
        // Non-DCP (e.g. Intel IOFramebuffer): an attached external monitor has an IODisplayConnect child.
        guard entry != IO_OBJECT_NULL else { return false }
        var childIter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(entry, kIOServicePlane, &childIter) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(childIter) }
        while case let child = IOIteratorNext(childIter), child != IO_OBJECT_NULL {
            defer { IOObjectRelease(child) }
            if IOObjectConformsTo(child, "IODisplayConnect") != 0 {
                return true
            }
        }
        return false
    }
    
    private static func resolveIORegistryProductName(atIODisplayLocation location: String) -> String? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, location)
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        if let attrs = IORegistryEntryCreateCFProperty(entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
           let productAttrs = attrs["ProductAttributes"] as? [String: Any],
           let name = productAttrs["ProductName"] as? String,
           !name.isEmpty {
            return name
        }
        return nil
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
        if let dict = displayInfoDictionary(for: displayID) {
            if let names = dict["DisplayProductName"] as? [String: String] {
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
            if let location = dict["IODisplayLocation"] as? String,
               !location.isEmpty,
               let ioName = resolveIORegistryProductName(atIODisplayLocation: location) {
                return ioName
            }
        }
        if isDisplayBuiltin(displayID) {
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
        syncActiveTrackingFromDisplays()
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
        syncActiveTrackingFromDisplays()
        updateSafetyWatchdog()
    }
    
    private func syncActiveTrackingFromDisplays() {
        let active = displays.filter { $0.state == .active }
        lastUsableActiveIDs = Set(active.map(\.id))
        lastActiveHadExternal = active.contains { !$0.isBuiltin }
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
            where !existingTargetIDs.contains(displayID) && !Self.isDisplayActive(displayID) {
                let isBuiltin = Self.isDisplayBuiltin(displayID)
                if isBuiltin && clamshellClosed { continue }
                guard Self.isDiscoverableDisabledPhysicalDisplay(displayID) else { continue }
                targets.append(
                    DisplayInfo(
                        id: displayID,
                        name: Self.resolveDisplayName(for: displayID),
                        state: .disconnected,
                        isPrimary: false,
                        isBuiltin: isBuiltin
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
            for display in targets where !Self.isDisplayActive(display.id) {
                if (display.isBuiltin || Self.isDisplayBuiltin(display.id)) && stillClosed { continue }
                Self.logEvent("resetAllDisplays retry enabling display \(display.id) (\(display.name))")
                try? self.applyDisplayEnabled(display: display, option: .forSession)
                if !Self.isDisplayActive(display.id) {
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
                Self.isDisplayOnline($0) && !Self.isVirtualPlaceholderDisplay($0)
            }
        )
        let clamshellClosed = Self.isClamshellClosed()
        let needsDangerousRecovery = currentUsableActive.isEmpty && (!clamshellClosed || lastActiveHadExternal)
        if needsDangerousRecovery || currentUsableActive != lastUsableActiveIDs {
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
        
        let previousHadActiveExternal = lastActiveHadExternal
        fetchDisplays()
        
        let trulyActive = displays.filter { $0.state == .active }
        let softwareDisabled = displays.filter { $0.state.isOff() }
        let clamshellClosed = Self.isClamshellClosed()
        
        Self.logEvent("reconfig[\(reason)]: active=\(trulyActive.map(\.id)) disabled=\(softwareDisabled.map(\.id)) snapshot=\(Self.describeDisplaySnapshot())")
        
        // Dangerous state: system has 0 usable real active displays while we still hold
        // software-disabled displays (e.g. the last active external monitor was unplugged).
        // Skip waking disabled external displays when the user merely closed the lid while
        // only using the built-in display.
        if trulyActive.isEmpty && !softwareDisabled.isEmpty && (!clamshellClosed || previousHadActiveExternal) {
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
            let act = isDisplayActive(id)
            let onl = isDisplayOnline(id)
            let bi = isDisplayBuiltin(id)
            let vp = isVirtualPlaceholderDisplay(id)
            let disc = act ? true : isDiscoverableDisabledPhysicalDisplay(id)
            return "\(id)(v=0x\(String(v, radix: 16)),m=0x\(String(m, radix: 16)),act=\(act),onl=\(onl),bi=\(bi),virt=\(vp),disc=\(disc))"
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
        if !Self.isDisplayActive(display.id) {
            try applyDisplayEnabled(display: display, option: .forSession)
        }
        if !Self.isDisplayActive(display.id) {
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
