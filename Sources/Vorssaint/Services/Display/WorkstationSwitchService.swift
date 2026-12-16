// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import QuartzCore
import ApplicationServices
import Darwin
import Carbon.HIToolbox
import Network
import SystemConfiguration

enum WorkstationInputResult {
    case current(UInt16)
    case dark(UInt16)
    case sent
    case unavailable
}

enum WorkstationPort: Int, CaseIterable, Identifiable {
    case hdmi1 = 17, hdmi2 = 18, displayPort = 15

    var id: Int { rawValue }
    var code: UInt16 { UInt16(rawValue) }
    var label: String {
        switch self {
        case .hdmi1: return "HDMI 1"
        case .hdmi2: return "HDMI 2"
        case .displayPort: return "DisplayPort"
        }
    }
}

final class WorkstationSwitchService: ObservableObject {
    static let shared = WorkstationSwitchService()
    static let shortcutLabel = "⌃⌘ \\"
    private static let shortcut = GlobalShortcut(keyCode: Int64(kVK_ANSI_Backslash), modifiers: [.control, .command])
    private let hotkey = QuickToolHotkey(id: 82)
    private var deskflow: Process?
    private var deskflowOutput: Pipe?
    private var restartDeskflow = false
    private var stoppingDeskflow = false
    private var deskflowRecovery: DispatchWorkItem?
    private var consecutiveDeskflowExits = 0
    private var networkMonitor: NWPathMonitor?
    private var addressMonitor: SCDynamicStore?
    private var wiredInterfaces: Set<String>?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var lockObservers: [NSObjectProtocol] = []
    private var networkRestart: DispatchWorkItem?
    private var wakeInputCheck: DispatchWorkItem?
    private var reclaimMacInput = false
    private var reclaimingDisplay = false
    private var returningToMac = false
    private var wiredReady = false
    private var sleeping = false
    private var screenLocked = false
    private var generation = 0
    private var fadeGeneration = 0
    private let fade = WorkstationFade()
    private let keyRelay = WorkstationKeyRelay()
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var shortcutAvailable = true
    @Published private(set) var localFingerprint = ""
    @Published private(set) var pairedFingerprint = ""
    @Published private(set) var pairingBusy = false
    @Published private(set) var clientConnected = false
    @Published private(set) var pairingCode = ""
    private var pairingInvitation: WorkstationPairingCode?

    private var systemScreenLocked: Bool {
        KeepAwakeAutomationSupport.isScreenLocked(sessionDictionary: CGSessionCopyCurrentDictionary() as? [String: Any])
    }

    private var settings: (mac: WorkstationPort, windows: WorkstationPort)? {
        let defaults = UserDefaults.standard
        let mac = defaults.object(forKey: DefaultsKey.workstationMacInput) as? Int ?? WorkstationPort.hdmi1.rawValue
        let windows = defaults.object(forKey: DefaultsKey.workstationWindowsInput) as? Int ?? WorkstationPort.hdmi2.rawValue
        guard let mac = WorkstationPort(rawValue: mac), let windows = WorkstationPort(rawValue: windows), mac != windows else { return nil }
        return (mac, windows)
    }

    private var monitor: CGDirectDisplayID? {
        // Match the actual panel in the existing display snapshot. Ambiguous
        // setups must not write VCP commands to an arbitrary monitor.
        let candidates = BrightnessService.shared.displays.filter {
            !$0.isBuiltIn && $0.isActive && CGDisplayVendorNumber($0.id) == 0x06b3
                && CGDisplayModelNumber($0.id) == 0x32c2
        }
        return candidates.count == 1 ? candidates[0].id : nil
    }

    static let deskflowDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Vorssaint Workstation", isDirectory: true)

    private static let pinnedClient = deskflowDirectory.appendingPathComponent("tls/trusted-clients")

    private var boundIPv4Address: String? {
        let profile = Self.deskflowDirectory.appendingPathComponent("Deskflow.conf")
        if let configuration = try? String(contentsOf: profile, encoding: .utf8),
           let binding = configuration.range(of: #"(?m)^\[core\]\r?\n[^\[]*?^interface=([0-9.]+)\r?$"#,
                                             options: .regularExpression),
           let line = configuration[binding].split(whereSeparator: \.isNewline).last {
            return String(line.dropFirst("interface=".count))
        }
        return nil
    }

    var lanAddress: String {
        if let boundIPv4Address { return boundIPv4Address }
        let addresses = Self.availableIPv4Addresses()
        return addresses.first { $0.interface.hasPrefix("en") }?.address
            ?? addresses.first?.address ?? ProcessInfo.processInfo.hostName
    }

