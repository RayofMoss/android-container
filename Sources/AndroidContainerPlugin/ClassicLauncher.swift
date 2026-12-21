import Foundation
import HuskEngine

// ClassicLauncher — 4.0.0 W7 新写：经典单开启动（多任务开关关掉后走这条）。
//
// 3.1.12 同款链（见 3.1.12 HostBridge.m / ContainerViewModel.swift:357-361）：
// 先写 handoff（needInternalJIT=生效 JIT，ignoreJIT=反之），再调
// LCSharedUtils launchToGuestAppWithClassicMode:0 直连——调度成功不自杀，
// 等系统在新进程就绪后替换本进程，全程不见桌面；失败才回落
// LSApplicationWorkspace / openURL gnoix://。桥函数在 HuskEngine
// （apkcontainer_hostbridge.m），宿主类或方法缺失时返回 false。
//
// 注意：经典模式下模板以前台应用跑，退出靠模板 .ended 屏——4.0.0 模板
// 的 .ended 屏只写“从宿主多任务覆盖层关闭本会话”，经典模式下没有
// 覆盖层，需从 App 切换器划掉应用回主屏幕再进 Gnoix（见 REPORT-W7）。
// JIT 在经典模式下仍以 handoff 旗标为准；TXM 上内置 JIT 只置
// CS_DEBUGGED、不给可执行内存（3.1.11 已证实），经典模式基本走 AOT。
@MainActor
enum ClassicLauncher {
    enum LaunchOutcome {
        case launched
        case unavailable
    }

    /// 经典单开：写 handoff 后直连经典通道。
    static func launch(folderName: String, dataUUID: String,
                       jitEnabled: Bool) -> LaunchOutcome {
        apkcontainer_host_write_handoff(folderName, dataUUID,
                                        jitEnabled, !jitEnabled)
        return apkcontainer_host_relaunch_direct() ? .launched : .unavailable
    }
}
