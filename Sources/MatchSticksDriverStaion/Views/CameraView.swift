import SwiftUI
import DSCore

// MARK: - 摄像头显示槽位（MOCK 通道；真实 SystemCore 流协议待实测）
//
// 数据源：MatchSticksDriverStaionSim 的自定义 MOCK 通道（默认 http://127.0.0.1:6769/frame.jpg，单帧 JPEG）。
// 交互按 First DS 的限流习惯收敛为「点按刷新 + ≥1s 限流」，无自动轮询。
// 真实流协议核查（协议档案待实测清单）后替换数据源，UI 槽位保留。

enum CameraMockStatus: Equatable, Sendable {
    case notRefreshed
    case rateLimited(Double)
    case invalidAddress
    case fetching
    case failed(String)
    case notJPEG
    case updated(byteCount: Int)

    var displayText: String {
        switch self {
        case .notRefreshed:
            return tr("未刷新")
        case .rateLimited(let seconds):
            return tr("限流中（%.0fs 后可再刷）", seconds)
        case .invalidAddress:
            return tr("地址无效")
        case .fetching:
            return tr("获取中…")
        case .failed(let message):
            return tr("失败：%@", message)
        case .notJPEG:
            return tr("失败：非 JPEG 响应")
        case .updated(let byteCount):
            let kb = max(1, Int((Double(max(0, byteCount)) / 1024.0).rounded()))
            return tr("已更新（%d KB）", kb)
        }
    }
}

struct CameraMockPanel: View {
    @State private var host = "127.0.0.1:6769"
    @State private var image: NSImage?
    @State private var status: CameraMockStatus = .notRefreshed
    @State private var lastFetchedAt: Date?
    @ObservedObject private var language = LanguageManager.shared
    private let limiter = RateLimiter(minInterval: 1.0)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                DSBadge(text: "MOCK", color: DSTheme.warning, symbol: "video")
                Text(tr("摄像头画面（模拟器图像源）")).font(.system(size: 12, weight: .medium))
                Spacer()
                Text(status.displayText).font(.caption).foregroundStyle(DSTheme.textSecondary).monospacedDigit()
                Button {
                    refresh()
                } label: {
                    Label(tr("刷新"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(DSActionStyle())
            }
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(DSTheme.canvas)
                if let image {
                    ImageView(image: image)
                        .padding(8)
                } else {
                    DSEmptyState(symbol: "video.slash", title: tr("点「刷新」从 MOCK 通道取一帧"), minHeight: 170)
                }
            }
            .frame(height: 190)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.line))
            Text(tr("真实 SystemCore 摄像头流协议尚未核查（无实机）——本通道仅为模拟器自定义 MOCK，接入真机时按抓包事实替换（协议档案「待实测」清单）。"))
                .font(.caption).foregroundStyle(DSTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func refresh() {
        guard limiter.allow() else {
            status = .rateLimited(limiter.retryAfterSeconds())
            return
        }
        let target = host.hasPrefix("http") ? host : "http://\(host)"
        let url = URL(string: target.hasSuffix("/frame.jpg") ? target : target + "/frame.jpg")
        guard let url else { status = .invalidAddress; return }
        status = .fetching
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: request) { data, response, error in
            DispatchQueue.main.async {
                if let error {
                    status = .failed(error.localizedDescription)
                    return
                }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let data, data.count > 4, data.prefix(2) == Data([0xFF, 0xD8]),
                      let fetched = NSImage(data: data) else {
                    status = .notJPEG
                    return
                }
                image = fetched
                lastFetchedAt = Date()
                status = .updated(byteCount: data.count)
            }
        }.resume()
    }
}

struct CameraView: View {
    let model: DSModel

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                DSPanel(title: tr("摄像头"), subtitle: tr("模拟器 MOCK 图像源（真实 SystemCore 流协议待实测）")) {
                    CameraMockPanel()
                }
            }
            .padding(24)
        }
    }
}

private struct ImageView: NSViewRepresentable {
    let image: NSImage
    func makeNSView(context: Context) -> NSImageView {
        let v = NSImageView()
        v.imageScaling = .scaleProportionallyUpOrDown
        return v
    }
    func updateNSView(_ v: NSImageView, context: Context) { v.image = image }
}
