import Foundation

// DeviceProfile — 设备档（运行期公式，SPEC §2）。
//
// 依据：上游 java-framework Configuration.huskDevice()（
// src/java-framework/src/android/content/res/Configuration.java）：
//   screenWidthDp = w / d；screenHeightDp = h / d；
//   smallestScreenWidthDp = min(...)；
//   ≥720 XLARGE、≥600 LARGE，否则 NORMAL。
// w、h 是渲染像素，d 是渲染密度。1.0x 全分辨率渲染时 density 就是屏 scale
// （renderDensity = scale × 1.0；W10 把 W2–W9 的 0.75x 改回全分辨率，
// Moss 说 0.75x 下分辨率低），使 dp 布局与 swDp 与全尺寸一致。

enum DeviceProfile {
    enum SizeClass: String {
        case xlarge = "XLARGE"
        case large = "LARGE"
        case normal = "NORMAL"
    }

    struct Info {
        let widthPx: Int
        let heightPx: Int
        let density: Double
        let swDp: Int
        let sizeClass: SizeClass

        /// 与框架 Configuration.toString 同款写法：sw720dp XLARGE。
        var label: String { "sw\(swDp)dp \(sizeClass.rawValue)" }
    }

    /// 渲染倍率（1.0x 全分辨率，W10；W2–W9 为 0.75x，Moss 说分辨率低故改回）。
    static let renderScale = 1.0

    /// swDp = min(w,h)/density；≥720 XLARGE、≥600 LARGE，否则 NORMAL。
    static func compute(widthPx: Int, heightPx: Int, density: Double) -> Info {
        let sw = Int((Double(min(widthPx, heightPx)) / density).rounded(.down))
        let cls: SizeClass = sw >= 720 ? .xlarge : sw >= 600 ? .large : .normal
        return Info(widthPx: widthPx, heightPx: heightPx, density: density,
                    swDp: sw, sizeClass: cls)
    }
}
