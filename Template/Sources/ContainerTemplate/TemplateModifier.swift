#if ANDROID_GEEK
import SwiftUI
import AVKit
import HuskEngine

// TemplateModifier — w71 修改器（悬浮窗形态参考 Gnoix
// 悬浮窗/Dock 参数，不抄素材/代码）。
// 只在客应用进程内：悬浮图标呼出面板，数值搜索/改值/冻结/
// 变速/保存列表。Lua 脚本标「后续」，不假装。开关默认关，
// 设置里开、下次启动生效。内存读写失败明确提示，不崩。
struct ModSavedEntry: Codable, Identifiable {
    var id: String { "\(addr)-\(type)" }
    var addr: UInt64
    var type: Int
    var valueText: String
    var frozen: Bool
}

/// Modifier accent, adaptive to light/dark (guest scene
/// follows system appearance; fixed green was muddy in dark).
private var modAccent: Color {
    Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x3D / 255, green: 0xDC / 255,
                      blue: 0x97 / 255, alpha: 1)
            : UIColor(red: 0x12 / 255, green: 0x9A / 255,
                      blue: 0x5B / 255, alpha: 1)
    })
}

struct TemplateModifierOverlay: View {
    let dataDir: String
    // Cached once: switchJSON reads a file; body must not.
    @State private var english = false
    @State private var open = false
    // Minimized = panel hidden (kept in hierarchy so
    // freeze/search state survive), icon half-hidden at edge.
    @State private var minimized = false
    @State private var edgeLeft = false
    @State private var offset = CGSize.zero
    @State private var dragBase = CGSize.zero
    @State private var dragging = false
    @State private var swipeExpanded = false
    @State private var dragCount = 0
    @State private var tapCount = 0
    @State private var panelOffset = CGSize.zero
    @State private var panelDragBase = CGSize.zero
    @State private var panelDragging = false
    @State private var panelDragCount = 0
    @State private var panelSize = CGSize.zero

    // w71 form, aligned to the Gnoix floating-window/dock
    // shape (parameters only, no host code/assets):
    // card/dock glass = ultra-thin material, continuous
    // corner radius 16 (card) with 0.75 separator border at
    // 0.55 alpha, shadow black 0.28 radius 18 y+8 (panel) /
    // 0.24 radius 14 y+6 (icon); collapsed bead alpha 0.80
    // with a 4.5pt edge grabber strip and no shadow;
    // expand = 0.36s spring damping 0.76 from scale
    // 0.58/0.78 + 26pt toward the edge; collapse = 0.19s
    // ease-in to scale 0.42/0.72; drag lift = scale
    // 1.12/1.08 in 0.14s after 4pt; release snap = 0.28s
    // spring damping 0.80 decided by projected position;
    // inward swipe (>16pt, horizontal-dominant 1.45x) from
    // the bead expands; rotation clamp animates 0.24s.
    // Touch: only the icon/panel shapes hit-test (host
    // passthrough-window rule); empty overlay space passes
    // touches to the guest below.
    private var expandAnim: Animation {
        .spring(response: 0.36, dampingFraction: 0.76)
    }
    private var collapseAnim: Animation {
        .easeIn(duration: 0.19)
    }
    private var snapAnim: Animation {
        .spring(response: 0.28, dampingFraction: 0.80)
    }

    private func L(_ zh: String, _ en: String) -> String {
        english ? en : zh
    }

    private func logFormExpand() {
        TemplateBootLog.write(
            "mod: form=expand edge="
            + (edgeLeft ? "left" : "right")
            + " radius=16 springMs=360 damping=0.76 src=0a894934")
    }

    private func logFormCollapse() {
        TemplateBootLog.write(
            "mod: form=collapse edge="
            + (edgeLeft ? "left" : "right")
            + " radius=16 durationMs=190 src=0a894934")
    }

    /// w71 PiP probe (assessment only, no PiP window yet):
    /// the modifier lives in the guest (LiveProcess) scene,
    /// while the host owns the session PiP controller for
    /// the same scene view; the system allows one PiP
    /// window, so starting a second controller from here
    /// would fight the host toggle. Log the real device
    /// support flag on minimize so the next step is based
    /// on evidence, keep the Gnoix-form bead meanwhile.
    private func logPiPProbe() {
        let supported = AVPictureInPictureController
            .isPictureInPictureSupported() ? 1 : 0
        TemplateBootLog.write(
            "mod: pip=probe supported=\(supported) "
            + "reason=host-owns-session-pip src=0a894934")
    }

