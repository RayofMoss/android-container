import Foundation

// TemplateBackGesture — 4.0.0 W4 新写、W19 放宽、W20 再放宽：
// 左边缘右划返回分类器。
//
// 纯逻辑，不碰 UIKit、不碰引擎，TemplateMetalView 每根手指建一个。
// W19 数值（起点 x≤26pt、向右 36–280pt、0.45 秒内抬手、
// |dx|>1.2|dy|）Moss 2026-12-13 真机反馈“不够灵敏”。W20 再放宽：
// 起点 x≤36pt、向右 24–320pt、0.60 秒内抬手、|dx|>|dy|，纵向
// 主导判定前位移由 10pt 提到 18pt（拇指起手弧线先斜后横，不再
// 一开始就被判成拖动）。36pt 约为 440pt 屏宽的 8%，仍是左边缘
// 窄带；24pt 高于轻点抖动；320pt 后仍留约 120pt 给长拖；0.60 秒
// 仍是明确快划。慢划（>0.60 秒）/超长划（>320pt）/纵向主导
// （|dy|≥|dx|）继续逃逸成拖动，留给宿主悬浮面板。
//
// 分类（只在边缘起点上跑；非边缘触摸不走这里，保持现状立即发）：
//   快划 → back：抬手时 dx 在 [24, 320]、横向主导、耗时 ≤0.60 秒。
//     触发时只发 BACK，缓冲的指针事件全部丢弃，一根也不发。
//   慢划/超长划 → drag：dx>320，或耗时 >0.60 秒，或纵向主导。
//     一旦判 drag 就按序补发缓冲的 down/move，之后的 move/up
//     照常立即发——面板（宿主侧悬浮微珠）照旧由这串拖动唤起。
//   边缘轻点 → tap：抬手时 dx<24。补发缓冲的 down，再发 up，
//     就是一次普通点按。
//   向左划出边缘（dx<-18）也算拖动。
//
// 面板冲突分法：快划与慢划/长划按速度与距离分开；但快划正好划到
// 悬浮微珠上时，宿主侧面板可能也开——那是宿主行为，模板拦不住，
// 真机指引请 Moss 留意（见 REPORT-W4）。W20 诊断日志会记录起点、
// dx/dy、耗时与逃逸原因，便于区分阈值未命中和宿主抢触摸。

/// 一根手指的分类结果（抬手时定）。
enum TemplateEdgeBackDecision {
    case back   // 快划：只发 BACK，不发指针事件
    case tap    // 边缘轻点：补发 down 再发 up
    case drag   // 普通拖动：补发缓冲事件，之后照常发
}

/// 一根边缘手指的缓冲与分类状态。
final class TemplateEdgeBackTracker {
    // W20 数值（W19 为 26/36/280/0.45/1.2，见文件头）。
    static let edgeX: CGFloat = 36
    static let minDistance: CGFloat = 24
    static let maxDistance: CGFloat = 320
    static let maxDuration: TimeInterval = 0.60
    static let horizontalRatio: CGFloat = 1.0
    /// 纵向主导判定前的最小位移（防落指抖动与拇指起手弧线误判）。
    static let settleDistance: CGFloat = 18

    let startPoint: CGPoint
    let startTime: Date
    /// 缓冲的指针事件（phase, 点）：down 一条 + move 若干条。
    /// 未分类前一根也不发；判 drag/tap 时按序补发，判 back 时丢弃。
    private(set) var buffered: [(phase: Int32, point: CGPoint)] = []
    private(set) var decidedDrag = false
    /// move 阶段逃逸原因（long/slow/vertical/left），供 back: 诊断。
    private(set) var escapeReason: String?

    init(startPoint: CGPoint, startTime: Date = Date()) {
        self.startPoint = startPoint
        self.startTime = startTime
        buffered.append((phase: 0, point: startPoint))
    }

    /// move 时调：返回 true 表示已逃逸成拖动（调用方立即补发缓冲）。
    /// 逃逸条件：划出 320pt、超时 0.60 秒、向左划出或纵向主导。
    func update(to point: CGPoint, at time: Date = Date()) -> Bool {
        if decidedDrag { return false }
        buffered.append((phase: 1, point: point))
        let dx = point.x - startPoint.x
        let dy = point.y - startPoint.y
        let elapsed = time.timeIntervalSince(startTime)
        if dx > Self.maxDistance {
            decidedDrag = true
            escapeReason = "long"
            return true
        }
        if elapsed > Self.maxDuration {
            decidedDrag = true
            escapeReason = "slow"
            return true
        }
        if dx < -Self.settleDistance {
            decidedDrag = true
            escapeReason = "left"
            return true
        }
        let total = max(abs(dx), abs(dy))
        if total > Self.settleDistance, abs(dx) <= Self.horizontalRatio * abs(dy) {
            decidedDrag = true
            escapeReason = "vertical"
            return true
        }
        return false
    }

    /// 抬手时调：按终点 dx、横纵比、耗时三分。
    func finish(at point: CGPoint, time: Date = Date()) -> TemplateEdgeBackDecision {
        if decidedDrag { return .drag }
        let dx = point.x - startPoint.x
        let dy = point.y - startPoint.y
        let elapsed = time.timeIntervalSince(startTime)
        if dx >= Self.minDistance, dx <= Self.maxDistance,
           elapsed <= Self.maxDuration,
           abs(dx) > Self.horizontalRatio * abs(dy) {
            return .back
        }
        if dx < Self.minDistance { return .tap }
        if escapeReason == nil {
            if dx > Self.maxDistance {
                escapeReason = "long"
            } else if elapsed > Self.maxDuration {
                escapeReason = "slow"
            } else if abs(dx) <= Self.horizontalRatio * abs(dy) {
                escapeReason = "vertical"
            }
        }
        return .drag
    }
}
