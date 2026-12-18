# 與 Windows 共用區網輸入

Magic Keyboard 與 Magic Trackpad 固定配對到 Mac。兩個 App 隨包提供 Deskflow 1.27.0 的輸入引擎，由各 App 管理啟動、連線和配對。Windows 能接收鍵盤、游標、點擊與捲動。macOS 多指手勢留在 Mac 本機。

1. 讓兩台電腦連上同一個區域網路。在 Mac 的「設定 → 能源 → 顯示控制」啟用「Windows 工作台切換」，並依 macOS 提示允許輔助使用和區域網路。
2. 在 Mac 按「產生配對碼」。在 Windows 的「Mac 配件控制 → 螢幕 → 區網輸入」貼上配對碼，再按「配對並連線」。配對碼三分鐘後失效。兩端會顯示連線狀態。
3. 確認兩台電腦的螢幕接孔設定。若要在 Windows 登入畫面使用共用鍵盤與觸控板，在 Windows 啟用「登入畫面接管」並核准系統提示。既有使用者可從同一頁移轉已啟用的服務。
4. 用 Control + Command + 反斜線（\）往返兩端。兩端都更新後，原畫面會淡出，播放短提示音，Windows 會對 PA328QV 發送 DDC/CI 指令，目標畫面再淡入。

既有配對會在實用小工具重新啟動時自動更新快捷鍵。當 Windows 接管輸入時，Mac 會將 Caps Lock 轉送給 Windows 的中英切換功能。若 Mac 顯示 Caps Lock 轉送無法啟動，請在「隱私權與安全性 → 輸入監控」允許實用小工具並重新開啟。

螢幕喚醒或 Mac 解鎖後，實用小工具會檢查 Deskflow 的鍵鼠擷取，必要時重啟引擎。Mac 鎖定時會暫停轉送，讓鍵盤與觸控板可操作 Mac 的登入畫面。若共享螢幕在待機時自行轉到 Windows，或 Windows 接管輸入期間失去連線，Mac 會在影像連線可用時嘗試取回畫面。解鎖 Mac 後會自動恢復區網輸入。此流程沿用 macOS 的睡眠設定，也無須重新配對。

兩端只交換公開憑證指紋，私鑰留在自己的設定資料夾。剪貼簿同步已關閉。請透過實用小工具管理同一個伺服器。共用螢幕的輸入切到 Windows 時，Mac 仍需有可用桌面。若闔蓋造成 Deskflow 找不到作用中顯示器，打開上蓋並重啟伺服器。Mac 的日誌位於 `~/Library/Application Support/Vorssaint Workstation/deskflow-server.log`。

建置會驗證並封裝 [Deskflow 1.27.0 發行資產與原始碼](https://github.com/deskflow/deskflow/releases/tag/v1.27.0)。內建引擎仍為獨立的背景程序，App 本體負責設定、憑證配對與畫面切換。

## 有線路由自動修復

USB 乙太網路重接後，若 macOS 為同網段 Windows 留下經過閘道的暫存主機路由，可安裝事件觸發的背景服務。先用 `xcrun swiftc -O Tools/WorkstationRouteWatcher.swift -o <監聽程式路徑>` 建置，再於有線連線正常時執行 `sudo sh Tools/workstation-route-recovery.sh install <介面> <網卡MAC位址> <Mac IPv4> <Windows IPv4> <閘道 IPv4> <監聽程式路徑>`。用同一條安裝指令可更新先前的輪詢版。

背景服務在啟動時，以及 macOS 通知指定介面的鏈路或 IPv4 發生變動時才檢查路由。每次變動後短暫複查，以涵蓋 DHCP 與路由先後恢復的情況。服務只接受同一個 /24 內的三個不同 IPv4 位址。只有指定網卡與 Mac 位址已恢復，而且 Windows 的暫存主機路由確實經過指定閘道時，才清除該筆路由。連線會由既有的 Deskflow 重連機制接手。

移除服務可執行 `sudo sh Tools/workstation-route-recovery.sh uninstall`。