    /// Icon centre = (w-44+offset.width, h*0.62+offset.height).
    /// Drag clamp x 12pt from either edge (host dock pan),
    /// y inside safe area +28 (floor 30); snap target stays
    /// centre 16pt from the edge (half-hidden bead).
    private func clamped(_ o: CGSize, in size: CGSize,
                         safe: EdgeInsets) -> CGSize {
        let cx = min(max(size.width - 44 + o.width, 12),
                     max(12, size.width - 12))
        let top = max(30, safe.top + 28)
        let bottom = max(top, min(size.height - 30,
                                  size.height - safe.bottom - 28))
        let cy = min(max(size.height * 0.62 + o.height, top),
                     bottom)
        return CGSize(width: cx - (size.width - 44),
                      height: cy - size.height * 0.62)
    }

    /// Panel centre = screen centre + panelOffset; keep the
    /// whole panel inside with the host 6pt usable pad,
    /// header always reachable.
    private func clampedPanel(_ o: CGSize,
                              in size: CGSize) -> CGSize {
        let pad: CGFloat = 6
        let halfW = min(max(panelSize.width, 1) / 2,
                        max(1, size.width / 2 - pad))
        let halfH = min(max(panelSize.height, 1) / 2,
                        max(1, size.height / 2 - pad))
        let cx = min(max(size.width / 2 + o.width,
                         halfW + pad),
                     max(halfW + pad,
                         size.width - halfW - pad))
        let cy = min(max(size.height / 2 + o.height,
                         halfH + pad),
                     max(halfH + pad,
                         size.height - halfH - pad))
        return CGSize(width: cx - size.width / 2,
                      height: cy - size.height / 2)
    }

    private func restoreFromBead(in size: CGSize) {
        minimized = false
        open = true
        let targetX = edgeLeft ? 44 : size.width - 44
        withAnimation(expandAnim) {
            offset.width = targetX - (size.width - 44)
        }
        dragBase = offset
        TemplateBootLog.write(
            "mod: restore=1 edge="
            + (edgeLeft ? "left" : "right")
            + " x=\(Int(targetX)) src=0a894934")
        logFormExpand()
    }

