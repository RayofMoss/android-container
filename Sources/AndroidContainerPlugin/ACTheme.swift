import SwiftUI
import UIKit

// ACTheme — 插件界面统一视觉（纯视觉层，不含功能逻辑）。
// 主题颜色与壁纸由用户在设置里选，持久化在本机；
// 深浅色自动适配，卡片/图标/空状态全插件共用一套间距与圆角。

/// 外观状态：主题颜色（UserDefaults）+ 壁纸（插件文件夹里的图片）。
/// 单例 + @Published，设置里改完各页立即刷新。
final class ACAppearance: ObservableObject {
    static let shared = ACAppearance()

    private static let themeKey = "androidcontainer.themeColor"
    private static var wallpaperURL: URL {
        PluginHome.directory.appendingPathComponent("wallpaper.jpg")
    }

    /// 用户选的主题色（#RRGGBB）；nil = 默认绿。
    @Published private(set) var themeHex: String?
    @Published private(set) var wallpaper: UIImage?

    private init() {
        themeHex = UserDefaults.standard.string(forKey: Self.themeKey)
        if let data = try? Data(contentsOf: Self.wallpaperURL) {
            wallpaper = UIImage(data: data)
        }
    }

    var hasWallpaper: Bool { wallpaper != nil }

    func setTheme(hex: String?) {
        themeHex = hex
        if let hex {
            UserDefaults.standard.set(hex, forKey: Self.themeKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.themeKey)
        }
    }

    /// 存壁纸：缩到最长边 1600、转 JPEG，避免原图占空间/解码卡。
    @discardableResult
    func setWallpaper(data: Data) -> Bool {
        guard let image = UIImage(data: data) else { return false }
        let maxSide: CGFloat = 1600
        let side = max(image.size.width, image.size.height)
        let scale = side > maxSide ? maxSide / side : 1
        let target = CGSize(width: image.size.width * scale,
                            height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        guard let jpeg = resized.jpegData(compressionQuality: 0.85)
        else { return false }
        do {
            try jpeg.write(to: Self.wallpaperURL, options: .atomic)
        } catch {
            return false
        }
        wallpaper = resized
        return true
    }

    func clearWallpaper() {
        try? FileManager.default.removeItem(at: Self.wallpaperURL)
        wallpaper = nil
    }
}

enum ACTheme {
    /// 预置主题色（第一项为默认绿）。
    static let presets: [(name: String, hex: String?)] = [
        (T("绿"), nil),
        (T("蓝"), "#0A84FF"),
        (T("紫"), "#BF5AF2"),
        (T("粉"), "#FF375F"),
        (T("橙"), "#FF9F0A"),
        (T("青"), "#64D2FF"),
        (T("红"), "#FF453A"),
    ]

    /// 主点缀色：用户选了主题色就用它，否则默认绿
    /// （浅色深一点、深色亮一点，保证可读）。
    static var accent: Color {
        // 自定义色也跟随系统深浅：深色提亮、浅色压暗，保证可读。
        if let hex = ACAppearance.shared.themeHex,
           let base = uiColor(hex: hex) {
            return Color(uiColor: UIColor { traits in
                var r: CGFloat = 0, g: CGFloat = 0
                var b: CGFloat = 0, a: CGFloat = 0
                base.getRed(&r, green: &g, blue: &b, alpha: &a)
                let lum = 0.299 * r + 0.587 * g + 0.114 * b
                if traits.userInterfaceStyle == .dark, lum < 0.45 {
                    let k = (0.45 - lum) * 0.9
                    return UIColor(red: r + (1 - r) * k,
                                   green: g + (1 - g) * k,
                                   blue: b + (1 - b) * k, alpha: 1)
                }
                if traits.userInterfaceStyle != .dark, lum > 0.72 {
                    let k = (lum - 0.72) * 1.4
                    return UIColor(red: r * (1 - k), green: g * (1 - k),
                                   blue: b * (1 - k), alpha: 1)
                }
                return base
            })
        }
        return Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0x3D / 255, green: 0xDC / 255,
                          blue: 0x84 / 255, alpha: 1)
                : UIColor(red: 0x12 / 255, green: 0x9A / 255,
                          blue: 0x5B / 255, alpha: 1)
        })
    }

    /// 点缀色的浅底（横幅、空状态圆、版本行）。
    static var accentSoft: Color { accent.opacity(0.14) }

    /// 点缀色渐变（图标芯片、按钮点缀）。
    static var accentGradient: LinearGradient {
        LinearGradient(colors: [accent, accent.opacity(0.72)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static let pageBackground = Color(.systemGroupedBackground)

    /// 卡片底色：有壁纸时半透明，让壁纸透出来又不碍读字。
    static var cardBackground: Color {
        ACAppearance.shared.hasWallpaper
            ? Color(.secondarySystemGroupedBackground).opacity(0.82)
            : Color(.secondarySystemGroupedBackground)
    }

    /// 卡片描边：浅色细灰、深色更淡，避免深色下发白。
    static let hairline = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.09)
            : UIColor.black.withAlphaComponent(0.06)
    })
    static let cardRadius: CGFloat = 20
    static let iconRadius: CGFloat = 14

    static func color(hex: String) -> Color? {
        var text = hex.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16)
        else { return nil }
        return Color(red: Double((value >> 16) & 0xFF) / 255,
                     green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }

    static func uiColor(hex: String) -> UIColor? {
        var text = hex.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16)
        else { return nil }
        return UIColor(red: CGFloat((value >> 16) & 0xFF) / 255,
                       green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    static func hex(of color: Color) -> String? {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        else { return nil }
        return String(format: "#%02X%02X%02X",
                      Int((r * 255).rounded()),
                      Int((g * 255).rounded()),
                      Int((b * 255).rounded()))
    }
}

