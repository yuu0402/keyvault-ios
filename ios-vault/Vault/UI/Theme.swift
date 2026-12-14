import SwiftUI
import Observation

// The old asset panel's quiet surfaces: thin borders, deep slate in the dark. Warm tones stay for risk.
enum Palette {
    private static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
                           blue: CGFloat(hex & 0xff) / 255, alpha: 1)
        })
    }
    static let accent = pair(0x0a6cff, 0x2f86ff)
    static let good = pair(0x16a34a, 0x4ade80)
    static let warn = Color(uiColor: .systemOrange)
    static let bad = pair(0xdc2626, 0xf87171)
    static let idle = Color.secondary
    static let canvas = pair(0xeef0f4, 0x000000)
    static let card = pair(0xffffff, 0x1c1c1e)
    static let inset = pair(0xe6e6ea, 0x2c2c2e)
    static let hairline = pair(0xe6e6ea, 0x2e2e32)
}

enum Metric {
    static let radius: CGFloat = 22
    static let smallRadius: CGFloat = 12
    static let gutter: CGFloat = 20
    static let gap: CGFloat = 12
}

struct Card<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: Metric.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Metric.radius, style: .continuous).strokeBorder(Palette.hairline))
            .shadow(color: .black.opacity(0.04), radius: 8, y: 3)
    }
}

/// A card with the asset panel's status edge.
struct StatusCard<Content: View>: View {
    let color: Color
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(.vertical, 13).padding(.leading, 16).padding(.trailing, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.card)
            .overlay(alignment: .leading) { Rectangle().fill(color).frame(width: 4) }
            .clipShape(RoundedRectangle(cornerRadius: Metric.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Metric.radius, style: .continuous).strokeBorder(Palette.hairline))
            .shadow(color: .black.opacity(0.04), radius: 8, y: 3)
            .contentShape(Rectangle())
    }
}

/// "能用 26" with its colour dot.
struct CountTag: View {
    let title: String
    let count: Int
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(title).foregroundStyle(.secondary)
            Text("\(count)").fontWeight(.semibold).monospacedDigit()
        }
        .font(.footnote)
        .padding(.horizontal, 11).padding(.vertical, 5)
        .overlay(Capsule().strokeBorder(Palette.hairline))
    }
}

struct SectionTitle: View {
    let title: String
    var trailing: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline)
            Spacer()
            if let trailing, let action {
                Button(action: action) {
                    HStack(spacing: 2) {
                        Text(trailing)
                        Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                    }
                    .font(.subheadline.weight(.medium))
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 6)
    }
}

/// Vendor icon (LobeHub Icons) on a small tile; a lettered tile when no vendor fits.
struct BrandTile: View {
    let item: KeyItem
    var model: String?
    var size: CGFloat = 36

    var body: some View {
        // A relay wears its own face, not the model maker's: its site icon when there is one, else its first letter.
        let brand = !item.isKey ? nil : model != nil || item.isDirect || item.isOfficialSite ? Brand.pick(item, model: model) : nil
        // Never for what is only on this phone: showing a list must not call anybody.
        let site = item.isKey && !item.isPhoneOwn && brand == nil && !item.isOfficialSite ? SiteIcons.shared.icon(item.hostText) : nil
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        ZStack {
            if let brand {
                Image("brand-" + brand).resizable().interpolation(.high).scaledToFit().frame(width: size * 0.62, height: size * 0.62)
            } else if let site {
                Image(uiImage: site).resizable().interpolation(.high).scaledToFit().frame(width: size * 0.7, height: size * 0.7)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.14, style: .continuous))
            } else if item.isKey {
                Text(item.missingURL ? String(item.label.prefix(1)) : Brand.letter(host: item.hostText))
                    .font(.system(size: size * 0.46, weight: .semibold, design: .rounded)).foregroundStyle(tint)
            } else {
                Image(systemName: "person").font(.system(size: size * 0.42)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .background(brand == nil && item.isKey ? AnyShapeStyle(tint.opacity(0.13)) : AnyShapeStyle(Palette.inset.opacity(0.6)), in: shape)
        .overlay(shape.strokeBorder(Palette.hairline))
        .accessibilityHidden(true)
    }

    /// A steady muted hue per site, so two unknown relays do not look alike.
    private var tint: Color {
        let seed = item.hostText.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 360 }
        return Color(hue: Double(seed) / 360, saturation: 0.45, brightness: 0.68)
    }
}

