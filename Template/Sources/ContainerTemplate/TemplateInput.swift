import Foundation
import GameController
import UIKit
import HuskEngine

// TemplateInput — 手柄 / 键盘 / 鼠标映射到安卓输入。
// 按钮/按键走 tl_javaapp_key（Android KeyEvent 码），
// 鼠标移动/点击走 tl_javaapp_touch 指针。预设：
// default（手柄标准+方向键）、arrows（方向键+Z/X）、wasd。

final class TemplateInput {
    static let shared = TemplateInput()
    private var preset = "default"
    private weak var view: TemplateMetalView?
    private var mousePoint = CGPoint(x: 400, y: 800)
    private var stickState: [String: Bool] = [:]
    private var started = false

    func start(enabled: Bool, preset: String, view: TemplateMetalView) {
        self.preset = preset
        self.view = view
        guard enabled, !started else { return }
        started = true
        for c in GCController.controllers() { attach(c) }
        NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect, object: nil, queue: .main
        ) { [weak self] note in
            if let c = note.object as? GCController { self?.attach(c) }
        }
        if let kb = GCKeyboard.coalesced { attachKeyboard(kb) }
        NotificationCenter.default.addObserver(
            forName: .GCKeyboardDidConnect, object: nil, queue: .main
        ) { [weak self] note in
            if let kb = note.object as? GCKeyboard {
                self?.attachKeyboard(kb)
            }
        }
        if let mouse = GCMouse.current { attachMouse(mouse) }
        NotificationCenter.default.addObserver(
            forName: .GCMouseDidConnect, object: nil, queue: .main
        ) { [weak self] note in
            if let m = note.object as? GCMouse { self?.attachMouse(m) }
        }
        TemplateBootLog.write(
            "input: gamepad=1 preset=\(preset) controllers=\(GCController.controllers().count) src=0e04bc77")
    }

    private func key(_ code: Int32, _ down: Bool) {
        tl_javaapp_key(code, down)
        TemplateFull.noteInput()
    }

    private func bind(_ button: GCControllerButtonInput?, _ code: Int32) {
        button?.pressedChangedHandler = { [weak self] _, _, pressed in
            self?.key(code, pressed)
        }
    }

    private func attach(_ controller: GCController) {
        guard let pad = controller.extendedGamepad else { return }
        // Android: BUTTON_A=96 B=97 X=99 Y=100 L1=102 R1=103
        // L2=104 R2=105 DPAD_UP=19 DOWN=20 LEFT=21 RIGHT=22
        // START=108 SELECT=109 THUMBL=106 THUMBR=107
        bind(pad.buttonA, 96)
        bind(pad.buttonB, 97)
        bind(pad.buttonX, 99)
        bind(pad.buttonY, 100)
        bind(pad.leftShoulder, 102)
        bind(pad.rightShoulder, 103)
        bind(pad.leftTrigger, 104)
        bind(pad.rightTrigger, 105)
        bind(pad.dpad.up, 19)
        bind(pad.dpad.down, 20)
        bind(pad.dpad.left, 21)
        bind(pad.dpad.right, 22)
        bind(pad.buttonMenu, 108)
        bind(pad.buttonOptions, 109)
        bind(pad.leftThumbstickButton, 106)
        bind(pad.rightThumbstickButton, 107)
        pad.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in
            self?.stick("l", x: x, y: y)
        }
        pad.rightThumbstick.valueChangedHandler = { [weak self] _, x, y in
            self?.stick("r", x: x, y: y)
        }
        TemplateBootLog.write("input: controller connected src=0e04bc77")
    }

    private func stick(_ id: String, x: Float, y: Float) {
        let dirs: [(String, Bool, Int32)] = [
            ("u", y > 0.5, 19), ("d", y < -0.5, 20),
            ("l", x < -0.5, 21), ("r", x > 0.5, 22),
        ]
        for (suffix, on, code) in dirs {
            let k = id + suffix
            if stickState[k] != on {
                stickState[k] = on
                key(code, on)
            }
        }
    }

    private func attachKeyboard(_ keyboard: GCKeyboard) {
        keyboard.keyboardInput?.keyChangedHandler = {
            [weak self] _, _, keyCode, pressed in
            guard let self, let code = self.mapKey(keyCode) else { return }
            self.key(code, pressed)
        }
        TemplateBootLog.write("input: keyboard connected src=0e04bc77")
    }

    private func mapKey(_ k: GCKeyCode) -> Int32? {
        // Android: DPAD 19-22, ENTER=66, SPACE=62, BACK=4,
        // WASD=51/29/47/32, Z=54 X=52, TAB=61, DEL=67
        switch k {
        case .upArrow: return 19
        case .downArrow: return 20
        case .leftArrow: return 21
        case .rightArrow: return 22
        case .returnOrEnter: return 66
        case .spacebar: return 62
        case .escape: return 4
        case .tab: return 61
        case .deleteOrBackspace: return 67
        case .keyW: return preset == "wasd" ? 19 : 51
        case .keyA: return preset == "wasd" ? 21 : 29
        case .keyS: return preset == "wasd" ? 20 : 47
        case .keyD: return preset == "wasd" ? 22 : 32
        case .keyZ: return preset == "arrows" ? 96 : 54
        case .keyX: return preset == "arrows" ? 97 : 52
        case .keyJ: return 96
        case .keyK: return 97
        default: return nil
        }
    }

    private func attachMouse(_ mouse: GCMouse) {
        mouse.mouseInput?.mouseMovedHandler = { [weak self] _, dx, dy in
            guard let self, let view = self.view else { return }
            self.mousePoint.x = max(0, min(view.bounds.width,
                                           self.mousePoint.x + CGFloat(dx)))
            self.mousePoint.y = max(0, min(view.bounds.height,
                                           self.mousePoint.y - CGFloat(dy)))
            TemplateFull.noteInput()
        }
        mouse.mouseInput?.leftButton.pressedChangedHandler = {
            [weak self] _, _, pressed in
            guard let self, let view = self.view else { return }
            let scale = view.window?.screen.scale ?? 3
            tl_javaapp_touch(pressed ? 0 : 2, 9,
                             Float(self.mousePoint.x * scale),
                             Float(self.mousePoint.y * scale))
            TemplateFull.noteInput()
        }
        mouse.mouseInput?.rightButton?.pressedChangedHandler = {
            [weak self] _, _, pressed in
            if pressed { self?.key(4, true); self?.key(4, false) }
        }
        TemplateBootLog.write("input: mouse connected src=0e04bc77")
    }
}
