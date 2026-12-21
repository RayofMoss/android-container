import Foundation

// GuestPermissions — W51：客 Info.plist 的 iOS 用途串（单一来源）。
//
// 没有用途串，iOS 在客进程里请求摄像头/麦克风/位置等会直接杀进程
// 或永不弹窗。安装器写客 plist、模板自动更新合并进已装容器 plist、
// assemble-template.sh 的占位 plist 三处必须齐全（verify 逐键核对）。
// 文案极简，带应用名。
//
// 不加的：HealthKit/NFC/Siri/HomeKit 需 entitlement（com.apple.
// developer.healthkit / nfc.readersession / siri / homekit），客签名
// 用宿主证书+描述文件，entitlement 由描述文件决定、插件改不了；
// 盲加用途串也拿不到能力，还可能让签名/启动校验出问题。结论见
// REPORT-W51。
enum GuestPermissions {
    /// (plist 键, 用途文案模板)；%@ 换应用名。
    static let usageDescriptions: [(String, String)] = [
        ("NSCameraUsageDescription", T("%@需要使用摄像头")),
        ("NSMicrophoneUsageDescription", T("%@需要使用麦克风")),
        ("NSLocationWhenInUseUsageDescription", T("%@需要使用位置")),
        ("NSLocationAlwaysAndWhenInUseUsageDescription", T("%@需要使用位置")),
        ("NSPhotoLibraryUsageDescription", T("%@需要访问相册")),
        ("NSPhotoLibraryAddUsageDescription", T("%@需要保存到相册")),
        ("NSContactsUsageDescription", T("%@需要访问通讯录")),
        ("NSCalendarsFullAccessUsageDescription", T("%@需要访问日历")),
        ("NSCalendarsWriteOnlyAccessUsageDescription", T("%@需要写入日历")),
        ("NSRemindersFullAccessUsageDescription", T("%@需要访问提醒事项")),
        ("NSMotionUsageDescription", T("%@需要使用运动传感器")),
        ("NSBluetoothAlwaysUsageDescription", T("%@需要使用蓝牙")),
        ("NSLocalNetworkUsageDescription", T("%@需要访问本地网络")),
        ("NSSpeechRecognitionUsageDescription", T("%@需要使用语音识别")),
        ("NSFaceIDUsageDescription", T("%@需要使用面容 ID")),
        ("NSAppleMusicUsageDescription", T("%@需要访问媒体库")),
        ("NSUserTrackingUsageDescription", T("%@需要跟踪活动")),
    ]

    /// 合并进客 Info.plist 字典（已存在的键不覆盖，保留应用名文案）。
    static func merge(into info: NSMutableDictionary, appName: String) {
        for (key, template) in usageDescriptions where info[key] == nil {
            info[key] = String(format: template, appName)
        }
    }

    /// 安装器用：生成带应用名的用途串字典。
    static func dictionary(appName: String) -> [String: String] {
        var out: [String: String] = [:]
        for (key, template) in usageDescriptions {
            out[key] = String(format: template, appName)
        }
        return out
    }
}