struct Pill: View {
    let text: String
    var symbol: String?
    var color: Color = .secondary
    var filled = false

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.caption2.weight(.bold)) }
            Text(text).font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .foregroundStyle(filled ? .white : color)
        .background(filled ? AnyShapeStyle(color) : AnyShapeStyle(color.opacity(0.14)), in: Capsule())
    }
}

enum Verdict {
    static func color(_ verdict: String) -> Color {
        switch verdict {
        case "match", "verified": Palette.good
        case "suspect": Palette.warn
        case "swapped", "unavailable", "invalid", "denied": Palette.bad
        case "downgraded": Palette.warn
        default: Palette.idle
        }
    }

    static func title(_ verdict: String) -> String {
        switch verdict {
        case "match": "符合"
        case "suspect": "可疑"
        case "swapped": "疑似偷换"
        case "unavailable": "不可用"
        case "downgraded": "疑似降级"
        case "insufficient": "证据不足"
        default: "还没检测"
        }
    }

    static func symbol(_ verdict: String) -> String {
        switch verdict {
        case "match": "checkmark.seal.fill"
        case "suspect": "exclamationmark.triangle.fill"
        case "swapped": "xmark.seal.fill"
        case "insufficient": "questionmark.circle.fill"
        default: "circle.dashed"
        }
    }
}

extension KeyItem {
    /// One colour and one short phrase that sum the key up in a list row.
    func headline(_ prefs: VaultPrefs) -> (text: String, color: Color, symbol: String) {
        if directoryEntry {
            if loginOnly { return ("账号登录", Palette.idle, "person.crop.circle") }
            if baseURL.isEmpty { return ("地址待补", Palette.warn, "link.badge.plus") }
            return ("待填钥匙", Palette.idle, "key.fill")
        }
        if kind == .account { return (accountStatus?.caption ?? "账号", Palette.idle, "person.crop.circle") }
        if missingURL { return ("地址待补", Palette.warn, "link.badge.plus") }
        // One verdict everywhere: green only for what a real request has shown.
        let state = state
        if state.kind == .dead || state.kind == .empty { return (state.word, Palette.bad, "xmark.octagon.fill") }
        if state.broken { return (state.word, Palette.warn, "exclamationmark.triangle.fill") }
        if state.kind == .unverified { return (state.word, Palette.idle, "circle.dashed") }
        if state.kind == .limited { return (state.word, Palette.warn, "exclamationmark.circle.fill") }
        return (state.word, state.tag == nil ? Palette.good : Palette.warn, "checkmark.circle.fill")
    }

    var quotaColor: Color {
        guard let left = quota.fractionLeft else { return Palette.idle }
        return left < 0.1 ? Palette.bad : left < 0.25 ? Palette.warn : Palette.accent
    }

    /// Short quota text for a row: a number when known, otherwise the honest reason it is missing.
    var quotaBrief: String {
        if missingURL { return "地址待补" }
        if quota.state == "pending" || quota.state == "unknown" && !quota.stale { return quota.display.isEmpty ? "余额没查到" : quota.display }
        if quota.stale { return "余额已过期" }
        if quota.isAvailable && !quota.unlimited, let r = quota.remaining, r < 0 {
            return "欠费 " + QuotaFormat.amount(-r, unit: quota.unit)
        }
        if quota.vendor != nil && !quota.isAvailable && quota.state != "unchecked" && !quota.display.isEmpty {
            return quota.display
        }
        switch quota.state {
        case "available":
            if quota.unlimited {
                return quota.used.map { "不限额 · 已用 " + QuotaFormat.amount($0, unit: quota.unit) } ?? "不限量"
            }
            if let r = quota.remaining { return QuotaFormat.amount(r, unit: quota.unit) }
            return quota.display.isEmpty ? "暂无数据" : quota.display
        case "unsupported": return quota.display.isEmpty ? "无余额接口" : quota.display
        case "unknown": return "没查到"
        default: return "还没查"
        }
    }
}

