// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum DisplayHiDPIAvailability {
    static let profilesKey = "virtualHiDPIProfilesLocalV1"
    static let requestsKey = "nativeHiDPIActivationRequestsLocalV1"

    static var isActive: Bool {
        AppFeature.displayHiDPI.isAvailable && AppFeature.brightness.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.brightnessControlEnabled)
    }

    static func migrateInstall(in defaults: UserDefaults) {
        guard defaults.object(forKey: AppFeature.displayHiDPI.availabilityKey) == nil,
              defaults.object(forKey: AppFeature.brightness.availabilityKey) as? Bool != false,
              [profilesKey, requestsKey].contains(where: { key in
                  guard let data = defaults.data(forKey: key),
                        let entries = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                  else { return false }
                  return !entries.isEmpty
              }) else { return }
        defaults.set(true, forKey: AppFeature.displayHiDPI.availabilityKey)
    }
}

struct DisplayHiDPIStrings {
    let title: String
    let summary: String

    static func localized(_ language: AppLanguage) -> Self {
        switch language {
        case .zhTW, .zhHK:
            return .init(title: "外接顯示器 HiDPI", summary: "調整外接顯示器的原生或虛擬 HiDPI 縮放，並保留安全復原。")
        case .zhHans:
            return .init(title: "外接显示器 HiDPI", summary: "调整外接显示器的原生或虚拟 HiDPI 缩放，并保留安全恢复。")
        default:
            return .init(title: "External Display HiDPI", summary: "Set native or virtual HiDPI scaling for external displays with recovery safeguards.")
        }
    }
}
