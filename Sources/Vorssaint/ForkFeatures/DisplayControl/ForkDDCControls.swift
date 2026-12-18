// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

extension BrightnessService {
    // MARK: - Hardware contrast and audio (same serial I2C queue as brightness)

    func ddcReadControl(_ code: UInt8, for id: CGDirectDisplayID,
                                service: CFTypeRef, chip: UInt32) -> DisplayHardwareValue? {
        guard case let .replied(current, maximum) = ddcProbe(code, for: id, service: service, chip: chip) else { return nil }
        return DisplayHardwareValue(current: current, maximum: maximum)
    }

    /// Explicit audio UID binding; a monitor name alone never takes ownership of volume keys.
    func bindAudio(_ uid: String?, to id: CGDirectDisplayID) {
        guard let identity = hardwareControls[id]?.identity else { return }
        var bindings = UserDefaults.standard.dictionary(forKey: DisplayHardwarePreferences.audioBindings) as? [String: String] ?? [:]
        bindings = bindings.filter { $0.value != identity }
        if let uid, !uid.isEmpty { bindings[uid] = identity }
        UserDefaults.standard.set(bindings, forKey: DisplayHardwarePreferences.audioBindings)
        AppVolumeMixer.shared.refreshMonitorOutput()
        objectWillChange.send()
        PreciseVolumeRollerService.shared.syncWithPreferences()
    }

    func boundAudioUID(for id: CGDirectDisplayID) -> String? {
        guard let identity = hardwareControls[id]?.identity else { return nil }
        let bindings = UserDefaults.standard.dictionary(forKey: DisplayHardwarePreferences.audioBindings) as? [String: String] ?? [:]
        return bindings.first { $0.value == identity }?.key
    }

    /// The selected output's explicit binding keeps the fork control surface;
    /// other monitors use the official speaker row when it is available.
    func usesHardwareAudioControls(for display: BrightnessDisplay) -> Bool {
        guard display.audio != nil else { return true }
        guard let uid = AppVolumeMixer.shared.currentOutputDeviceUID else { return false }
        return boundAudioUID(for: display.id) == uid
    }

    var hardwareAudioDisplayID: CGDirectDisplayID? {
        let mixer = AppVolumeMixer.shared
        guard let uid = mixer.currentOutputDeviceUID else { return nil }
        let output = mixer.outputDevices.first { $0.uid == uid }
        let binding = (UserDefaults.standard.dictionary(forKey: DisplayHardwarePreferences.audioBindings) as? [String: String])?[uid]
        let monitors = displays.filter { $0.isActive && !$0.isBuiltIn }.map { display -> DisplayKeyRoutingSupport.Monitor in
            let state = hardwareControls[display.id]
            return .init(id: display.id, identity: state?.identity ?? "unavailable:\(display.id)",
                         name: display.name, supportsVolume: state?.values[.volume] != nil)
        }
        return DisplayKeyRoutingSupport.audioDisplay(nativeVolumeAvailable: mixer.systemOutputVolume != nil,
            displayTransport: output?.isDisplayAudio == true, outputName: output?.name ?? "",
            explicitIdentity: binding, monitors: monitors)
    }

    func stepHardwareAudio(_ direction: Int, fine: Bool, completion: @escaping (Bool) -> Void) {
        guard let id = hardwareAudioDisplayID, let current = hardwareControls[id]?.values[.volume] else {
            completion(false); return
        }
        let delta = (fine ? 1.0 / 64.0 : 1.0 / 16.0) * Double(direction)
        let target = min(1, max(0, current.normalized + delta))
        // Publish unmute intent before the volume notice, without waiting for DDC.
        if target > 0, hardwareControls[id]?.values[.mute]?.current == 1 {
            setHardwareControl(.mute, value: 0, for: id) { [weak self] applied in
                if !applied { self?.showHardwareAudioOSD(for: id) }
            }
        }
        setHardwareControl(.volume, value: target, for: id, showOSD: true, completion: completion)
    }

    func toggleHardwareMute(for id: CGDirectDisplayID, completion: @escaping (Bool) -> Void = { _ in }) {
        guard let state = hardwareControls[id] else { completion(false); return }
        if let muted = state.values[.mute] {
            setHardwareControl(.mute, value: muted.current == 1 ? 0 : 1, for: id,
                               showOSD: true, completion: completion)
        } else if let volume = state.values[.volume] {
            if volume.current > 0 { audibleLevels[state.identity] = volume.current }
            let restored = audibleLevels[state.identity]
            guard volume.current > 0 || restored != nil else { completion(false); return }
            let target = volume.current > 0 ? 0 : Double(restored!) / Double(volume.maximum)
            setHardwareControl(.volume, value: target, for: id, showOSD: true, completion: completion)
        } else { completion(false) }
    }