    // One DragGesture(minimumDistance: 0, .global) owns the
    // icon touch from touch-down (a Button's own gesture
    // would outrank a parent gesture, and local coordinates
    // collapse as the positioned icon moves); <4pt on
    // release is a tap, >=4pt is a drag (snap, no click).
    var body: some View {
        GeometryReader { geo in
            ZStack {
                if open || minimized {
                    ModifierPanel(
                        dataDir: dataDir,
                        english: english,
                        onClose: {
                            withAnimation(collapseAnim) {
                                open = false
                                minimized = false
                            }
                            TemplateBootLog.write(
                                "mod: minimize=0 close=1 "
                                + "src=0a894934")
                            logFormCollapse()
                        },
                        onMinimize: {
                            let x = geo.size.width - 44
                                + offset.width
                            edgeLeft = x < geo.size.width / 2
                            let targetX = edgeLeft
                                ? 16 : geo.size.width - 16
                            withAnimation(collapseAnim) {
                                open = false
                                minimized = true
                            }
                            withAnimation(snapAnim) {
                                offset.width = targetX
                                    - (geo.size.width - 44)
                            }
                            dragBase = offset
                            let cy = geo.size.height * 0.62
                                + offset.height
                            TemplateBootLog.write(
                                "mod: minimize=1 edge="
                                + (edgeLeft ? "left" : "right")
                                + " x=\(Int(targetX)) "
                                + "y=\(Int(cy)) src=0a894934")
                            logFormCollapse()
                            logPiPProbe()
                        },
                        onHeaderDrag: { t in
                            if !panelDragging {
                                panelDragging = true
                                panelDragCount += 1
                                TemplateBootLog.write(
                                    "mod: drag=panel-start "
                                    + "n=\(panelDragCount) "
                                    + "src=0a894934")
                            }
                            panelOffset = clampedPanel(
                                CGSize(
                                    width: panelDragBase.width
                                        + t.width,
                                    height: panelDragBase.height
                                        + t.height),
                                in: geo.size)
                        },
                        onHeaderDragEnd: {
                            panelDragBase = panelOffset
                            if panelDragging {
                                panelDragging = false
                                let cx = geo.size.width / 2
                                    + panelOffset.width
                                let cy = geo.size.height / 2
                                    + panelOffset.height
                                TemplateBootLog.write(
                                    "mod: drag=panel-end "
                                    + "n=\(panelDragCount) "
                                    + "x=\(Int(cx)) "
                                    + "y=\(Int(cy)) src=0a894934")
                            }
                        })
                    .frame(maxWidth: min(geo.size.width - 24, 420),
                           maxHeight: geo.size.height * 0.82)
                    .background(.ultraThinMaterial,
                                in: RoundedRectangle(
                                    cornerRadius: 16,
                                    style: .continuous))
                    .overlay(RoundedRectangle(
                        cornerRadius: 16, style: .continuous)
                        .stroke(Color(uiColor: .separator)
                            .opacity(0.55), lineWidth: 0.75))
                    .shadow(color: .black.opacity(0.28),
                            radius: 18, x: 0, y: 8)
                    .contentShape(RoundedRectangle(
                        cornerRadius: 16, style: .continuous))
                    .background(GeometryReader { pg in
                        Color.clear
                            .onAppear { panelSize = pg.size }
                            .onChange(of: pg.size) { sz in
                                panelSize = sz
                                panelOffset = clampedPanel(
                                    panelOffset, in: geo.size)
                                panelDragBase = panelOffset
                            }
                    })
                    .scaleEffect(
                        x: minimized ? 0.58 : 1,
                        y: minimized ? 0.78 : 1,
                        anchor: edgeLeft ? .leading : .trailing)
                    .offset(x: minimized
                            ? (edgeLeft ? -26 : 26) : 0)
                    .position(
                        x: geo.size.width / 2
                            + panelOffset.width,
                        y: geo.size.height / 2
                            + panelOffset.height)
                    .opacity(minimized ? 0 : 1)
                    .allowsHitTesting(!minimized)
                    .transition(.scale(
                        scale: 0.58,
                        anchor: edgeLeft ? .leading : .trailing)
                        .combined(with: .opacity))
                }
                ZStack {
                    Image(
                        systemName:
                            "wrench.and.screwdriver.fill")
                        .font(.system(size: 20,
                                      weight: .semibold))
                        .foregroundStyle(modAccent)
                        .frame(width: 36, height: 36)
                        .background(modAccent.opacity(0.14),
                                    in: RoundedRectangle(
                                        cornerRadius: 11,
                                        style: .continuous))
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 7, height: 7)
                        .offset(x: 14, y: -14)
                    if minimized {
                        Capsule()
                            .fill(Color.primary.opacity(0.62))
                            .frame(width: 4.5, height: 36)
                            .offset(x: edgeLeft ? -20 : 20)
                    }
                }
                .frame(width: 52, height: 52)
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(
                                cornerRadius: 16,
                                style: .continuous))
                .overlay(RoundedRectangle(
                    cornerRadius: 16, style: .continuous)
                    .stroke(Color(uiColor: .separator)
                        .opacity(0.55), lineWidth: 0.75))
                .shadow(color: .black.opacity(
                            minimized ? 0 : 0.24),
                        radius: 14, x: 0, y: 6)
                .scaleEffect(x: dragging ? 1.12 : 1,
                             y: dragging ? 1.08 : 1)
                .animation(.easeOut(duration: 0.14),
                           value: dragging)
                .opacity(minimized && !dragging ? 0.80 : 1)
                .contentShape(RoundedRectangle(
                    cornerRadius: 16, style: .continuous))
                .accessibilityLabel(L("修改器", "Modifier"))
                .position(
                    x: geo.size.width - 44 + offset.width,
                    y: geo.size.height * 0.62
                        + offset.height)
                .onAppear {
                    english = (TemplateLaunchConfig
                        .switchJSON(dataDir: dataDir)?[
                            "language"] as? String) == "en"
                    TemplateBootLog.write(
                        "mod: idle=1 freeze=0 poll=0 src=0a894934")
                    TemplateBootLog.write(
                        "mod: form=bead radius=16 border=0.75 "
                        + "shadow=14 alpha=0.80 "
                        + "passthrough=1 src=0a894934")
                }
                .gesture(DragGesture(
                    minimumDistance: 0,
                    coordinateSpace: .global)
                    .onChanged { v in
                        // Inward swipe from the bead
                        // expands (host dock rule).
                        if minimized && !swipeExpanded {
                            let inward = edgeLeft
                                ? v.translation.width
                                : -v.translation.width
                            if inward > 16
                                && abs(v.translation.width)
                                    > abs(v.translation.height)
                                        * 1.45 {
                                swipeExpanded = true
                                tapCount += 1
                                restoreFromBead(in: geo.size)
                                TemplateBootLog.write(
                                    "mod: tap n=\(tapCount) "
                                    + "open=1 src=0a894934")
                                return
                            }
                        }
                        if swipeExpanded { return }
                        let dist = hypot(
                            v.translation.width,
                            v.translation.height)
                        if !dragging && dist >= 4 {
                            dragging = true
                            dragCount += 1
                            TemplateBootLog.write(
                                "mod: drag=start "
                                + "n=\(dragCount) src=0a894934")
                        }
                        if dragging {
                            offset = clamped(CGSize(
                                width: dragBase.width
                                    + v.translation.width,
                                height: dragBase.height
                                    + v.translation.height),
                                in: geo.size,
                                safe: geo.safeAreaInsets)
                        }
                    }
                    .onEnded { v in
                        if swipeExpanded {
                            swipeExpanded = false
                            dragBase = offset
                            return
                        }
                        let dist = hypot(
                            v.translation.width,
                            v.translation.height)
                        if dragging || dist >= 4 {
                            // Projected position decides
                            // the edge (host: centre +
                            // velocity * 0.08).
                            let projectedX =
                                v.predictedEndLocation.x
                            let left = projectedX
                                < geo.size.width / 2
                            edgeLeft = left
                            let targetX = left
                                ? 16 : geo.size.width - 16
                            if !open { minimized = true }
                            withAnimation(snapAnim) {
                                offset.width = targetX
                                    - (geo.size.width - 44)
                            }
                            dragBase = offset
                            dragging = false
                            let cy = geo.size.height * 0.62
                                + offset.height
                            TemplateBootLog.write(
                                "mod: drag=end "
                                + "n=\(dragCount) "
                                + "snap=\(left ? "left" : "right") "
                                + "edge=\(left ? "left" : "right") "
                                + "x=\(Int(targetX)) "
                                + "y=\(Int(cy)) src=0a894934")
                            TemplateBootLog.write(
                                "mod: snap="
                                + (left ? "left" : "right")
                                + " edge="
                                + (left ? "left" : "right")
                                + " x=\(Int(targetX)) "
                                + "y=\(Int(cy)) src=0a894934")
                            if minimized { logFormCollapse() }
                        } else {
                            tapCount += 1
                            if minimized {
                                restoreFromBead(in: geo.size)
                            } else if open {
                                withAnimation(collapseAnim) {
                                    open = false
                                }
                                logFormCollapse()
                            } else {
                                withAnimation(expandAnim) {
                                    open = true
                                }
                                logFormExpand()
                            }
                            TemplateBootLog.write(
                                "mod: tap n=\(tapCount) "
                                + "open=\(open ? 1 : 0) "
                                + "src=0a894934")
                        }
                    })
            }
            .onChange(of: geo.size) { size in
                // Rotation: clamp both, re-snap the bead
                // to its edge, 0.24s ease-in-out (host).
                withAnimation(.easeInOut(duration: 0.24)) {
                    offset = clamped(offset, in: size,
                                     safe: geo.safeAreaInsets)
                    if minimized {
                        let targetX = edgeLeft
                            ? 16 : size.width - 16
                        offset.width = targetX
                            - (size.width - 44)
                    }
                    panelOffset = clampedPanel(panelOffset,
                                               in: size)
                }
                dragBase = offset
                panelDragBase = panelOffset
                let x = size.width - 44 + offset.width
                let y = size.height * 0.62 + offset.height
                TemplateBootLog.write(
                    "mod: form=clamp w=\(Int(size.width)) "
                    + "h=\(Int(size.height)) edge="
                    + (edgeLeft ? "left" : "right")
                    + " x=\(Int(x)) y=\(Int(y)) src=0a894934")
            }
        }
    }
}

