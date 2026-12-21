// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CoreGraphics
import Darwin
import Foundation

typealias ConfigureDisplayEnabledFunction = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
typealias InfoFunction = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?

let appVersion = "0.1.0"
let handoffConfig = HandoffConfig()
let maxLogBytes: off_t = 2 * 1024 * 1024
let shutdownRestoreTimeoutSeconds: TimeInterval = 20.0
let shutdownRestoreMaxAttempts = 3

let homeDirectory: URL = {
    if let envHome = ProcessInfo.processInfo.environment["HOME"], !envHome.isEmpty {
        return URL(fileURLWithPath: envHome, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
}()
let supportDirectory = homeDirectory
    .appendingPathComponent("Library/Application Support/display-handoff", isDirectory: true)
let stateFile = supportDirectory.appendingPathComponent("builtin-id")
let pauseFile = supportDirectory.appendingPathComponent("paused")
let watchLockFile = supportDirectory.appendingPathComponent("watch.lock")

let configureDisplayEnabled: ConfigureDisplayEnabledFunction? = {
    let paths = [
        "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
        "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
    ]
    for path in paths {
        if let handle = dlopen(path, RTLD_LAZY),
           let symbol = dlsym(handle, "CGSConfigureDisplayEnabled") {
            return unsafeBitCast(symbol, to: ConfigureDisplayEnabledFunction.self)
        }
    }
    if let handle = dlopen(nil, RTLD_LAZY),
       let symbol = dlsym(handle, "CGSConfigureDisplayEnabled") {
        return unsafeBitCast(symbol, to: ConfigureDisplayEnabledFunction.self)
    }
    return nil
}()

let copyInfo: InfoFunction? = {
    guard let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
          let symbol = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary") else {
        return nil
    }
    return unsafeBitCast(symbol, to: InfoFunction.self)
}()

let verbose = parseTruthyEnvFlag(ProcessInfo.processInfo.environment["DISPLAY_HANDOFF_VERBOSE"])

enum DisplayConfigError: Error, CustomStringConvertible {
    case symbolUnavailable(String)
    case refusedNonBuiltin(CGDirectDisplayID, Int32)
    case reassignedCachedID(CGDirectDisplayID)
    case coreGraphics(step: String, code: CGError)

    var description: String {
        switch self {
        case .symbolUnavailable(let name):
            return "private symbol unavailable: \(name)"
        case .refusedNonBuiltin(let id, let flag):
            return "refusing to disable non-built-in display \(id) (CGDisplayIsBuiltin=\(flag))"
        case .reassignedCachedID(let id):
            return "refusing to touch reassigned cached display ID \(id)"
        case .coreGraphics(let step, let code):
            return "\(step) failed with CGError(\(code.rawValue))"
        }
    }
}

enum LockError: Error, CustomStringConvertible {
    case alreadyRunning(pid: pid_t?)
    case system(String)

    var description: String {
        switch self {
        case .alreadyRunning(let pid):
            if let pid, pid > 0 {
                return "display-handoff watch is already running (pid \(pid))"
            }
            return "display-handoff watch is already running"
        case .system(let detail):
            return "failed to acquire instance lock: \(detail)"
        }
    }
}

final class SafeLogger {
    private let formatter: DateFormatter
    private var writesSinceRotationCheck = 0

    init() {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        self.formatter = df
    }

    func log(_ message: String) {
        writesSinceRotationCheck += 1
        if writesSinceRotationCheck == 1 || writesSinceRotationCheck >= 100 {
            writesSinceRotationCheck = 0
            rotateStderrLogIfNeeded()
        }
        let line = "\(formatter.string(from: Date())) \(message)\n"
        writeAllIgnoringErrors(fd: STDERR_FILENO, text: line)
    }

    private func rotateStderrLogIfNeeded() {
        var st = stat()
        guard fstat(STDERR_FILENO, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= maxLogBytes else { return }

        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if fcntl(STDERR_FILENO, F_GETPATH, &pathBuffer) == 0 {
            let bytes = pathBuffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
            let currentPath = String(decoding: bytes, as: UTF8.self)
            let backupPath = currentPath + ".1"
            let fm = FileManager.default
            try? fm.removeItem(atPath: backupPath)
            try? fm.copyItem(atPath: currentPath, toPath: backupPath)
        }
        _ = ftruncate(STDERR_FILENO, 0)
    }
}

func writeAllIgnoringErrors(fd: Int32, text: String) {
    let bytes = Array(text.utf8)
    bytes.withUnsafeBytes { rawBuffer in
        guard let base = rawBuffer.baseAddress else { return }
        var written = 0
        while written < rawBuffer.count {
            let result = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
            if result > 0 {
                written += result
            } else if result == -1 && errno == EINTR {
                continue
            } else {
                // Never abort on ENOSPC, EPIPE, or transient stderr errors.
                break
            }
        }
    }
}

func printStderr(_ message: String) {
    writeAllIgnoringErrors(fd: STDERR_FILENO, text: message + "\n")
}

func displayIDs(active: Bool) -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    _ = active ? CGGetActiveDisplayList(0, nil, &count) : CGGetOnlineDisplayList(0, nil, &count)
    guard count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    _ = active ? CGGetActiveDisplayList(count, &ids, &count) : CGGetOnlineDisplayList(count, &ids, &count)
    return Array(ids.prefix(Int(count)))
}

func isActive(_ id: CGDirectDisplayID) -> Bool {
    displayIDs(active: true).contains(id)
}

func displayInfo(_ id: CGDirectDisplayID) -> [String: Any]? {
    copyInfo?(id)?.takeRetainedValue() as? [String: Any]
}

func infoFlag(_ info: [String: Any], _ key: String) -> Bool {
    (info[key] as? NSNumber)?.boolValue ?? false
}

func readDisplayRecords() -> [DisplayRecord] {
    let onlineIDs = displayIDs(active: false)
    let activeSet = Set(displayIDs(active: true))
    var combined: [CGDirectDisplayID] = onlineIDs
    for id in activeSet where !combined.contains(id) {
        combined.append(id)
    }
    let onlineSet = Set(onlineIDs)
    return combined.map { id in
        let builtinFlag = CGDisplayIsBuiltin(id)
        let metadata: DisplayMetadata?
        if let info = displayInfo(id) {
            metadata = DisplayMetadata(
                isAirPlay: infoFlag(info, "kCGDisplayIsAirPlay"),
                isVirtual: infoFlag(info, "kCGDisplayIsVirtualDevice"),
                isSidecar: infoFlag(info, "kCGDisplayIsSidecar") || infoFlag(info, "DisplayIsSidecar")
            )
        } else {
            metadata = nil
        }
        return DisplayRecord(
            id: id,
            builtinFlag: builtinFlag,
            isOnline: onlineSet.contains(id),
            isActive: activeSet.contains(id),
            isAsleep: CGDisplayIsAsleep(id) != 0,
            isMirrorSecondary: CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay,
            metadata: metadata
        )
    }
}

final class BuiltinCache {
    private var cachedID: CGDirectDisplayID?

    init() {
        if let text = try? String(contentsOf: stateFile, encoding: .utf8),
           let id = UInt32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           id != 0 {
            self.cachedID = id
        }
    }

    func resolve(records: [DisplayRecord], logger: SafeLogger? = nil) -> CGDirectDisplayID? {
        switch resolveBuiltinDisplay(records: records, cachedBuiltinID: cachedID) {
        case .online(let id):
            if cachedID != id {
                cachedID = id
                try? FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? String(id).write(to: stateFile, atomically: true, encoding: .utf8)
            }
            return id
        case .cached(let id):
            return id
        case .cacheInvalidated(let staleID):
            logger?.log("ignoring reassigned cached built-in ID \(staleID)")
            cachedID = nil
            try? FileManager.default.removeItem(at: stateFile)
            return nil
        case .notFound:
            return nil
        }
    }
}

func setEnabled(_ id: CGDirectDisplayID, _ enabled: Bool) -> Result<Void, DisplayConfigError> {
    guard let configure = configureDisplayEnabled else {
        return .failure(.symbolUnavailable("CGSConfigureDisplayEnabled"))
    }
    if !enabled {
        let flag = CGDisplayIsBuiltin(id)
        guard isConfirmedBuiltinFlag(flag) else {
            return .failure(.refusedNonBuiltin(id, flag))
        }
    } else {
        let online = displayIDs(active: false)
        if online.contains(id) && !isConfirmedBuiltinFlag(CGDisplayIsBuiltin(id)) {
            return .failure(.reassignedCachedID(id))
        }
    }

    var config: CGDisplayConfigRef?
    let beginErr = CGBeginDisplayConfiguration(&config)
    guard beginErr == .success else {
        return .failure(.coreGraphics(step: "CGBeginDisplayConfiguration", code: beginErr))
    }
    let configErr = configure(config, id, enabled)
    guard configErr == .success else {
        CGCancelDisplayConfiguration(config)
        return .failure(.coreGraphics(step: "CGSConfigureDisplayEnabled", code: configErr))
    }
    let completeErr = CGCompleteDisplayConfiguration(config, .forSession)
    guard completeErr == .success else {
        return .failure(.coreGraphics(step: "CGCompleteDisplayConfiguration", code: completeErr))
    }
    return .success(())
}

func isPaused() -> Bool {
    FileManager.default.fileExists(atPath: pauseFile.path)
}

enum PauseWriteResult {
    case saved(enableError: DisplayConfigError?)
    case failedToPersist(Error)
}

func setPaused(_ paused: Bool, cache: BuiltinCache, logger: SafeLogger? = nil) -> PauseWriteResult {
    if paused {
        do {
            try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
            try Data().write(to: pauseFile, options: .atomic)
        } catch {
            return .failedToPersist(error)
        }
        let records = readDisplayRecords()
        if let builtin = cache.resolve(records: records, logger: logger), !isActive(builtin) {
            if case .failure(let err) = setEnabled(builtin, true) {
                return .saved(enableError: err)
            }
        }
        return .saved(enableError: nil)
    } else {
        if FileManager.default.fileExists(atPath: pauseFile.path) {
            do {
                try FileManager.default.removeItem(at: pauseFile)
            } catch {
                return .failedToPersist(error)
            }
        }
        return .saved(enableError: nil)
    }
}

func acquireWatchLock() -> Result<Int32, LockError> {
    do {
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
    } catch {
        return .failure(.system(error.localizedDescription))
    }

    let fd = open(watchLockFile.path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else {
        return .failure(.system(String(cString: strerror(errno))))
    }

    var lock = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
    if fcntl(fd, F_SETLK, &lock) != 0 {
        let err = errno
        if err == EACCES || err == EAGAIN {
            var query = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
            let holderPid: pid_t? = (fcntl(fd, F_GETLK, &query) == 0 && query.l_type != Int16(F_UNLCK)) ? query.l_pid : nil
            close(fd)
            return .failure(.alreadyRunning(pid: holderPid))
        }
        close(fd)
        return .failure(.system(String(cString: strerror(err))))
    }

    _ = ftruncate(fd, 0)
    writeAllIgnoringErrors(fd: fd, text: "\(getpid())\n")
    return .success(fd)
}

func runningDaemonPID() -> pid_t? {
    let fd = open(watchLockFile.path, O_RDONLY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var query = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
    guard fcntl(fd, F_GETLK, &query) == 0 else { return nil }
    if query.l_type != Int16(F_UNLCK) && query.l_pid > 0 {
        return query.l_pid
    }
    return nil
}

func formatSnapshot(records: [DisplayRecord], builtinID: CGDirectDisplayID?) -> String {
    var parts: [String] = []
    if let builtin = builtinID {
        let active = records.first(where: { $0.id == builtin })?.isActive ?? false
        parts.append("built-in \(builtin) \(active ? "enabled" : "disabled")")
    } else {
        parts.append("built-in not found")
    }
    for record in records where !isConfirmedBuiltinFlag(record.builtinFlag) {
        switch classify(record) {
        case .external:
            parts.append("external \(record.id)")
        case .ignored(let reason):
            parts.append("ignored \(record.id) (\(reason))")
        case .invalid:
            parts.append("invalid \(record.id)")
        case .builtin:
            break
        }
    }
    return parts.joined(separator: ", ")
}

@MainActor
final class MenuBarController: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let modeLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let displayLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let toggleLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let quitLine = NSMenuItem(title: "Quit display-handoff", action: nil, keyEquivalent: "q")
    private let onToggle: () -> Void
    private let onQuit: () -> Void

    init(onToggle: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.onToggle = onToggle
        self.onQuit = onQuit
        super.init()

        modeLine.isEnabled = false
        displayLine.isEnabled = false

        toggleLine.target = self
        toggleLine.action = #selector(toggleMode)

        quitLine.target = self
        quitLine.action = #selector(quitApp)

        menu.addItem(modeLine)
        menu.addItem(displayLine)
        menu.addItem(.separator())
        menu.addItem(toggleLine)
        menu.addItem(.separator())
        menu.addItem(quitLine)

        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            item.menu = menu
            item.button?.performClick(nil)
            item.menu = nil
        } else {
            toggleMode()
        }
    }

    @objc private func toggleMode() {
        onToggle()
    }

    @objc private func quitApp() {
        onQuit()
    }

    private func firstAvailableSymbol(_ names: [String], description: String) -> NSImage? {
        for name in names {
            if let image = NSImage(systemSymbolName: name, accessibilityDescription: description) {
                image.isTemplate = true
                return image
            }
        }
        return nil
    }

    func refresh(paused: Bool, builtinActive: Bool?) {
        let modeText = paused
            ? "Paused: Built-in display stays on"
            : "Auto: Built-in display turns off when external is active"
        let displayText: String
        switch builtinActive {
        case .some(true):
            displayText = "Built-in display: On"
        case .some(false):
            displayText = "Built-in display: Off"
        case .none:
            displayText = "Built-in display: Not found"
        }

        modeLine.title = modeText
        displayLine.title = displayText
        toggleLine.title = paused ? "Resume Auto Mode" : "Pause Auto Mode"
        let tooltip = "\(modeText) (\(displayText))"
        item.button?.toolTip = tooltip

        let symbols: [String]
        let fallbackTitle: String
        if paused {
            symbols = ["pause.circle", "laptopcomputer"]
            fallbackTitle = "Display: Paused"
        } else if builtinActive == false {
            symbols = ["laptopcomputer.slash", "display"]
            fallbackTitle = "Display: Off"
        } else {
            symbols = ["laptopcomputer"]
            fallbackTitle = "Display: Auto"
        }

        if let image = firstAvailableSymbol(symbols, description: tooltip) {
            item.button?.image = image
            item.button?.title = ""
        } else {
            item.button?.image = nil
            item.button?.title = fallbackTitle
        }
    }
}

@MainActor
final class DisplayHandoffDaemon {
    static var shared: DisplayHandoffDaemon?

    private let logger = SafeLogger()
    private let cache = BuiltinCache()
    private var state = HandoffState()
    private var lastSnapshot = ""
    private var lastPaused: Bool?
    private var lastBuiltinActive: Bool?
    private var menuBar: MenuBarController?
    private var signalSources: [DispatchSourceSignal] = []
    private var lockFD: Int32 = -1
    private var isShuttingDown = false

    func run() -> Never {
        signal(SIGPIPE, SIG_IGN)

        switch acquireWatchLock() {
        case .success(let fd):
            lockFD = fd
        case .failure(let error):
            printStderr(error.description)
            exit(1)
        }

        let initialRecords = readDisplayRecords()
        if cache.resolve(records: initialRecords, logger: logger) == nil {
            logger.log("no built-in display found on this Mac; exiting")
            exit(0)
        }

        if configureDisplayEnabled == nil {
            logger.log("warning: private symbol CGSConfigureDisplayEnabled is unavailable on this macOS version")
        }
        if copyInfo == nil {
            logger.log("warning: private symbol CoreDisplay_DisplayCreateInfoDictionary is unavailable; external displays will be ignored (fail-closed)")
        }

        // Without an NSApplication the WindowServer's display notifications are never serviced, so this
        // process keeps a stale display list and misses changes made by anyone else (replugging a cable).
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Self.shared = self

        menuBar = MenuBarController(
            onToggle: { [weak self] in self?.toggleFromMenu() },
            onQuit: { [weak self] in
                guard let self else { return }
                self.restoreBuiltinAndExit(reason: "menu quit")
            }
        )

        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            if flags.contains(.beginConfigurationFlag) { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    DisplayHandoffDaemon.shared?.handleDisplayReconfiguration()
                }
            }
        }, nil)

        let workspaceNC = NSWorkspace.shared.notificationCenter
        workspaceNC.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluate(trigger: "wake", forceResetEnableBackoff: true)
            }
        }
        workspaceNC.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluate(trigger: "screen-wake", forceResetEnableBackoff: true)
            }
        }

        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.restoreBuiltinAndExit(reason: "signal \(sig)")
                }
            }
            source.resume()
            signalSources.append(source)
        }

        let timer = Timer(timeInterval: handoffConfig.pollSeconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluate(trigger: "poll")
            }
        }
        // Attach to .common so polling continues while the right-click menu is open.
        RunLoop.main.add(timer, forMode: .common)

        logger.log("started (v\(appVersion)), watching display changes")
        evaluate(trigger: "start")
        app.run()
        exit(0)
    }

    private func handleDisplayReconfiguration() {
        evaluate(trigger: "event")
        DispatchQueue.main.asyncAfter(deadline: .now() + handoffConfig.settleSeconds + 0.2) { [weak self] in
            MainActor.assumeIsolated {
                self?.evaluate(trigger: "settled")
            }
        }
    }

    private func toggleFromMenu() {
        let targetPaused = !isPaused()
        switch setPaused(targetPaused, cache: cache, logger: logger) {
        case .saved(let enableError):
            if let enableError {
                logger.log("paused via menu, immediate re-enable failed (\(enableError)); daemon will retry")
            }
        case .failedToPersist(let error):
            logger.log("failed to change pause state via menu: \(error.localizedDescription)")
        }
        evaluate(trigger: "menu", forceResetEnableBackoff: targetPaused)
    }

    func evaluate(trigger: String, forceResetEnableBackoff: Bool = false) {
        let paused = isPaused()
        let records = readDisplayRecords()
        let builtin = cache.resolve(records: records, logger: logger)
        let builtinActive: Bool? = builtin.map { id in
            records.first(where: { $0.id == id })?.isActive ?? false
        }

        if paused != lastPaused {
            logger.log("mode: \(paused ? "paused" : "auto") [\(trigger)]")
            lastPaused = paused
            menuBar?.refresh(paused: paused, builtinActive: builtinActive)
        } else if builtinActive != lastBuiltinActive {
            menuBar?.refresh(paused: paused, builtinActive: builtinActive)
        }
        lastBuiltinActive = builtinActive

        let snapshotText = formatSnapshot(records: records, builtinID: builtin)
        if verbose { logger.log("evaluate [\(trigger)]: \(snapshotText)") }
        let displaysChanged = snapshotText != lastSnapshot
        if displaysChanged {
            logger.log("displays changed [\(trigger)]: \(snapshotText)")
            lastSnapshot = snapshotText
        }

        guard let builtinID = builtin, let active = builtinActive else { return }
        let hasExternal = !usableExternalDisplays(from: records).isEmpty
        let resetEnableBackoff = forceResetEnableBackoff || (trigger == "event" && displaysChanged)

        let stepResult = state.step(
            hasExternal: hasExternal,
            builtinActive: active,
            paused: paused,
            now: Date(),
            resetEnableBackoff: resetEnableBackoff,
            config: handoffConfig
        )

        switch stepResult {
        case .converged(let attempts):
            if let attempts {
                logger.log("converged after \(attempts) attempt(s)")
            }
        case .waitingForSettle, .waitingForBackoff:
            break
        case .execute(let action, let attempt):
            let result = setEnabled(builtinID, action == .enable)
            switch result {
            case .success:
                logger.log("\(action == .enable ? "enabling" : "disabling") built-in \(builtinID) [attempt \(attempt), \(trigger)]: ok")
                let updatedActive = isActive(builtinID)
                lastBuiltinActive = updatedActive
                menuBar?.refresh(paused: paused, builtinActive: updatedActive)
            case .failure(let error):
                logger.log("\(action == .enable ? "enabling" : "disabling") built-in \(builtinID) [attempt \(attempt), \(trigger)]: FAILED (\(error))")
            }
        }
    }

    func restoreBuiltinAndExit(reason: String) -> Never {
        if isShuttingDown { exit(1) }
        isShuttingDown = true

        let records = readDisplayRecords()
        guard let builtin = cache.resolve(records: records, logger: logger) else {
            logger.log("shutting down (\(reason)): no built-in display to restore")
            exit(0)
        }

        if isActive(builtin) {
            logger.log("shutting down (\(reason)): built-in \(builtin) is already active")
            exit(0)
        }

        let deadline = Date().addingTimeInterval(shutdownRestoreTimeoutSeconds)
        var restored = false
        for attempt in 1...shutdownRestoreMaxAttempts {
            switch setEnabled(builtin, true) {
            case .success:
                if isActive(builtin) {
                    logger.log("shutting down (\(reason)), restoring built-in \(builtin) [attempt \(attempt)]: ok")
                    restored = true
                    break
                }
                logger.log("shutting down (\(reason)), restoring built-in \(builtin) [attempt \(attempt)]: call succeeded but display not yet active")
            case .failure(let error):
                logger.log("shutting down (\(reason)), restoring built-in \(builtin) [attempt \(attempt)]: FAILED (\(error))")
            }
            if restored || Date() >= deadline || attempt == shutdownRestoreMaxAttempts {
                break
            }
            Thread.sleep(forTimeInterval: 1.0)
            if isActive(builtin) {
                logger.log("shutting down (\(reason)): built-in \(builtin) became active")
                restored = true
                break
            }
        }

        if restored {
            exit(0)
        }
        logger.log("shutting down (\(reason)): failed to confirm built-in \(builtin) restoration")
        exit(1)
    }
}

