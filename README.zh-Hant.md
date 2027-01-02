# MatchSticks Driver Station

[English](README.md) | [简体中文](README.zh-CN.md) | **繁體中文（香港）** | [Español](README.es.md) | [Français](README.fr.md) | [Türkçe](README.tr.md) | [Português (Brasil)](README.pt-BR.md) | [עברית](README.he.md)

一款給用 Mac 的 FRC 隊伍用的免費駕駛站。支援 roboRIO 1.0 / 2.0（NI 協定），並實驗性支援 SystemCore（MRCCOMM V2）。介面按 Apple 的設計語言來做，有簡體中文和英文兩種語言。

[下載](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [Star](https://github.com/LYT259/MatchSticks-DriverStaion) · [問題回報](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ 僅限練習。第三方駕駛站不得用於正式比賽（R710 / R901）。

## 能做什麼

- Teleop、Autonomous、Test 三種模式，Enable / Disable，帶 FMS Foghorn 音效的急停，聯盟站位與比賽計時，遠端重啟 roboRIO 或機械人程式。
- Practice 時間線重播 2022–2026 的官方賽程，帶階段音效、可調分段和 A-Stop，沒有 FMS 也能完整練一場。
- 透過 mDNS、`10.T.E.2`、USB 或手動 IP 連線；先檢查 Radio（OM5P、Cudy TR1200 等第三方路由器）。按 Cudy 教學設定時 Radio IP 留空，DS 探測 `10.T.E.1`，roboRIO 透過 IP/MAC 綁定使用 `10.T.E.2`。在 Clash Verge 代理和 TUN 下不用加規則，詳見 `docs/bench-checklist.md`。
- 支援任何 HID 操縱桿或手柄，有真實的手柄圖、即時軸和按鍵、槽位排序與鎖定。
- Robot 頁顯示鏈路品質、CPU、記憶體、磁碟、CAN 健康度、電源故障，以及電池、CPU、鏈路品質的歷史曲線。
- 機械人主控台、錯誤訊息和駕駛站事件集中在一處。每次連線都會寫出可在 AdvantageScope 開啟的 `.dslog` 和 `.wpilog`。
- 未連線、急停鎖存、看門狗異常或全域停機監聽未就緒時拒絕使能。Enable 和 Practice 都需要輸入監控（Input Monitoring）權限；權限或監聽器失效、進入 macOS 安全輸入（Secure Event Input）時，立即失能並中止 Practice。
- 一個始終置頂的迷你駕駛站小視窗、本機 WebUI `http://127.0.0.1:6768`，以及 `[ + ] + \` 使能組合鍵。
- 使能或 Practice 運行時，在其他應用程式或輸入框中也可按 Space 急停、按主鍵盤或小鍵盤 Enter 失能，未完成的輸入不會被提交。
- 內置 roboRIO 模擬器，沒有機械人也能走通整個流程。

## 下載

| 平台 | 下載 |
| --- | --- |
| macOS 14+（Apple Silicon 與 Intel） | `MatchSticks-DriverStaion-<版本>.dmg`，universal 版，在每個 Release 的 Assets 裡 |
| Windows | 不提供。Windows 只參與自動化測試。 |
| Linux | 不提供。Linux 只參與自動化測試。 |

下載後用同一 Release 裡的 `SHA256SUMS` 校驗。

## 安裝

1. 開啟 `.dmg`，把應用程式拖入 Applications。
2. macOS 15 及以後，在「系統設定 → 私隱與保安」裡點一次「仍要開啟」。應用程式免費、未經公證。
3. 填隊號，選 roboRIO 或 SystemCore，彈出區域網絡權限時允許。找不到機械人先檢查這個權限。
4. 開啟「權限與幫助」，允許「輸入監控」，再按「重新檢測」。仍未就緒就退出並重開應用程式。只有自動化本機回環模擬探針可以豁免，手動連接模擬器也需要授權。

## 更新

應用程式啟動時會連 GitHub 檢查更新，並在背景下載。下載中顯示藍底白字百分比小膠囊；藍色圓圈表示已就緒，點一下重啟安裝。機械人使能中、已連線或急停鎖存時顯示鎖。通道（stable / beta）在設定裡選。下載就緒時直接退出，會在退出時安裝，不會自動重開。

v0.1.0-alpha.7 及更早版本無法驗證新的更新簽名。請手動安裝一次 v0.1.0-beta.20261128.1 或更新版本，之後應用內更新恢復。

## 限制

- 不能用於正式比賽。
- 只有 macOS。
- 真機聯調還在進行，手柄震動和 SystemCore 鏡頭串流等待台架驗證。
- 全域停機鍵和使能門禁只經過自動化測試和本機模擬器驗證。真實的「輸入監控」授權、真實背景按鍵和真實機械人硬件尚未測試。
- 應用內更新對真實 GitHub 發佈源還沒在真實客戶端上驗證過。看不到更新就直接下載 `.dmg`。

## 私隱

所有東西都在你的 Mac 上執行。機械人連線、日誌和錄製檔案不會離開這台電腦。每次使能亦會在本機另存一份診斷記錄，14 天後自動刪除。設定裏的「共享診斷數據」預設關閉；開啟後，每次使能結束會把這份記錄上傳給開發者。記錄載有隊伍號碼和機械人 IP 位址，不含手柄輸入和機械人程式輸出。除此之外，只有更新檢查會存取 GitHub。

## 語言

這份 README 和 Release 說明提供 English、简体中文、繁體中文（香港）、Español、Français、Türkçe、Português (Brasil)、עברית。應用程式本身只有簡體中文和英文。

## 開發者

建構方法、分支模型、驗證門禁和發佈規則見 [docs/development.md](docs/development.md) 與 [docs/release-kit.md](docs/release-kit.md)。

## 授權

Apache-2.0，見 [LICENSE](LICENSE)。協定參考：[docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md)。與 FIRST、Apple 無關聯。