/// 页面背景：壁纸（铺满 + 柔光罩）或系统分组底色。
struct ACBackground: View {
    @ObservedObject private var appearance = ACAppearance.shared

    var body: some View {
        ZStack {
            ACTheme.pageBackground
            if let wallpaper = appearance.wallpaper {
                GeometryReader { geo in
                    Image(uiImage: wallpaper)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width,
                               height: geo.size.height)
                        .clipped()
                }
                // 柔光罩：壁纸再花，字也读得清（深浅色自动）。
                Color(uiColor: UIColor { traits in
                    traits.userInterfaceStyle == .dark
                        ? UIColor.black.withAlphaComponent(0.42)
                        : UIColor.white.withAlphaComponent(0.38)
                })
                LinearGradient(
                    colors: [ACTheme.accent.opacity(0.10), .clear],
                    startPoint: .top, endPoint: .center)
            } else {
                LinearGradient(
                    colors: [ACTheme.accent.opacity(0.08), .clear],
                    startPoint: .top, endPoint: .center)
            }
        }
        .ignoresSafeArea()
    }
}

extension View {
    /// 统一卡片：底色 + 圆角 + 发丝描边 + 极轻阴影。
    func acCard(radius: CGFloat = ACTheme.cardRadius) -> some View {
        background(ACTheme.cardBackground,
                   in: RoundedRectangle(cornerRadius: radius,
                                        style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius,
                                      style: .continuous)
                .strokeBorder(ACTheme.hairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.05), radius: 10, y: 3)
    }

    /// 页面背景（壁纸/底色）+ 主题色。
    func acPage() -> some View {
        background(ACBackground())
            .tint(ACTheme.accent)
    }
}

/// 设置行图标芯片：渐变圆角方块 + 白色 SF Symbol（iOS 设置同款）。
struct SettingIcon: View {
    let systemName: String
    let color: Color

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 29, height: 29)
            .background(
                LinearGradient(colors: [color, color.opacity(0.72)],
                               startPoint: .topLeading,
                               endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .shadow(color: color.opacity(0.28), radius: 3, y: 1)
            .accessibilityHidden(true)
    }
}

/// 带图标芯片的开关行（文案与绑定不变，只换呈现）。
struct SettingToggle: View {
    let title: String
    let systemName: String
    let color: Color
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 11) {
                SettingIcon(systemName: systemName, color: color)
                Text(title)
            }
        }
    }
}

/// 应用图标块：真实图标裁圆角 + 发丝描边，无图标时机器人占位。
struct AppIconTile: View {
    var imageData: Data?
    var size: CGFloat = 60

    var body: some View {
        Group {
            if let imageData, let uiImage = UIImage(data: imageData) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } else {
                BugdroidIcon(size: size * 0.82)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ACTheme.accentSoft)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.24,
                                     style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.24,
                                   style: .continuous)
            .strokeBorder(ACTheme.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.08), radius: 5, y: 2)
    }
}

/// 空状态：机器人坐在浅色双环里 + 一句标题 + 一句提示。
struct ACEmptyState: View {
    let title: String
    var hint: String?

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(ACTheme.accentSoft)
                    .frame(width: 112, height: 112)
                Circle()
                    .strokeBorder(ACTheme.accent.opacity(0.28),
                                  lineWidth: 1)
                    .frame(width: 112, height: 112)
                Circle()
                    .strokeBorder(ACTheme.accent.opacity(0.14),
                                  lineWidth: 1)
                    .frame(width: 132, height: 132)
                BugdroidIcon(size: 60)
            }
            VStack(spacing: 4) {
                Text(title)
                    .font(.headline)
                if let hint {
                    Text(hint)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 32)
    }
}

/// 页脚版本行（胶囊）。
struct VersionFooter: View {
    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(ACTheme.accent)
                .frame(width: 6, height: 6)
            Text(T(PluginVersion.displayName) + " " + PluginVersion.current)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(ACTheme.cardBackground, in: Capsule())
        .overlay(Capsule().strokeBorder(ACTheme.hairline, lineWidth: 1))
        .padding(.bottom, 10)
    }
}
