import Foundation
import SwiftUI

// Language — 界面语言（中文默认 / English），存插件数据区
// settings.json，更新不丢；切换立即刷新（ObservableObject）。
// 客应用自身语言不受影响，不改 guest locale。
final class LanguageStore: ObservableObject {
    static let shared = LanguageStore()
    @Published private(set) var code: String

    private init() {
        code = PluginSettings.language
    }

    var isEnglish: Bool { code == "en" }

    func set(_ newCode: String) {
        guard newCode == "zh" || newCode == "en",
              newCode != code else { return }
        code = newCode
        PluginSettings.language = newCode
        NSLog("apkcontainer language=%@ src=0e04bc77", newCode)
    }

    var proofLine: String { "language=\(code) src=0e04bc77" }
}

/// 界面文案：中文模式原样，English 模式查表（查不到回退中文）。
func T(_ zh: String) -> String {
    guard LanguageStore.shared.isEnglish else { return zh }
    #if ANDROID_GEEK
    return LanguageDict.enGeek[zh] ?? LanguageDict.en[zh] ?? zh
    #else
    return LanguageDict.en[zh] ?? zh
    #endif
}
