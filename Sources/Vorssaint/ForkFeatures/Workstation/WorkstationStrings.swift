// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

struct WorkstationSwitchStrings {
    let title: String
    let description: String
    let deskflowServer: String
    let macInput: String
    let windowsInput: String
}

extension FeatureStrings {
    static func workstationSwitch(_ language: AppLanguage) -> WorkstationSwitchStrings {
        switch language {
        case .nl:
            return .init(title: "Windows-werkplek wisselen", description: "Wissel de gedeelde scherminvoer en deel het toetsenbord en de muis via Deskflow.",
                         deskflowServer: "Deskflow-server op lokaal netwerk starten", macInput: "Mac-ingang", windowsInput: "Windows-ingang")
        case .zhTW, .zhHK:
            return .init(title: "Windows 工作台切換", description: "切換共用螢幕輸入，並用 Deskflow 共用鍵盤與滑鼠。", deskflowServer: "啟動 Deskflow 區網伺服器",
                         macInput: "Mac 接孔", windowsInput: "Windows 接孔")
        case .zhHans:
            return .init(title: "Windows 工作台切换", description: "切换共用显示器输入，并用 Deskflow 共用键盘与鼠标。", deskflowServer: "启动 Deskflow 局域网服务器",
                         macInput: "Mac 接口", windowsInput: "Windows 接口")
        default:
            return .init(title: "Windows workstation switching", description: "Switch the shared display input and share the keyboard and mouse through Deskflow.", deskflowServer: "Start Deskflow LAN server",
                         macInput: "Mac input", windowsInput: "Windows input")
        }
    }
}