    func setHardwareControl(_ control: DisplayHardwareControl, value: Double, for id: CGDirectDisplayID,
                            showOSD: Bool = false, completion: @escaping (Bool) -> Void = { _ in }) {
        guard value.isFinite, var state = hardwareControls[id], let old = state.values[control] else {
            completion(false); return
        }
        stateLock.lock()
        let route = hardwareRoutes[id]
        stateLock.unlock()
        guard let route, route.identity == state.identity else { completion(false); return }
        let desired: UInt16 = control == .mute ? (value >= 0.5 ? 1 : 2)
            : UInt16((min(1, max(0, value)) * Double(old.maximum)).rounded())
        let key = "\(id):\(control.rawValue)"
        hardwareRequests[key]?.cancel()
        hardwareSequence &+= 1
        let revision = hardwareSequence
        stateLock.lock()
        hardwareRevision[key] = revision
        stateLock.unlock()
        if old.confirmed { hardwareConfirmed[key] = old }
        let rollback = hardwareConfirmed[key] ?? old
        state.values[control] = DisplayHardwareValue(current: desired, maximum: old.maximum, confirmed: false)
        state.pending.insert(control)
        state.failure = nil
        updateForkHardwareControls { $0[id] = state }
        if showOSD { showHardwareAudioOSD(for: id) }
        let job = DispatchWorkItem { [weak self] in
            guard let self else { completion(false); return }
            self.hardwareRequests[key] = nil
            self.workQueue.async {
                self.stateLock.lock()
                let superseded = self.hardwareRevision[key] != revision
                let valid = self.hardwareRoutes[id]?.identity == route.identity
                    && self.hardwareRoutes[id]?.service === route.service
                self.stateLock.unlock()
                // A newer intent owns the result and any error recovery. Do not
                // spend a slow DDC round trip on an already obsolete queued write.
                guard !superseded else { DispatchQueue.main.async { completion(true) }; return }
                guard valid, Self.displayFingerprint(id) == route.fingerprint, CGDisplayIsOnline(id) != 0 else {
                    DispatchQueue.main.async { completion(false) }; return
                }
                let accepted = self.ddcSend(to: id, service: route.service, chip: route.chipAddress,
                    packet: BrightnessSupport.writePacket(code: control.rawValue, value: desired))
                let reading = accepted ? self.ddcReadControl(control.rawValue, for: id, service: route.service, chip: route.chipAddress) : nil
                let confirmed = accepted && reading?.current == desired
                DispatchQueue.main.async {
                    guard self.hardwareControls[id]?.identity == route.identity else { completion(false); return }
                    if let reading { self.hardwareConfirmed[key] = reading }
                    guard self.hardwareRevision[key] == revision else { completion(true); return }
                    self.updateForkHardwareControls { controls in
                        controls[id]?.pending.remove(control)
                        if let reading {
                            controls[id]?.values[control] = reading
                            self.hardwareConfirmed[key] = reading
                        } else {
                            controls[id]?.values[control] = self.hardwareConfirmed[key] ?? rollback
                        }
                        if !confirmed { controls[id]?.failure = DisplayControlText.failed }
                    }
                    // Successful readback confirms the notice already on screen.
                    // Only a failed request needs a correction; never replay an old level.
                    if !confirmed, showOSD { self.showHardwareAudioOSD(for: id) }
                    completion(confirmed)
                }
            }
        }
        hardwareRequests[key] = job
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: job)
    }

    private func showHardwareAudioOSD(for id: CGDirectDisplayID) {
        guard let state = hardwareControls[id], let volume = state.values[.volume] else { return }
        let muted = state.values[.mute]?.current == 1 || volume.current == 0
        if !NotchService.shared.showVolume(volume.normalized, muted: muted) {
            BrightnessOSD.showVolume(displayID: id, volume: volume.normalized, muted: muted)
        }
    }

    /// VCP 0x60 is an enumeration of physical inputs. Keep it out of the
    /// normalized slider controls and share their serialized DDC transport.
    func workstationInput(for id: CGDirectDisplayID, from expected: UInt16? = nil, to target: UInt16? = nil,
                          checkBacklight: Bool = false,
                          completion: @escaping (WorkstationInputResult) -> Void) {
        stateLock.lock()
        let route = hardwareRoutes[id]
        stateLock.unlock()
        guard let route else { completion(.unavailable); return }
        workQueue.async {
            let result: WorkstationInputResult
            self.stateLock.lock()
            let valid = self.hardwareRoutes[id]?.service === route.service
                && self.hardwareRoutes[id]?.identity == route.identity
            self.stateLock.unlock()
            if !valid || Self.displayFingerprint(id) != route.fingerprint || CGDisplayIsOnline(id) == 0 {
                result = .unavailable
            } else if let reading = self.ddcReadControl(0x60, for: id, service: route.service, chip: route.chipAddress) {
                if let target, let expected, reading.current == expected {
                    let accepted = self.ddcSend(to: id, service: route.service, chip: route.chipAddress,
                        packet: BrightnessSupport.writePacket(code: 0x60, value: target))
                    result = accepted ? .sent : .unavailable
                } else if checkBacklight,
                          (self.ddcReadControl(0x10, for: id, service: route.service, chip: route.chipAddress)?.current ?? 0) == 0 {
                    result = .dark(reading.current)
                } else {
                    result = .current(reading.current)
                }
            } else {
                result = .unavailable
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    #if VORSSAINT_DEVELOPMENT
    func readHardwareForValidation(_ code: UInt8, for id: CGDirectDisplayID,
                                    completion: @escaping (DisplayHardwareValue?) -> Void) {
        stateLock.lock(); let route = hardwareRoutes[id]; stateLock.unlock()
        guard let route else { completion(nil); return }
        workQueue.async {
            let reading = Self.displayFingerprint(id) == route.fingerprint
                ? self.ddcReadControl(code, for: id, service: route.service, chip: route.chipAddress) : nil
            DispatchQueue.main.async { completion(reading) }
        }
    }
    #endif
}
