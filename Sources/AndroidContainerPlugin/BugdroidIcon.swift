import SwiftUI

// BugdroidIcon — 4.0.0 W10 新写：经典安卓机器人，SwiftUI 矢量形状画出来。
//
// 安卓绿 #3DDC84；圆头 + 两根天线 + 两只眼 + 身子 + 胳膊腿。
// 100×100 设计空间，按 size 等比缩放。
// 出现位置（插件自己的界面里）：主界面网格无图标时的占位、空状态、
// 管理页选 APK 无图标时的占位、设置页版本行。
// 宿主模块列表的图标改不了自定义图：模块描述符 GnoixModuleDescriptor
// 只有 iconSystemName（SF Symbol），宿主只读它（见 REPORT-W10），
// SF Symbols 里没有机器人符号，自定义符号也注不进宿主主包，
// 所以 W13 把模块列表图标换成 iphone（手机造型——系统符号，iOS 14 起就有；
// W12 曾用扫地机器人符号，W11 曾用芯片符号，Moss 2026-12-11 14:14 不要芯片、
// 要真机器人，名字“安卓容器”不变；iphone 是手机图标、不是安卓机器人），
// 真机器人仍只在插件自己的界面里（见 REPORT-W12）。
struct BugdroidIcon: View {
    var size: CGFloat = 56

    private let green = Color(red: 0x3D / 255, green: 0xDC / 255, blue: 0x84 / 255)

    var body: some View {
        ZStack {
            // 天线（两根，顶端小圆点）
            Capsule()
                .fill(green)
                .frame(width: 4, height: 20)
                .rotationEffect(.degrees(-30))
                .position(x: 30, y: 14)
            Capsule()
                .fill(green)
                .frame(width: 4, height: 20)
                .rotationEffect(.degrees(30))
                .position(x: 70, y: 14)
            Circle()
                .fill(green)
                .frame(width: 6, height: 6)
                .position(x: 25, y: 5)
            Circle()
                .fill(green)
                .frame(width: 6, height: 6)
                .position(x: 75, y: 5)
            // 腿（身子底下，先画）
            Capsule()
                .fill(green)
                .frame(width: 9, height: 18)
                .position(x: 40, y: 80)
            Capsule()
                .fill(green)
                .frame(width: 9, height: 18)
                .position(x: 60, y: 80)
            // 胳膊（身子两侧，微张）
            Capsule()
                .fill(green)
                .frame(width: 8, height: 26)
                .rotationEffect(.degrees(12))
                .position(x: 20, y: 58)
            Capsule()
                .fill(green)
                .frame(width: 8, height: 26)
                .rotationEffect(.degrees(-12))
                .position(x: 80, y: 58)
            // 身子
            RoundedRectangle(cornerRadius: 8)
                .fill(green)
                .frame(width: 44, height: 30)
                .position(x: 50, y: 59)
            // 圆头（半圆顶）
            DomeShape()
                .fill(green)
                .frame(width: 52, height: 26)
                .position(x: 50, y: 25)
            // 两只眼（白）
            Circle()
                .fill(.white)
                .frame(width: 7, height: 7)
                .position(x: 40, y: 30)
            Circle()
                .fill(.white)
                .frame(width: 7, height: 7)
                .position(x: 60, y: 30)
        }
        .frame(width: 100, height: 100)
        .scaleEffect(size / 100)
        .frame(width: size, height: size)
    }
}

/// 上半圆（底边平）：圆心在 rect 底边中点，半径 = 宽的一半。
private struct DomeShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addArc(center: CGPoint(x: rect.midX, y: rect.maxY),
                 radius: rect.width / 2,
                 startAngle: .degrees(180), endAngle: .degrees(0),
                 clockwise: false)
        p.closeSubpath()
        return p
    }
}
