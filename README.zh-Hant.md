# MatchSticks Driver Station

[English](README.md) | [简体中文](README.zh-CN.md) | **繁體中文（香港）** | [Español](README.es.md) | [Français](README.fr.md) | [Türkçe](README.tr.md) | [Português (Brasil)](README.pt-BR.md) | [עברית](README.he.md)

MatchSticks Driver Station 是一款免費的 **macOS 原生 FRC 駕駛站**，給習慣用 Mac 操作機械人的隊伍使用。它同時支援 **roboRIO 1.0 與 roboRIO 2.0**（NI 協定），並實驗性支援 **SystemCore**（MRCCOMM V2）；介面嚴格遵循 Apple 設計語言——用起來像一個真正的 Mac 應用程式，而不是移植品。

[**下載最新版本**](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [**在 GitHub 上點 Star**](https://github.com/LYT259/MatchSticks-DriverStaion) · [回報問題](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ **僅限練習。** 第三方駕駛站不得用於正式比賽（規則 R710 / R901）。MatchSticks Driver Station 是練習、除錯與台架測試工具。

## 快速上手

1. **下載**：在 [Releases 頁](https://github.com/LYT259/MatchSticks-DriverStaion/releases) 下載 macOS 的 `.dmg`，把 **MatchSticks Driver Station** 拖入 **Applications**。
2. **首次開啟**：macOS 15 及以後需要到 **系統設定 → 私隱與保安 →「仍要開啟」** 確認一次（免費、未經公證的分發方式，每台 Mac 只需一次）。
3. **連線機械人**：填入隊號，選擇 roboRIO 或 SystemCore，並在 macOS 詢問時允許 **區域網絡** 權限——連不上機械人時先檢查這個權限。還沒有機械人？在 Connection 頁啟動 **內置 roboRIO 模擬器**，就能駕駛一台虛擬機械人。

介面語言：**简体中文 / English**。

## 它能做什麼

- **駕駛** —— Teleop / Autonomous / Test，Enable / Disable，帶 FMS Foghorn 音效的 **E-Stop**、E-Stop 重設、聯盟站位與比賽計時，遠端 **重啟 roboRIO** 和 **重啟機械人程式**。
- **像正式比賽一樣練習** —— Practice 時間線重播 2022–2026 的官方賽程，帶階段音效、可拖動調整的分段時長和 A-Stop，沒有 FMS 也能完整演練一場比賽。
- **隨時隨地連線** —— 透過 mDNS、靜態 `10.T.E.2`、USB 或手動 IP 找到 roboRIO；先探測 Radio（OM5P 或 Cudy TR1200 等第三方路由器）再連機械人；在 Clash Verge 系統代理與 TUN 模式下保持直連，不用加規則。
- **用手柄開車** —— 支援所有 HID 操縱桿與遊戲手柄（Attack3、Extreme 3D Pro、Xbox、PlayStation、Logitech、冰原狼 4 等），有真實的手柄外觀圖、即時軸 / 按鍵 / POV 顯示、槽位排序與槽位鎖定。
- **看清機械人狀態** —— Robot 頁顯示鏈路品質與丟包率、每核 CPU、記憶體、磁碟、CAN 匯流排健康度、電源故障計數與版本資訊，還有電池電壓、CPU 和鏈路品質的歷史曲線。
- **讀懂機械人** —— 機械人主控台、錯誤訊息和駕駛站事件流集中在一處。
- **留下記錄** —— 每次連線都會寫出可直接用 AdvantageScope 開啟的 `.dslog` 與 `.wpilog`；收發包可以錄製下來，再用模擬器逐位元組重播。
- **安全優先** —— 未連線、E-Stop 鎖存或看門狗異常時拒絕使能；通訊中斷或應用程式凍結時自動讓機械人失能。
- **迷你駕駛站** —— 一個始終置頂的小視窗，顯示狀態、Enable / Disable / E-Stop 與電池，適合放第二塊螢幕。
- **內置 WebUI** —— 在瀏覽器開啟 `http://127.0.0.1:6768` 即可檢視日誌、設定與安全狀態（僅本機）。
- **快捷鍵** —— `Space` 急停 · `Enter` 失能 · `[ + ] + \` 使能 · `Esc + I` 急停重設 · `F1` 重掃手柄。

## 下載

| 平台 | 下載 |
| --- | --- |
| macOS 14+（Apple Silicon 與 Intel） | `MatchSticks-DriverStaion-<版本>.dmg` —— universal 版，在每個 Release 的 **Assets** 區域 |
| Windows | **不提供** —— Windows 只參與自動化測試，沒有可安裝的 App |
| Linux | **不提供** —— Linux 只參與自動化測試，沒有可安裝的 App |

用同一 Release 裡的 `SHA256SUMS` 校驗下載（`shasum -a 256 -c SHA256SUMS`）。

## 如何更新

- 應用程式啟動時會檢查更新並在 **背景自動下載** 新版本。工具列出現一個圓形下載按鈕，點一下可看到 0% → 100% 的進度，下載完成後再點一下即可 **重啟並安裝**。
- 在設定裡選擇 **stable** 或 **beta** 通道。兩條通道讀同一個發佈源，beta 版本只會推送給選擇 beta 通道的用戶。
- 機械人 **使能中**、**已連線** 或 **急停鎖存** 時不允許為更新重啟——按鈕會說明原因。沒有強制更新，也沒有全螢幕彈窗。
- GitHub 暫時連不上（比如剛連上機械人 Radio 的網絡）時，應用程式會在背景持續重試，不會打擾操作。
- **從 v0.1.0-alpha.7 或更早版本升級？** 2026 年 11 月更換了更新簽名密鑰，舊版本無法驗證新更新——請 **手動安裝一次** v0.1.0-beta.20261128.1 或更新版本，之後應用內更新恢復正常。

## 已知問題與限制

- **僅限練習** —— 不得用於正式比賽。
- **僅 macOS。** Windows 與 Linux 只在協定核心層面參與驗證，沒有可安裝的 App。
- **真機聯調仍在進行** —— 實體手柄震動、SystemCore 鏡頭串流等已在協定側實現，等待台架驗證（見倉庫內的台架手冊）。
- **應用內更新對真實 GitHub 發佈源的升級尚未在真實客戶端上實測**；Cloudflare 鏡像尚未部署。如果沒看到更新，請直接從 Releases 頁下載 `.dmg`。

## 私隱

- 應用程式完全在你的 Mac 上執行。機械人連線、日誌與錄製檔案都留在這台電腦上。
- 除了機械人，唯一的網絡流量是 **更新檢查**——從 GitHub 下載發佈源。不會上載任何關於機械人或隊伍的資訊。

## 文件語言

README 與 Release 說明提供 **English、简体中文、繁體中文（香港）、Español、Français、Türkçe、Português (Brasil)、עברית** 八種語言。應用程式介面語言為 **简体中文 / English**。

## 回饋與支援

- 發現問題或有想法？請提 [Issue](https://github.com/LYT259/MatchSticks-DriverStaion/issues)。
- 如果 MatchSticks Driver Station 對你的隊伍有幫助，歡迎 [點一個 Star](https://github.com/LYT259/MatchSticks-DriverStaion)。

## 開發者

建構方法、倉庫結構、分支模型、三平台驗證門禁與發佈規則見 [docs/development.md](docs/development.md) 與 [docs/release-kit.md](docs/release-kit.md)；架構決策見 [docs/decisions/](docs/decisions/)。

## 授權與署名

- 授權：**Apache-2.0**（見 [LICENSE](LICENSE)）。
- 協定事實來源：[docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md) 與 [frcnetworking.readthedocs.io](https://frcnetworking.readthedocs.io/)。
- MatchSticks Driver Station 是獨立專案，與 FIRST 及 Apple 無關聯。