struct QuotaBar: View {
    let fraction: Double
    let color: Color
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(color.opacity(0.16))
                Capsule().fill(color)
                    .frame(width: proxy.size.width * min(1, max(0, fraction)))
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// Wrapping row layout for chips.
struct Flow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (index, point) in arrange(bounds.width, subviews).points.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                                  proposal: .unspecified)
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += row + spacing
                row = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return (CGSize(width: widest, height: y + row), points)
    }
}

struct Chip: View {
    let title: String
    var image: String?
    var symbol: String?
    var count: Int?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.select()
            action()
        } label: {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.caption.weight(.semibold)) }
                if let image { Image("brand-" + image).resizable().scaledToFit().frame(width: 16, height: 16) }
                Text(title).font(.subheadline.weight(.medium))
                if let count {
                    Text("\(count)").font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(selected ? Palette.accent : .secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .foregroundStyle(selected ? Palette.accent : Color.primary)
            .background(selected ? AnyShapeStyle(Palette.accent.opacity(0.12)) : AnyShapeStyle(Palette.card), in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? Palette.accent.opacity(0.45) : Palette.hairline))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Press-scale feedback for tappable cards.
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

struct ToastView: View {
    let toast: Toast

    var body: some View {
        let (symbol, color): (String, Color) = switch toast.style {
        case .success: ("checkmark.circle.fill", Palette.good)
        case .failure: ("exclamationmark.circle.fill", Palette.bad)
        case .info: ("info.circle.fill", Palette.accent)
        }
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(color)
            Text(toast.text).font(.subheadline.weight(.medium)).multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Palette.hairline))
        .shadow(color: .black.opacity(0.14), radius: 18, y: 8)
        .padding(.horizontal, 20)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

struct EmptyNote: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 38, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .padding(.horizontal, 24)
    }
}

struct BusyLabel: View {
    let title: String
    let symbol: String
    let busy: Bool

    var body: some View {
        HStack(spacing: 6) {
            if busy { ProgressView().controlSize(.small) } else { Image(systemName: symbol) }
            Text(title)
        }
    }
}

/// A relay's own site icon, fetched over HTTPS from that site alone and kept only on this phone.
/// No key, cookie or anything else about the vault goes with the request.
@Observable @MainActor final class SiteIcons {
    static let shared = SiteIcons()
    var enabled = true
    private var images: [String: UIImage] = [:]
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private let folder = URL.cachesDirectory.appending(path: "site-icons")

    func icon(_ host: String) -> UIImage? {
        if let image = images[host] { return image }
        guard enabled, host.contains("."), !host.contains(" "), !asked.contains(host) else { return nil }
        asked.insert(host)
        Task { await load(host) }
        return nil
    }

    private func load(_ host: String) async {
        let file = folder.appending(path: host + ".png")
        if let data = try? Data(contentsOf: file), let clean = IconData.clean(data), let image = UIImage(data: clean) {
            images[host] = image
            return
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 10
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: SameSiteOnly(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        for path in ["/apple-touch-icon.png", "/favicon.ico", "/logo.png"] {
            guard let url = URL(string: "https://" + host + path),
                  let data = await Self.fetch(url, session),
                  let clean = IconData.clean(data), let image = UIImage(data: clean) else { continue }
            images[host] = image
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? clean.write(to: file)
            return
        }
    }

    /// Stops reading as soon as the reply is too large, whatever it claimed about its own size.
    private static func fetch(_ url: URL, _ session: URLSession) async -> Data? {
        guard let (bytes, response) = try? await session.bytes(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= Int64(IconData.maxBytes) else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > IconData.maxBytes { bytes.task.cancel(); return nil }
            }
        } catch { return nil }
        return data
    }
}

private final class SameSiteOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        request.url?.scheme == "https" && request.url?.host == task.originalRequest?.url?.host ? request : nil
    }
}
