// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// Key presses owned by a display without a native HAL volume control.
enum ForkHardwareVolumeKeys {
    static func route(_ nsEvent: NSEvent, event: CGEvent, gate: inout NotchVolumeKeyGate) -> Bool {
        let service = BrightnessService.shared
        let code = Int32((nsEvent.data1 >> 16) & 0xffff)
        let state = (nsEvent.data1 >> 8) & 0xff
        guard let key = PreciseVolumeMediaKey(rawValue: code), key != .play else { return false }
        let id = service.hardwareAudioDisplayID
        let action = gate.handle(keyCode: code, state: state,
            isRepeat: nsEvent.data1 & 1 != 0, enabled: id != nil, acceptsNewPress: id != nil,
            hasVolume: id != nil, hasMute: id != nil,
            option: event.flags.contains(.maskAlternate), shift: event.flags.contains(.maskShift),
            commandOrControl: !event.flags.isDisjoint(with: [.maskCommand, .maskControl]))
        if action == .passThrough { return false }
        if action == .consume { return true }
        guard let id else { return false }
        let outputUID = AppVolumeMixer.shared.currentOutputDeviceUID
        let wantsFeedback = NotchVolumeKeyGate.playsFeedback(
            setting: VolumeFeedbackSound.enabled,
            option: event.flags.contains(.maskAlternate), shift: event.flags.contains(.maskShift))
        let fine = UserDefaults.standard.bool(forKey: DefaultsKey.preciseVolumeRollerEnabled)
            || (event.flags.contains(.maskAlternate) && event.flags.contains(.maskShift))
        DispatchQueue.main.async {
            // A DDC route has no native volume control to fall back to. Keep
            // its failed operation in the App instead of replaying it into the
            // system HUD (or a newly selected output).
            guard service.hardwareAudioDisplayID == id,
                  outputUID == AppVolumeMixer.shared.currentOutputDeviceUID else { return }
            var rejectedImmediately = false
            let completion: (Bool) -> Void = { applied in
                if !applied { rejectedImmediately = true }
            }
            if key == .mute { service.toggleHardwareMute(for: id, completion: completion) }
            else { service.stepHardwareAudio(key == .volumeUp ? 1 : -1, fine: fine, completion: completion) }
            // DDC publishes intent synchronously; sound and the island must not
            // wait for the monitor's slow write/readback round trip.
            if !rejectedImmediately, wantsFeedback, outputUID == AppVolumeMixer.shared.currentOutputDeviceUID {
                VolumeFeedbackSound.shared.schedule(force: true)
            }
        }
        return true
    }
}