func printStatus() {
    let cache = BuiltinCache()
    let records = readDisplayRecords()
    let builtin = cache.resolve(records: records)

    if let pid = runningDaemonPID() {
        print("daemon: running (pid \(pid))")
    } else {
        print("daemon: not running")
    }
    print("mode: \(isPaused() ? "paused" : "auto")")
    if configureDisplayEnabled == nil {
        print("warning: CGSConfigureDisplayEnabled symbol unavailable")
    }
    if copyInfo == nil {
        print("warning: CoreDisplay_DisplayCreateInfoDictionary symbol unavailable (fail-closed)")
    }
    print(formatSnapshot(records: records, builtinID: builtin))
    for record in records where !isConfirmedBuiltinFlag(record.builtinFlag) {
        let role: String
        switch classify(record) {
        case .external:
            role = "counts as external"
        case .ignored(let reason):
            role = "ignored (\(reason))"
        case .invalid:
            role = "invalid"
        case .builtin:
            role = "built-in"
        }
        let metaText: String
        if let meta = record.metadata {
            metaText = "airplay=\(meta.isAirPlay), sidecar=\(meta.isSidecar), virtual=\(meta.isVirtual)"
        } else {
            metaText = "metadata=unavailable"
        }
        print(
            "  id \(record.id): vendor 0x\(String(CGDisplayVendorNumber(record.id), radix: 16)), "
            + "model 0x\(String(CGDisplayModelNumber(record.id), radix: 16)), "
            + "active=\(record.isActive), asleep=\(record.isAsleep), mirror=\(record.isMirrorSecondary), "
            + "\(metaText) -> \(role)"
        )
    }
}

