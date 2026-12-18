// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
#if canImport(DisplayRecoverySupport)
import DisplayRecoverySupport
#endif

/// One physical monitor card, shared by Settings and the menu panel.
struct DisplayHardwareControls: View {
    let display: BrightnessDisplay
    var compact = false
    @ObservedObject private var hardware = BrightnessService.shared
    @ObservedObject private var audio = AppVolumeMixer.shared
    @State private var width = "1920"
    @State private var height = "1080"
    @State private var selectedRate: Double?
    @State private var details = false
    @State private var nativeOnly = true
    @State private var selectionEdited = false
    @State private var advancedHiDPI = false
    @State private var correctNativePanel = false
    @State private var panelWidth = ""
    @State private var panelHeight = ""

    private var state: DisplayHardwareState? { hardware.hardwareControls[display.id] }

    var body: some View {
        if !display.isBuiltIn, display.isActive {
            VStack(alignment: .leading, spacing: compact ? 5 : 10) {
                if hardware.usesHardwareAudioControls(for: display),
                   let volume = state?.values[.volume] {
                    controlSlider(.volume, label: DisplayControlText.volume, value: volume)
                    VolumeFeedbackSoundToggle(compact: compact)
                    HStack {
                        Toggle(DisplayControlText.mute, isOn: Binding(
                            get: { state?.values[.mute].map { $0.current == 1 } ?? (state?.values[.volume]?.current == 0) },
                            set: { _ in toggleMute() }))
                            .toggleStyle(.checkbox)
                            .disabled(state?.pending.contains(.mute) == true)
                        Spacer()
                        if state?.pending.contains(.volume) == true { ProgressView().controlSize(.mini) }
                    }
                } else if (hardware.usesHardwareAudioControls(for: display)),
                          state?.values[.mute] != nil {
                    Toggle(DisplayControlText.mute, isOn: Binding(
                        get: { state?.values[.mute]?.current == 1 },
                        set: { _ in toggleMute() }))
                        .toggleStyle(.checkbox)
                }
                if !compact {
                    if let contrast = state?.values[.contrast] {
                        controlSlider(.contrast, label: DisplayControlText.contrast, value: contrast)
                    }
                    if state?.values[.volume] != nil {
                        Picker(DisplayControlText.audio, selection: Binding(
                            get: { hardware.boundAudioUID(for: display.id) ?? "" },
                            set: { hardware.bindAudio($0.isEmpty ? nil : $0, to: display.id) })) {
                            Text(DisplayControlText.none).tag("")
                            ForEach(audio.outputDevices.filter(\.canBeDefaultOutput), id: \.uid) { device in
                                Text(device.name).tag(device.uid)
                            }
                        }
                        if !AXIsProcessTrusted() {
                            Button(DisplayControlText.needsPermission) { Permissions.shared.requestAccessibility() }
                                .buttonStyle(.link)
                        }
                    }
                    if let state, state.values.isEmpty {
                        Text(DisplayControlText.unsupported).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let error = state?.failure { Text(error).font(.caption).foregroundStyle(.orange) }
            }
            .font(compact ? .system(size: 11) : .body)
            .onAppear {
                audio.syncWithPreferences()
            }
        }
    }

    private func toggleMute() {
        hardware.toggleHardwareMute(for: display.id) { applied in
            if applied, hardware.hardwareAudioDisplayID == display.id {
                VolumeFeedbackSound.shared.schedule()
            }
        }
    }

    private func controlSlider(_ control: DisplayHardwareControl, label: String,
                               value: DisplayHardwareValue) -> some View {
        HStack(spacing: 8) {
            Text(label).frame(minWidth: compact ? 45 : 70, alignment: .leading)
            Slider(value: Binding(get: { state?.values[control]?.normalized ?? value.normalized },
                                  set: { target in
                                      hardware.setHardwareControl(control, value: target, for: display.id) { applied in
                                          if applied, control == .volume,
                                             hardware.hardwareAudioDisplayID == display.id {
                                              VolumeFeedbackSound.shared.schedule()
                                          }
                                      }
                                  }), in: 0...1)
                .accessibilityLabel("\(display.name) · \(label)")
            Text("\(Int((value.normalized * 100).rounded()))%")
                .monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
        }
    }

}