    private static func availableIPv4Addresses() -> [(interface: String, address: String)] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(first) }
        var values: [(interface: String, address: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let entry = current.pointee
            cursor = entry.ifa_next
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  entry.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.ifa_flags & UInt32(IFF_RUNNING) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let hostLength = socklen_t(host.count)
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, hostLength, nil, 0, NI_NUMERICHOST) == 0 {
                values.append((String(cString: entry.ifa_name), String(cString: host)))
            }
        }
        return values
    }

    func loadPairing() { updatePairing(nil) }

    func generatePairingCode() {
        cancelPairingCode()
        updatePairing(nil) { [weak self] in
            guard let self else { return }
            do {
                guard let invitation = try WorkstationPairingCode(host: self.lanAddress, fingerprint: self.localFingerprint) else {
                    self.status = DisplayControlText.text("找不到可用的區網 IPv4 位址。", "No LAN IPv4 address is available.")
                    return
                }
                self.pairingInvitation = invitation
                invitation.start(onCode: { [weak self, weak invitation] code in
                    guard let self, let invitation, self.pairingInvitation === invitation else { return }
                    self.pairingCode = code
                }, onEnd: { [weak self, weak invitation] error in
                    guard let self, let invitation, self.pairingInvitation === invitation else { return }
                    self.cancelPairingCode()
                    if let error { self.status = error.localizedDescription }
                }) { [weak self, weak invitation] pin, reply in
                    guard let self, let invitation, self.pairingInvitation === invitation, !self.pairingBusy else {
                        reply(false)
                        return
                    }
                    self.updatePairing(pin, onFailure: { reply(false) }) {
                        reply(true)
                        guard self.pairingInvitation === invitation else { return }
                        UserDefaults.standard.set(true, forKey: DefaultsKey.workstationDeskflowEnabled)
                        self.pairingCode = ""
                    }
                }
            } catch { self.status = error.localizedDescription }
        }
    }

    private func cancelPairingCode() {
        pairingInvitation?.cancel()
        pairingInvitation = nil
        pairingCode = ""
    }

    func savePairing(_ fingerprint: String, completion: @escaping () -> Void) {
        let pin = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ":", with: "").lowercased()
        guard pin.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
            status = DisplayControlText.text("請輸入 64 位十六進位 Windows 指紋。", "Enter the 64-character Windows SHA-256 fingerprint.")
            return
        }
        updatePairing(pin, completion: completion)
    }

    func forgetPairing() {
        guard !pairingBusy else { return }
        cancelPairingCode()
        do {
            if FileManager.default.fileExists(atPath: Self.pinnedClient.path) {
                try FileManager.default.removeItem(at: Self.pinnedClient)
            }
            stopDeskflow()
            pairedFingerprint = ""
            UserDefaults.standard.set(false, forKey: DefaultsKey.workstationDeskflowEnabled)
            syncWithPreferences()
            status = DisplayControlText.text("已移除 Windows 配對。Mac 自己的指紋保持有效。", "Windows pairing removed. The Mac fingerprint is unchanged.")
        } catch { status = error.localizedDescription }
    }

    private func updatePairing(_ fingerprint: String?, onFailure: (() -> Void)? = nil,
                               completion: (() -> Void)? = nil) {
        guard !pairingBusy else { return }
        guard let script = Bundle.main.url(forResource: "setup-workstation-deskflow", withExtension: "sh") else {
            status = DisplayControlText.text("找不到內建配對工具。", "The pairing tool is missing from this build.")
            onFailure?()
            return
        }
        pairingBusy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<(String, String), Error>
            do {
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/bin/bash")
                process.arguments = [script.path] + (fingerprint.map { [$0] } ?? [])
                process.standardOutput = output
                process.standardError = output
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard process.terminationStatus == 0, message.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
                    throw NSError(domain: "DeskflowPairing", code: Int(process.terminationStatus),
                                  userInfo: [NSLocalizedDescriptionKey: message.isEmpty ? "Deskflow pairing failed." : message])
                }
                let pinned = (try? String(contentsOf: Self.pinnedClient, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                result = .success((message, pinned.hasPrefix("v2:sha256:") ? String(pinned.dropFirst(10)) : ""))
            } catch { result = .failure(error) }
            DispatchQueue.main.async {
                self.pairingBusy = false
                switch result {
                case let .success((local, peer)):
                    self.localFingerprint = local
                    self.pairedFingerprint = peer
                    if fingerprint != nil {
                        self.stopDeskflow()
                        self.restartDeskflow = self.deskflow != nil
                    }
                    completion?()
                    if fingerprint != nil { self.syncWithPreferences() }
                case let .failure(error):
                    self.status = error.localizedDescription
                    onFailure?()
                }
            }
        }
    }

    func syncWithPreferences() {
        let defaults = UserDefaults.standard
        let enabled = AppFeature.brightness.isAvailable && defaults.bool(forKey: DefaultsKey.workstationEnabled)
            && defaults.bool(forKey: DefaultsKey.brightnessControlEnabled)
        let usesDeskflow = enabled && defaults.bool(forKey: DefaultsKey.workstationDeskflowEnabled)
        hotkey.onPress = { [weak self] in self?.switchToWindows() }
        shortcutAvailable = hotkey.sync(enabled: enabled && !usesDeskflow,
                                        shortcut: Self.shortcut, storageKey: DefaultsKey.workstationShortcut)
        if usesDeskflow {
            watchWorkstationNetwork()
            startDeskflow()
        } else {
            stopWatchingWorkstationNetwork()
            stopDeskflow()
        }
    }

    func stop() {
        generation &+= 1
        cancelPairingCode()
        hotkey.unregister()
        stopWatchingWorkstationNetwork()
        stopDeskflow()
    }

    private func watchWorkstationNetwork() {
        guard networkMonitor == nil else { return }
        let monitor = NWPathMonitor(requiredInterfaceType: .wiredEthernet)
        networkMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let interfaces = path.status == .satisfied
                ? Set(path.availableInterfaces.filter { $0.type == .wiredEthernet }.map(\.name)) : nil
            DispatchQueue.main.async {
                guard let self, let monitor, self.networkMonitor === monitor else { return }
                self.wiredInterfaces = interfaces
                self.updateWiredAvailability()
            }
        }
        watchWorkstationAddresses()
        monitor.start(queue: DispatchQueue(label: "com.imstevelin.workstation-network"))
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                self?.sleeping = true
                self?.refreshWorkstationNetwork()
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.sleeping = false
                self?.refreshWorkstationNetwork()
                self?.checkInputAfterWake()
            },
            center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, !self.keyRelay.forwarding else { return }
                self.reclaimMacInput = true
            },
            center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.checkInputAfterWake()
            },
            center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.checkInputAfterWake()
            },
        ]
        screenLocked = systemScreenLocked
        let distributed = DistributedNotificationCenter.default()
        lockObservers = [
            distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"),
                                    object: nil, queue: .main) { [weak self] _ in self?.setScreenLocked(true) },
            distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
                                    object: nil, queue: .main) { [weak self] _ in self?.setScreenLocked(false) },
        ]
        if screenLocked { setScreenLocked(true) }
    }

    private func watchWorkstationAddresses() {
        // An Ethernet path can be satisfied before DHCP publishes the address.
        // Renewals on an existing link may leave NWPathMonitor unchanged.
        var context = SCDynamicStoreContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        guard let store = SCDynamicStoreCreate(nil, "com.imstevelin.workstation-addresses" as CFString,
                                               { _, _, info in
            guard let info else { return }
            Unmanaged<WorkstationSwitchService>.fromOpaque(info).takeUnretainedValue().updateWiredAvailability()
        }, &context) else { return }
        let patterns = ["State:/Network/Interface/[^/]+/(IPv4|Link)$", "State:/Network/Service/[^/]+/IPv4$"]
        guard SCDynamicStoreSetNotificationKeys(store, nil, patterns as CFArray),
              SCDynamicStoreSetDispatchQueue(store, .main) else { return }
        addressMonitor = store
    }

    private func updateWiredAvailability() {
        guard networkMonitor != nil else { return }
        let ready = wiredInterfaces.map { interfaces in
            guard let boundIPv4Address else { return true }
            return Self.availableIPv4Addresses().contains {
                interfaces.contains($0.interface) && $0.address == boundIPv4Address
            }
        } ?? false
        guard wiredReady != ready else { return }
        wiredReady = ready
        refreshWorkstationNetwork()
    }

    private func stopWatchingWorkstationNetwork() {
        networkMonitor?.cancel()
        networkMonitor = nil
        if let addressMonitor { SCDynamicStoreSetDispatchQueue(addressMonitor, nil) }
        addressMonitor = nil
        wiredInterfaces = nil
        networkRestart?.cancel()
        networkRestart = nil
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers { center.removeObserver(observer) }
        workspaceObservers.removeAll()
        for observer in lockObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        lockObservers.removeAll()
        wakeInputCheck?.cancel()
        wakeInputCheck = nil
        reclaimMacInput = false
        reclaimingDisplay = false
        wiredReady = false
        sleeping = false
        screenLocked = false
    }

    private func setScreenLocked(_ locked: Bool) {
        screenLocked = locked
        if locked { reclaimMacInput = true }
        refreshWorkstationNetwork()
        checkInputAfterWake()
    }

    private func refreshWorkstationNetwork() {
        networkRestart?.cancel()
        networkRestart = nil
        // Stop a suspended engine as well as an exited engine. A live process
        // can retain a failed listener or event tap after a dock is unplugged.
        stopDeskflow(reclaimDisplay: true)
        guard wiredReady, !sleeping, !screenLocked else {
            status = screenLocked
                ? DisplayControlText.text("解鎖 Mac 後會自動恢復區網輸入。", "LAN input resumes after unlocking the Mac.")
                : DisplayControlText.text("等待有線網路恢復後自動連線。", "Waiting for wired networking to reconnect.")
            return
        }
        let restart = DispatchWorkItem { [weak self] in
            guard let self, self.networkMonitor != nil, self.wiredReady, !self.sleeping, !self.screenLocked else { return }
            self.networkRestart = nil
            self.restartDeskflow = self.deskflow != nil
            self.syncWithPreferences()
        }
        networkRestart = restart
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: restart)
    }

    private func checkInputAfterWake(attempts: Int = 4) {
        wakeInputCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.wakeInputCheck = nil
            guard self.networkMonitor != nil, !self.sleeping, SessionActivity.shared.isActive else { return }
            self.reclaimDisplayIfNeeded()
            guard let process = self.deskflow, process.isRunning, !self.stoppingDeskflow else { return }
            // A locked session can still hold Secure Input after the display wakes.
            // Wait for an unlock rather than rebuilding the tap inside that session.
            if IsSecureEventInputEnabled() {
                if attempts > 1 { self.checkInputAfterWake(attempts: attempts - 1) }
                return
            }
            self.keyRelay.reenableIfNeeded()
            guard Self.hasDisabledInputTap(pid: process.processIdentifier) else { return }
            NSLog("Workstation: rebuilding Deskflow input capture after display wake")
            self.refreshWorkstationNetwork()
        }
        wakeInputCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: check)
    }

    private static func hasDisabledInputTap(pid: pid_t) -> Bool {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return false }
        var taps = Array(repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &taps, &count) == .success else { return false }
        let keyboard = CGEventMask(1) << CGEventType.keyDown.rawValue
        return taps.prefix(Int(count)).contains {
            $0.tappingProcess == pid && $0.eventsOfInterest & keyboard != 0 && !$0.enabled
        }
    }

    func openDeskflowDirectory() {
        do {
            try FileManager.default.createDirectory(at: Self.deskflowDirectory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(Self.deskflowDirectory)
        } catch {
            status = error.localizedDescription
        }
    }

    private func migrateDeskflowShortcut() throws {
        let layout = Self.deskflowDirectory.appendingPathComponent("workstation.conf")
        let original = try String(contentsOf: layout, encoding: .utf8)
        // Deskflow's macOS hotkey registration maps Alt to Command.
        let replacement = #"keystroke(Control+Alt+\) = switchToNextScreen"#
        let updated = original
            .replacingOccurrences(of: "keystroke(Control+Alt+Shift+F9) = switchToNextScreen", with: replacement)
            .replacingOccurrences(of: "keystroke(Control+Super+Shift+F9) = switchToNextScreen", with: replacement)
        if updated != original { try updated.write(to: layout, atomically: true, encoding: .utf8) }
    }

    private func startDeskflow() {
        updateWiredAvailability()
        guard wiredReady, !sleeping, !screenLocked, networkRestart == nil else { return }
        guard deskflow == nil, deskflowRecovery == nil else { return }
        guard AXIsProcessTrusted() else {
            status = DisplayControlText.text("請先允許實用小工具使用輔助使用。", "Allow this app in macOS Accessibility before starting Deskflow.")
            return
        }
        let executable = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/Deskflow.app/Contents/MacOS/deskflow-core")
        let config = Self.deskflowDirectory.appendingPathComponent("Deskflow.conf")
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              FileManager.default.isReadableFile(atPath: config.path),
              FileManager.default.isReadableFile(atPath: Self.pinnedClient.path) else {
            status = DisplayControlText.text("找不到內建區網輸入引擎或配對設定。", "The bundled input engine or pairing profile is missing.")
            return
        }
        do { try migrateDeskflowShortcut() }
        catch {
            status = DisplayControlText.text("無法讀取或更新 Deskflow 快捷鍵設定。", "Could not read or update the Deskflow shortcut.") + " " + error.localizedDescription
            return
        }
        let process = Process()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let output = Pipe()
        let reader = FileHandleLogReader { [weak self, weak process] line in
            DispatchQueue.main.async {
                guard let self, let process, self.deskflow === process else { return }
                self.handleDeskflowLine(line)
            }
        }
        process.executableURL = executable
        process.arguments = ["server", "--settings", config.path]
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { handle in reader.consume(handle.availableData) }
        process.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                guard let self, self.deskflow === ended else { return }
                self.deskflow = nil
                self.deskflowOutput?.fileHandleForReading.readabilityHandler = nil
                self.deskflowOutput = nil
                self.clientConnected = false
                if !self.stoppingDeskflow { self.resetDeskflowEffects(reclaimDisplay: true) }
                if self.restartDeskflow {
                    self.restartDeskflow = false
                    self.syncWithPreferences()
                    return
                }
                if !self.stoppingDeskflow {
                    self.recoverDeskflow(startedAt: startedAt)
                    return
                }
                self.status = DisplayControlText.text("Deskflow 伺服器已停止，請查看設定資料夾的日誌。",
                                                      "Deskflow stopped. Check the log in its profile folder.")
            }
        }
        do {
            try process.run()
            stoppingDeskflow = false
            deskflow = process
            deskflowOutput = output
            status = DisplayControlText.text("Deskflow 伺服器已啟動。按 \(Self.shortcutLabel) 切換輸入和畫面。",
                                             "Deskflow server started. Press \(Self.shortcutLabel) to switch input and video.")
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            status = error.localizedDescription
        }
    }

    private func stopDeskflow(reclaimDisplay: Bool = false) {
        stoppingDeskflow = true
        restartDeskflow = false
        deskflowRecovery?.cancel()
        deskflowRecovery = nil
        consecutiveDeskflowExits = 0
        clientConnected = false
        resetDeskflowEffects(reclaimDisplay: reclaimDisplay)
        if let process = deskflow, process.isRunning { process.terminate() }
    }

    private func recoverDeskflow(startedAt: TimeInterval) {
        if ProcessInfo.processInfo.systemUptime - startedAt >= 60 {
            consecutiveDeskflowExits = 0
        }
        guard consecutiveDeskflowExits < 3 else {
            status = DisplayControlText.text("區網輸入連續停止，請重新啟用伺服器或查看日誌。",
                                             "LAN input stopped repeatedly. Re-enable the server or check its log.")
            return
        }
        let delay = 2 << consecutiveDeskflowExits
        consecutiveDeskflowExits += 1
        status = DisplayControlText.text("區網輸入意外停止，正在重新啟動。",
                                         "LAN input exited unexpectedly. Restarting.")
        let recovery = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.deskflowRecovery = nil
            self.syncWithPreferences()
        }
        deskflowRecovery = recovery
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay), execute: recovery)
    }

    private func handleDeskflowLine(_ line: String) {
        if line.contains("FATAL: failed to start server:") {
            updateWiredAvailability()
            guard wiredReady else { return }
            clientConnected = false
            resetDeskflowEffects(reclaimDisplay: true)
            // Deskflow can remain alive after its listener fails on resume.
            // Let the existing bounded exit recovery rebuild the listener.
            if let process = deskflow, process.isRunning { process.terminate() }
            status = DisplayControlText.text("區網伺服器啟動失敗，正在恢復連線。",
                                             "The LAN server failed to start. Recovering.")
        } else if line.contains("accepted client connection") {
            clientConnected = true
            if !keyRelay.start() {
                status = DisplayControlText.text("工作台按鍵轉送無法啟動。請在 macOS 隱私權設定允許實用小工具監控輸入。",
                                                 "Workstation key forwarding could not start. Allow Input Monitoring for this app.")
            }
        } else if line.contains("disconnecting client") || line.contains("forced disconnection of client")
                    || line.contains(#"jump from "workstation-windows" to "workstation-mac""#) {
            clientConnected = false
            resetDeskflowEffects(reclaimDisplay: true)
        } else if line.contains(#"switch from "workstation-mac" to "workstation-windows""#) {
            if systemScreenLocked {
                setScreenLocked(true)
            } else {
                transitionDeskflow(toWindows: true)
            }
        } else if line.contains(#"application "loginwindow" is blocking the keyboard"#), keyRelay.forwarding {
            if systemScreenLocked { setScreenLocked(true) }
            else { refreshWorkstationNetwork() }
        } else if line.contains(#"switch from "workstation-windows" to "workstation-mac""#) {
            transitionDeskflow(toWindows: false)
        } else if line.contains("failed to register hotkey") {
            status = DisplayControlText.text("Deskflow 無法註冊快捷鍵。請檢查是否有其他程式使用同一組按鍵。",
                                             "Deskflow could not register the shortcut. Check whether another app uses it.")
        }
    }

    private func resetDeskflowEffects(reclaimDisplay: Bool) {
        if reclaimDisplay && (keyRelay.forwarding || returningToMac) { reclaimMacInput = true }
        keyRelay.stop()
        fadeGeneration &+= 1
        reclaimingDisplay = false
        returningToMac = false
        fade.clear()
        reclaimDisplayIfNeeded()
    }

    private func reclaimDisplayIfNeeded() {
        guard reclaimMacInput, !reclaimingDisplay, !sleeping, SessionActivity.shared.isActive else { return }
        reclaimingDisplay = true
        recoverMacInput(epoch: fadeGeneration, deadline: ProcessInfo.processInfo.systemUptime + 8)
    }

    private func recoverMacInput(epoch: Int, deadline: TimeInterval) {
        guard fadeGeneration == epoch, reclaimMacInput, !sleeping else { return }
        guard ProcessInfo.processInfo.systemUptime < deadline else {
            reclaimingDisplay = false
            NSLog("Workstation: shared display did not become available during wake recovery")
            return
        }
        let retry = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self?.recoverMacInput(epoch: epoch, deadline: deadline)
            }
        }
        guard let monitor, CGDisplayIsAsleep(monitor) == 0, let settings else { retry(); return }
        BrightnessService.shared.workstationInput(for: monitor, from: settings.windows.code,
                                                  to: settings.mac.code) { [weak self] result in
            guard let self, self.fadeGeneration == epoch else { return }
            switch result {
            case .current:
                // If the panel is on a third source, keep the user's selection.
                self.reclaimMacInput = false
                self.reclaimingDisplay = false
            case .sent, .unavailable, .dark:
                retry()
            }
        }
    }

    private func transitionDeskflow(toWindows: Bool) {
        reclaimMacInput = false
        reclaimingDisplay = false
        returningToMac = !toWindows
        keyRelay.forwarding = toWindows
        fadeGeneration &+= 1
        let epoch = fadeGeneration
        // The Windows tray is absent before sign-in. The Mac DDC route
        // can finish the same switch if Windows has not done so already.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.fadeGeneration == epoch, let monitor = self.monitor, let settings = self.settings else { return }
            let source = toWindows ? settings.mac.code : settings.windows.code
            let target = toWindows ? settings.windows.code : settings.mac.code
            BrightnessService.shared.workstationInput(for: monitor, from: source, to: target) { _ in }
        }
        if toWindows {
            fade.darkening { [weak self] in
                guard let self, self.fadeGeneration == epoch else { return }
                WorkstationFade.playCue()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.5) { [weak self] in
                guard let self, self.fadeGeneration == epoch else { return }
                guard let monitor = self.monitor, let settings = self.settings else {
                    self.fade.clear()
                    return
                }
                BrightnessService.shared.workstationInput(for: monitor) { [weak self] result in
                    guard let self, self.fadeGeneration == epoch else { return }
                    if case let .current(input) = result, input == settings.windows.code { return }
                    self.fade.reveal()
                }
            }
        } else {
            fade.cover(hidingCursor: true)
            let deadline = ProcessInfo.processInfo.systemUptime + 14
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                self?.revealWhenMacIsVisible(epoch: epoch, deadline: deadline, inputSince: nil, litSince: nil)
            }
        }
    }

    private func revealWhenMacIsVisible(epoch: Int, deadline: TimeInterval,
                                        inputSince: TimeInterval?, litSince: TimeInterval?) {
        guard fadeGeneration == epoch else { return }
        if ProcessInfo.processInfo.systemUptime >= deadline {
            returningToMac = false
            fade.reveal()
            return
        }
        let covered = fade.cover(hidingCursor: true)
        let retry = { [weak self] (input: TimeInterval?, lit: TimeInterval?) in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                self?.revealWhenMacIsVisible(epoch: epoch, deadline: deadline, inputSince: input, litSince: lit)
            }
        }
        guard covered, let monitor, let settings else { retry(nil, nil); return }
        BrightnessService.shared.workstationInput(for: monitor, checkBacklight: true) { [weak self] result in
            guard let self, self.fadeGeneration == epoch else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let displayChange = self.fade.lastDisplayChange
            let input = max(inputSince ?? now, displayChange)
            switch result {
            case let .current(code) where code == settings.mac.code:
                // Leave a short buffer after the monitor reports restored
                // backlight so the first frames of the fade are visible.
                let lit = max(litSince ?? now, displayChange)
                if now - input >= 1.0, now - lit >= 0.5 {
                    self.returningToMac = false
                    self.fade.reveal()
                } else {
                    retry(input, lit)
                }
            case let .dark(code) where code == settings.mac.code:
                retry(input, nil)
            default:
                retry(nil, nil)
            }
        }
    }

    func diagnose() {
        guard !busy else { return }
        guard let monitor else { showMissingMonitor(); return }
        busy = true
        BrightnessService.shared.workstationInput(for: monitor) { result in
            self.busy = false
            if case let .current(code) = result {
                let port = WorkstationPort(rawValue: Int(code))?.label ?? String(format: "0x%02X", code)
                self.status = DisplayControlText.text("目前來源為 \(port)。", "Current input is \(port).")
            } else { self.showMissingMonitor() }
        }
    }

    func switchToWindows() {
        guard !busy, deskflow == nil, AppFeature.brightness.isAvailable, let settings else { return }
        guard let monitor else { showMissingMonitor(); return }
        busy = true
        let epoch = generation
        fade.darkening {
            guard self.generation == epoch else { self.busy = false; return }
            WorkstationFade.playCue()
            self.writeInput(monitor, from: settings.mac.code, to: settings.windows.code, epoch: epoch)
        }
    }

    private func writeInput(_ monitor: CGDirectDisplayID, from source: UInt16, to target: UInt16, epoch: Int) {
        BrightnessService.shared.workstationInput(for: monitor, from: source, to: target) { result in
            guard self.generation == epoch else { self.busy = false; return }
            switch result {
            case .sent:
                // Let the current DDC connection settle before checking its
                // reported input. Losing the source after a write is expected.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    guard self.generation == epoch else { self.busy = false; return }
                    BrightnessService.shared.workstationInput(for: monitor) { confirmation in
                        self.finishSwitch(confirmation, target: target, epoch: epoch)
                    }
                }
            case .current(let code) where code == target:
                self.finishSwitch(result, target: target, epoch: epoch)
            default:
                self.busy = false
                self.fade.reveal()
                self.status = DisplayControlText.text("切換失敗，請檢查目前接孔與 DDC/CI。", "Switch failed. Check the current input and DDC/CI.")
            }
        }
    }

    private func finishSwitch(_ result: WorkstationInputResult, target: UInt16, epoch: Int) {
        busy = false
        guard generation == epoch else { return }
        fade.reveal()
        if case let .current(code) = result, code != target {
            status = DisplayControlText.text("螢幕尚未切到 Windows。", "The monitor has not switched to Windows.")
            return
        }
        status = DisplayControlText.text("已送出切換到 Windows 的指令。", "Sent the command to switch to Windows.")
    }

    private func showMissingMonitor() {
        status = DisplayControlText.text("讀不到 PA328QV 的 DDC/CI，請檢查顯示控制和影像連線。", "Cannot read DDC/CI from the PA328QV. Check display control and the video connection.")
    }

}

