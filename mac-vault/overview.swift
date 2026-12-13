import AppKit
import CoreGraphics
import Foundation

struct Snapshot: Decodable {
    let total: Int
    let kinds: [String: Int]
    let quota: [String: Int]
    let model_entries: Int
    let model_count: Int
    let probes: [String: Int]
    let pending_address: Int?
}

func render(_ data: Snapshot, _ output: URL) throws {
    let w = 1040, h = 655
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0), let ctx = NSGraphicsContext(bitmapImageRep: bitmap)
    else { throw CocoaError(.fileWriteUnknown) }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    let base = NSColor(srgbRed: 0.08, green: 0.105, blue: 0.088, alpha: 1)
    let card = NSColor(srgbRed: 0.135, green: 0.18, blue: 0.145, alpha: 1)
    let lime = NSColor(srgbRed: 0.84, green: 0.92, blue: 0.61, alpha: 1)
    let text = NSColor(srgbRed: 0.93, green: 0.95, blue: 0.89, alpha: 1)
    let muted = NSColor(srgbRed: 0.66, green: 0.73, blue: 0.67, alpha: 1)
    func block(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: CGFloat(h)-y-height, width: width, height: height),
                     xRadius: 24, yRadius: 24).fill()
    }
    func label(_ s: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat,
               _ color: NSColor, _ weight: NSFont.Weight = .regular) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color
        ]
        (s as NSString).draw(at: CGPoint(x: x, y: CGFloat(h)-y-size*1.3), withAttributes: attributes)
    }
    base.setFill()
    NSBezierPath(rect: NSRect(x: 0, y: 0, width: w, height: h)).fill()
    block(36, 36, 968, 150, card)
    label("com.example.keyvault  /  MAC 本机", 64, 58, 17, lime, .semibold)
    label("个人钥匙库 · 实际导入概览", 64, 87, 41, text, .bold)
    label("读取本机加密库统计 · 此图不渲染凭据、账户名或地址", 65, 145, 18, muted)
    let cols: [(String, String)] = [
        ("总条目", "\(data.total)"),
        ("API 密钥", "\(data.kinds["api_key", default: 0])"),
        ("账号标签", "\(data.kinds["account", default: 0])"),
        ("取得的模型", "\(data.model_count)")
    ]
    for (i, field) in cols.enumerated() {
        let x = CGFloat(36 + i * 247)
        block(x, 207, 227, 122, card)
        label(field.0, x+22, 224, 21, muted, .medium)
        label(field.1, x+22, 260, 38, lime, .bold)
    }
    block(36, 351, 968, 188, card)
    label("本次实际结果", 65, 375, 24, text, .semibold)
    label("可用额度 \(data.quota["available", default: 0]) 项 · 未取得／不支持 \(data.quota["unknown", default: 0] + data.quota["unsupported", default: 0]) 项", 65, 417, 23, text)
    let n = data.probes.values.reduce(0, +)
    label("探针记录 \(n) 项 · 证据不足 \(data.probes["证据不足", default: 0]) 项 · 地址待补 \(data.pending_address ?? 0) 条", 65, 461, 23, muted)
    label("数据画面：Mac 实库脱敏统计，不是 iPhone 或网络连通证据。", 40, 568, 18, muted)
    label("凭据栏  ••••••••   ·   只包含类型和汇总数量", 40, 603, 16, lime)
    NSGraphicsContext.restoreGraphicsState()
    guard let png = bitmap.representation(using: .png, properties: [:])
    else { throw CocoaError(.fileWriteUnknown) }
    try png.write(to: output, options: .withoutOverwriting)
}

guard CommandLine.arguments.count == 2 else { exit(2) }
do {
    let data = try JSONDecoder().decode(Snapshot.self, from: FileHandle.standardInput.readDataToEndOfFile())
    try render(data, URL(fileURLWithPath: CommandLine.arguments[1]))
} catch {
    FileHandle.standardError.write(Data("无法绘制汇总画面\n".utf8))
    exit(1)
}