private struct ModifierPanel: View {
    let dataDir: String
    let english: Bool
    var onClose: () -> Void
    var onMinimize: () -> Void
    var onHeaderDrag: (CGSize) -> Void
    var onHeaderDragEnd: () -> Void

    @State private var type = 0 // DWORD FLOAT DOUBLE QWORD
    @State private var valueText = ""
    @State private var editText = ""
    @State private var status = ""
    @State private var scanning = false
    @State private var hitCount = 0
    @State private var results: [(addr: UInt64, text: String)] = []
    @State private var selected: UInt64?
    @State private var saved: [ModSavedEntry] = []
    @State private var speed = 1.0
    @State private var freezeTimer: Timer?

    private func L(_ zh: String, _ en: String) -> String {
        english ? en : zh
    }
    private var typeNames: [String] {
        ["DWORD", "FLOAT", "DOUBLE", "QWORD"]
    }
    private var size: Int32 { (type == 0 || type == 1) ? 4 : 8 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                // Title bar is the panel drag handle (global
                // coords, same w71 fix as the icon); minimize/
                // close stay plain Buttons outside the handle
                // so a drag never fires them.
                HStack(spacing: 5) {
                    // Host title bar: 38pt, 20pt icon,
                    // 7pt status dot, 13pt semibold title.
                    Image(
                        systemName:
                            "wrench.and.screwdriver.fill")
                        .font(.system(size: 13,
                                      weight: .semibold))
                        .foregroundStyle(modAccent)
                        .frame(width: 20, height: 20)
                    Circle().fill(Color.orange)
                        .frame(width: 7, height: 7)
                    Text(L("修改器", "Modifier"))
                        .font(.system(size: 13,
                                      weight: .semibold))
                    Spacer()
                    Image(systemName: "line.3.horizontal")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(
                    minimumDistance: 4,
                    coordinateSpace: .global)
                    .onChanged { v in
                        onHeaderDrag(v.translation)
                    }
                    .onEnded { _ in onHeaderDragEnd() })
                // w71: minimize is its own action (panel
                // hides, icon snaps half-hidden to edge);
                // both buttons get a 44pt plain hit area so
                // the header drag handle cannot swallow taps.
                Button {
                    onMinimize()
                } label: {
                    // 24pt visual circle (host bar
                    // button), 44pt hit area.
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11,
                                      weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Color.secondary
                            .opacity(0.12), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("最小化", "Minimize"))
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11,
                                      weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Color.secondary
                            .opacity(0.12), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(L("关闭", "Close"))
                .buttonStyle(.plain)
            }
            .frame(minHeight: 38)
            Label(L("搜索", "Search"),
                  systemImage: "magnifyingglass")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Picker("", selection: $type) {
                ForEach(0..<4, id: \.self) {
                    Text(typeNames[$0]).tag($0)
                }
            }
            .pickerStyle(.segmented)
            HStack {
                TextField(L("数值", "Value"), text: $valueText)
                    .keyboardType(.numbersAndPunctuation)
                    .textFieldStyle(.roundedBorder)
                Button(L("精确搜索", "Exact")) {
                    scan(mode: 0)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(scanning || valueText.isEmpty)
                Button(L("模糊搜索", "Fuzzy")) {
                    scan(mode: 1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(scanning)
            }
            HStack(spacing: 8) {
                Button(L("变化了", "Changed")) { scan(mode: 2) }
                Button(L("没变化", "Same")) { scan(mode: 3) }
                Button(L("变大了", "Bigger")) { scan(mode: 4) }
                Button(L("变小了", "Smaller")) { scan(mode: 5) }
                Button(L("再筛数值", "Refine")) { scan(mode: 6) }
                    .disabled(valueText.isEmpty)
            }
            .font(.footnote.weight(.medium))
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(scanning || hitCount == 0)
            if scanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("搜索中…", "Searching…"))
                        .font(.footnote)
                }
            }
            if !status.isEmpty {
                Label(status, systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            List {
                Section(L("结果", "Results")
                        + " (\(hitCount))") {
                    ForEach(results, id: \.addr) { r in
                        Button {
                            selected = r.addr
                            editText = r.text
                        } label: {
                            HStack {
                                Text(String(format: "0x%llX",
                                            r.addr))
                                    .font(.caption.monospaced())
                                Spacer()
                                Text(r.text)
                                    .font(.caption.monospaced())
                                if selected == r.addr {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(modAccent)
                                        .font(.caption.weight(.bold))
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                        .listRowBackground(
                            selected == r.addr
                                ? modAccent.opacity(0.12)
                                : Color.clear)
                    }
                }
                if !saved.isEmpty {
                    Section(L("保存·冻结", "Saved · Frozen")) {
                        ForEach(saved) { e in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(String(format: "0x%llX",
                                                e.addr))
                                        .font(.caption.monospaced())
                                    Text("\(typeNames[e.type]) "
                                         + e.valueText)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(e.frozen
                                       ? L("解冻", "Unfreeze")
                                       : L("冻结", "Freeze")) {
                                    toggleFreeze(e)
                                }
                                .font(.footnote)
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Button(role: .destructive) {
                                    saved.removeAll {
                                        $0.id == e.id
                                    }
                                    persistSaved()
                                    restartFreezeTimer()
                                } label: {
                                    Image(systemName: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .frame(minHeight: 140)
            HStack {
                TextField(L("改成", "New value"), text: $editText)
                    .keyboardType(.numbersAndPunctuation)
                    .textFieldStyle(.roundedBorder)
                Button(L("改值", "Write")) { writeSelected() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(selected == nil || editText.isEmpty)
                Button(L("冻结", "Freeze")) { freezeSelected() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(selected == nil || editText.isEmpty)
                Button(L("保存", "Save")) { saveSelected() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(selected == nil)
            }
            HStack {
                Label(L("变速", "Speed"),
                      systemImage: "gauge.with.dots.needle.50percent")
                    .font(.footnote)
                Picker("", selection: $speed) {
                    Text("0.5x").tag(0.5)
                    Text("1x").tag(1.0)
                    Text("2x").tag(2.0)
                    Text("5x").tag(5.0)
                }
                .pickerStyle(.segmented)
                .onChange(of: speed) { v in
                    apkcontainer_mod_set_speed(v)
                    status = L("变速 ", "Speed ")
                        + "\(v)x"
                }
            }
            HStack {
                Label(L("Lua 脚本", "Lua scripts"),
                      systemImage: "curlybraces")
                    .font(.footnote)
                Spacer()
                Text(L("后续", "Later"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.12),
                                in: Capsule())
            }
            Text(L("系统画中画与宿主多任务共用一个，先用贴边小窗",
                   "System PiP is shared with host multitask; edge bead for now"))
                .font(.caption2).foregroundStyle(.tertiary)
            Text(L("重启后地址失效，要重新搜索",
                   "Addresses expire after restart"))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(16)
        .onAppear {
            loadSaved()
            speed = apkcontainer_mod_speed()
            restartFreezeTimer()
        }
        .onDisappear { freezeTimer?.invalidate() }
    }

    // MARK: value <-> bits

    private func bits(from text: String, type t: Int)
        -> UInt64? {
        switch t {
        case 0:
            if let v = Int64(text) {
                return UInt64(bitPattern: v) & 0xffffffff
            }
            if let v = UInt64(text) { return v & 0xffffffff }
            return nil
        case 1:
            guard let v = Float(text) else { return nil }
            return UInt64(v.bitPattern)
        case 2:
            guard let v = Double(text) else { return nil }
            return v.bitPattern
        default:
            if let v = Int64(text) {
                return UInt64(bitPattern: v)
            }
            return UInt64(text)
        }
    }

    private func text(from bits: UInt64, type t: Int) -> String {
        switch t {
        case 0:
            return "\(Int32(bitPattern: UInt32(bits & 0xffffffff)))"
        case 1:
            return "\(Float(bitPattern: UInt32(bits & 0xffffffff)))"
        case 2:
            return "\(Double(bitPattern: bits))"
        default:
            return "\(Int64(bitPattern: bits))"
        }
    }

    // MARK: scan / write / freeze

    private func scan(mode: Int32) {
        let needValue = (mode == 0 || mode == 6)
        let value = bits(from: valueText, type: type) ?? 0
        if needValue && bits(from: valueText, type: type) == nil {
            status = L("数值不对", "Bad value")
            return
        }
        scanning = true
        status = ""
        let t = Int32(type)
        DispatchQueue.global(qos: .userInitiated).async {
            var writable: UInt64 = 0
            _ = apkcontainer_mod_attach(&writable)
            var truncated: Int32 = 0
            let n = apkcontainer_mod_scan(t, mode, value,
                                          &truncated)
            var rows: [(addr: UInt64, text: String)] = []
            let show = min(Int(n), 200)
            if show > 0 {
                for i in 0..<show {
                    var addr: UInt64 = 0
                    var last: UInt64 = 0
                    var cur: UInt64 = 0
                    if apkcontainer_mod_result_at(
                        Int32(i), &addr, &last, &cur) {
                        rows.append((addr,
                                     text(from: cur,
                                          type: Int(t))))
                    }
                }
            }
            DispatchQueue.main.async {
                scanning = false
                hitCount = max(0, Int(n))
                results = rows
                selected = nil
                if n < 0 {
                    status = L("搜索失败，权限不够",
                               "Scan failed: no permission")
                } else if truncated != 0 {
                    status = L("结果太多已截断，再筛一次",
                               "Too many results, refine again")
                } else {
                    status = L("找到 ", "Found ")
                        + "\(hitCount)"
                }
            }
        }
    }

    private func writeSelected() {
        guard let addr = selected,
              let b = bits(from: editText, type: type) else {
            status = L("数值不对", "Bad value")
            return
        }
        if apkcontainer_mod_write(addr, size, b) {
            status = L("已改值", "Written")
            refreshResults()
        } else {
            status = L("写失败，权限不够或地址失效",
                       "Write failed: no permission")
        }
    }

    private func refreshResults() {
        var rows: [(addr: UInt64, text: String)] = []
        for i in 0..<min(hitCount, 200) {
            var addr: UInt64 = 0
            var last: UInt64 = 0
            var cur: UInt64 = 0
            if apkcontainer_mod_result_at(Int32(i), &addr,
                                          &last, &cur) {
                rows.append((addr, text(from: cur, type: type)))
            }
        }
        results = rows
    }

    private func saveSelected(frozen: Bool = false) {
        guard let addr = selected else { return }
        let value = editText.isEmpty ? valueText : editText
        saved.removeAll { $0.addr == addr && $0.type == type }
        saved.append(ModSavedEntry(addr: addr, type: type,
                                   valueText: value,
                                   frozen: frozen))
        persistSaved()
        restartFreezeTimer()
        status = L("已保存", "Saved")
    }

    private func freezeSelected() {
        writeSelected()
        saveSelected(frozen: true)
    }

    private func toggleFreeze(_ e: ModSavedEntry) {
        guard let i = saved.firstIndex(where: { $0.id == e.id })
        else { return }
        saved[i].frozen.toggle()
        persistSaved()
        restartFreezeTimer()
    }

    private func restartFreezeTimer() {
        freezeTimer?.invalidate()
        freezeTimer = nil
        let frozen = saved.filter { $0.frozen }
        guard !frozen.isEmpty else {
            apkcontainer_mod_note_freeze(0, 0, 0)
            return
        }
        var ticks = 0
        // w71 CPU: freeze rewrite 0.5s -> 1.0s (half the
        // wakeups/writes, value still held).
        freezeTimer = Timer.scheduledTimer(
            withTimeInterval: 1.0, repeats: true) { _ in
            var writes = 0
            var fails = 0
            for e in frozen {
                guard let b = bits(from: e.valueText,
                                   type: e.type) else {
                    fails += 1
                    continue
                }
                let sz: Int32 = (e.type == 0 || e.type == 1)
                    ? 4 : 8
                if apkcontainer_mod_write_quiet(e.addr, sz, b) {
                    writes += 1
                } else {
                    fails += 1
                }
            }
            ticks += 1
            if ticks % 25 == 1 || fails > 0 {
                apkcontainer_mod_note_freeze(
                    Int32(frozen.count), Int32(writes),
                    Int32(fails))
            }
        }
    }

    // MARK: persistence (guest Documents)

    private var savedURL: URL {
        URL(fileURLWithPath: dataDir)
            .appendingPathComponent("mod-saved.json")
    }

    private func loadSaved() {
        guard let data = try? Data(contentsOf: savedURL),
              let list = try? JSONDecoder().decode(
                [ModSavedEntry].self, from: data) else { return }
        saved = list
    }

    private func persistSaved() {
        if let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: savedURL, options: .atomic)
        }
    }
}

#endif