private final class WorkstationFade {
    private typealias WindowServerConnection = @convention(c) () -> Int32
    private typealias WindowServerSetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    private static let backgroundCursorControl: ((Bool) -> Void)? = {
        let framework = "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
        guard let handle = dlopen(framework, RTLD_LAZY),
              let connection = dlsym(handle, "_CGSDefaultConnection"),
              let setProperty = dlsym(handle, "CGSSetConnectionProperty") else { return nil }
        let getConnection = unsafeBitCast(connection, to: WindowServerConnection.self)
        let set = unsafeBitCast(setProperty, to: WindowServerSetProperty.self)
        return { allowed in
            let id = getConnection()
            // Quartz cursor calls may be ignored for a menu-bar app in the background.
            _ = set(id, id, "SetsCursorInBackground" as CFString, allowed ? kCFBooleanTrue : kCFBooleanFalse)
        }
    }()

    private var panel: NSPanel?
    private var mask: NSView?
    private var revision = 0
    private var keepCovered = false
    private var cursorHidden = false
    private var screenObserver: NSObjectProtocol?
    private(set) var lastDisplayChange: TimeInterval = 0

    init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.lastDisplayChange = ProcessInfo.processInfo.systemUptime
            if self.keepCovered { self.cover() }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        restoreCursor()
    }

    @discardableResult
    func cover(hidingCursor: Bool = false) -> Bool {
        if !keepCovered { revision &+= 1 }
        keepCovered = true
        guard let mask = show(opacity: 1), let panel else {
            self.panel?.orderOut(nil)
            self.panel = nil
            self.mask = nil
            return false
        }
        mask.alphaValue = 1
        if !panel.isVisible { panel.orderFrontRegardless() }
        // The window server draws the hardware cursor above the panel.
        if hidingCursor, !cursorHidden {
            Self.backgroundCursorControl?(true)
            cursorHidden = CGDisplayHideCursor(CGMainDisplayID()) == .success
            if !cursorHidden { Self.backgroundCursorControl?(false) }
        }
        return true
    }

    func darkening(completion: @escaping () -> Void) {
        restoreCursor()
        revision &+= 1
        keepCovered = false
        let started = revision
        guard let mask = show(opacity: 0) else {
            cover()
            completion()
            return
        }
        animate(mask, to: 1, duration: 0.38) { [weak self] in
            guard let self, self.revision == started else { return }
            self.cover()
            completion()
        }
    }

    func reveal() {
        revision &+= 1
        keepCovered = false
        let started = revision
        guard let mask else { clear(); return }
        animate(mask, to: 0, duration: 0.85) { [weak self] in
            guard let self, self.revision == started else { return }
            self.clear()
        }
    }

    func clear() {
        revision &+= 1
        keepCovered = false
        panel?.orderOut(nil)
        panel = nil
        mask = nil
        restoreCursor()
    }

    private func restoreCursor() {
        guard cursorHidden else { return }
        cursorHidden = false
        CGDisplayShowCursor(CGMainDisplayID())
        Self.backgroundCursorControl?(false)
    }

    static func playCue() {
        if let sound = NSSound(named: NSSound.Name("Tink")) {
            sound.play()
        } else {
            NSSound.beep()
        }
    }

    private func show(opacity: CGFloat) -> NSView? {
        guard let screen = NSScreen.screens.first(where: {
            guard let number = $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayVendorNumber(number.uint32Value) == 0x06b3 && CGDisplayModelNumber(number.uint32Value) == 0x32c2
        }) else { return nil }
        if let panel, let mask {
            if panel.frame != screen.frame { panel.setFrame(screen.frame, display: true) }
            return mask
        }
        let window = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let content = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        let shade = NSView(frame: content.bounds)
        shade.autoresizingMask = [.width, .height]
        shade.wantsLayer = true
        shade.layer?.backgroundColor = NSColor.black.cgColor
        shade.alphaValue = opacity
        content.addSubview(shade)
        window.contentView = content
        window.orderFrontRegardless()
        panel = window
        mask = shade
        return shade
    }

    private func animate(_ shade: NSView, to opacity: CGFloat, duration: TimeInterval,
                         completion: @escaping () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            shade.animator().alphaValue = opacity
        } completionHandler: {
            completion()
        }
    }
}