let usage = "usage: display-handoff [watch|status|pause|resume|toggle|on|off|--version|--help]"

let cliArgs = Array(CommandLine.arguments.dropFirst())
if cliArgs.count > 1 {
    printStderr("error: unexpected arguments: \(cliArgs.dropFirst().joined(separator: " "))")
    printStderr(usage)
    exit(2)
}

let command = cliArgs.first ?? "watch"

switch command {
case "-h", "--help", "help":
    print(usage)
case "-v", "--version", "version":
    print("display-handoff \(appVersion)")
case "status":
    printStatus()
case "off":
    let cache = BuiltinCache()
    let records = readDisplayRecords()
    guard let builtin = cache.resolve(records: records) else {
        printStderr("built-in display not found")
        exit(1)
    }
    guard !usableExternalDisplays(from: records).isEmpty else {
        printStderr("refusing to disable the built-in display: no active, awake physical external display is connected")
        exit(1)
    }
    switch setEnabled(builtin, false) {
    case .success:
        print("built-in disabled")
        if runningDaemonPID() != nil && isPaused() {
            print("note: paused mode is active; the running daemon will turn the built-in display back on unless you run `display-handoff resume`")
        }
        exit(0)
    case .failure(let error):
        printStderr("failed: \(error)")
        exit(1)
    }
case "on":
    let cache = BuiltinCache()
    let records = readDisplayRecords()
    guard let builtin = cache.resolve(records: records) else {
        printStderr("built-in display not found")
        exit(1)
    }
    switch setEnabled(builtin, true) {
    case .success:
        print("built-in enabled")
        if runningDaemonPID() != nil && !isPaused() {
            print("note: auto mode is still active; the running daemon may turn the built-in display off again in a few seconds (run `display-handoff pause` to keep it on)")
        }
        exit(0)
    case .failure(let error):
        printStderr("failed: \(error)")
        exit(1)
    }
case "pause", "resume", "toggle":
    let cache = BuiltinCache()
    let targetPaused = command == "toggle" ? !isPaused() : (command == "pause")
    switch setPaused(targetPaused, cache: cache) {
    case .failedToPersist(let error):
        printStderr("failed to update pause state: \(error.localizedDescription)")
        exit(1)
    case .saved(let enableError):
        if let enableError {
            printStderr("pause mode saved, but re-enabling the built-in display failed: \(enableError)")
            if runningDaemonPID() != nil {
                printStderr("the running daemon will continue retrying automatically")
            }
            exit(1)
        }
        print(targetPaused
            ? "paused: the built-in display stays on until you run `display-handoff resume`"
            : "auto mode on: the built-in display switches off within a few seconds if an active external display is connected")
        exit(0)
    }
case "watch":
    MainActor.assumeIsolated {
        DisplayHandoffDaemon().run()
    }
default:
    printStderr("error: unknown command '\(command)'")
    printStderr(usage)
    exit(2)
}