private final class WorkstationKeyRelay {
    var forwarding = false
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var capsOn = false

    func start() -> Bool {
        if tap != nil { return true }
        capsOn = CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
        let systemDefined = CleaningSystemKeyEvent.systemDefinedEventTypeRawValue
        let mask = (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
            | (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            | (CGEventMask(1) << systemDefined)
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                    eventsOfInterest: mask, callback: { proxy, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let relay = Unmanaged<WorkstationKeyRelay>.fromOpaque(context).takeUnretainedValue()
            return relay.handle(proxy: proxy, type: type, event: event) ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else { return false }
        tap = port
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    func stop() {
        forwarding = false
        if let tap { CFMachPortInvalidate(tap) }
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        tap = nil
        runLoopSource = nil
    }

    func reenableIfNeeded() {
        if let tap, !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    private func handle(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        if type == .keyDown || type == .keyUp {
            guard forwarding else { return false }
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let modifiers = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
            guard let key = BrightnessSupport.brightnessFunctionKeyEvent(
                keyCode: keyCode, isKeyDown: type == .keyDown,
                isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                hasModifiers: !modifiers.isEmpty, functionKeysAdjustBrightness: false
            ) else { return false }
            relayBrightness(key, event: event, proxy: proxy)
            return true
        }
        if type.rawValue == CleaningSystemKeyEvent.systemDefinedEventTypeRawValue {
            guard forwarding, let media = NSEvent(cgEvent: event),
                  let key = BrightnessSupport.brightnessKeyEvent(subtype: Int(media.subtype.rawValue), data1: media.data1) else {
                return false
            }
            relayBrightness(key, event: event, proxy: proxy)
            return true
        }
        guard type == .flagsChanged else { return false }
        let previous = capsOn
        capsOn = event.flags.contains(.maskAlphaShift)
        guard forwarding, capsOn != previous,
              event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_CapsLock) else { return false }
        // Deskflow discards Caps Lock on the receiving end.
        post(kVK_F20, event: event, proxy: proxy)
        return false
    }

    private func relayBrightness(_ key: BrightnessSupport.BrightnessKeyEvent, event: CGEvent, proxy: CGEventTapProxy) {
        // The Windows Deskflow client handles native volume and playback
        // keys. Brightness travels as an ordinary key to the Windows tray.
        if key.isKeyDown { post(key.delta < 0 ? kVK_F18 : kVK_F19, event: event, proxy: proxy) }
    }

    private func post(_ code: Int, event: CGEvent, proxy: CGEventTapProxy) {
        for isDown in [true, false] {
            guard let forwarded = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: isDown) else { continue }
            forwarded.flags = event.flags.subtracting(.maskAlphaShift)
            forwarded.tapPostEvent(proxy)
        }
    }
}

private final class FileHandleLogReader {
    private var pending = Data()
    private let onLine: (String) -> Void

    init(onLine: @escaping (String) -> Void) { self.onLine = onLine }

    func consume(_ bytes: Data) {
        pending.append(bytes)
        while let newline = pending.firstIndex(of: 10) {
            onLine(String(decoding: pending[..<newline], as: UTF8.self))
            pending.removeSubrange(...newline)
        }
        if pending.count > 65_536 { pending.removeAll(keepingCapacity: false) }
    }
}
