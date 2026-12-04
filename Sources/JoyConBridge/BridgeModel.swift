import Foundation
import SwiftUI

/// Wires JoyConHIDService ⇄ DsuServer and exposes state to the menu bar UI.
final class BridgeModel: ObservableObject {

    static let shared = BridgeModel()

    @Published var leftConnected = false
    @Published var rightConnected = false
    @Published var serverRunning = false
    @Published var clientCount = 0
    @Published var logLines: [String] = []
    @Published var leftHz: Double = 0
    @Published var rightHz: Double = 0
    @Published var watchdogEnabled: Bool
    @Published var loginItemEnabled = false

    let hid = JoyConHIDService.shared
    let dsu = DsuServer()
    let watchdog = ConnectionWatchdog.shared

    /// Slot mapping: left Joy-Con → slot, right Joy-Con → slot.
    var leftSlot: UInt8 { 0 }
    var rightSlot: UInt8 { 1 }

    private var sampleCounter: [JoyConHIDService.Side: Int] = [:]
    private var lastHzTick = Date()

    private init() {
        watchdogEnabled = UserDefaults.standard.object(forKey: "watchdogEnabled") as? Bool ?? true
        watchdog.enabled = watchdogEnabled
        loginItemEnabled = LoginItem.isEnabled
        // HID → DSU
        hid.onMotion = { [weak self] side, sample in
            guard let self else { return }
            self.sampleCounter[side, default: 0] += 1
            let slot = side == .left ? self.leftSlot : self.rightSlot
            self.dsu.submitMotion(slot: slot,
                                  gx: sample.gx, gy: sample.gy, gz: sample.gz,
                                  ax: sample.ax, ay: sample.ay, az: sample.az)
        }
        hid.onInput = { [weak self] side, snap in
            guard let self else { return }
            let slot = side == .left ? self.leftSlot : self.rightSlot
            let i = self.dsuInput(from: snap)
            self.dsu.submitInput(slot: slot, buttons1: i.buttons1, buttons2: i.buttons2,
                                 ps: i.ps, touch: i.touch,
                                 lx: i.lx, ly: i.ly, rx: i.rx, ry: i.ry, battery: i.battery)
        }
        hid.onConnectionChange = { [weak self] side, on in
            DispatchQueue.main.async {
                guard let self else { return }
                if side == .left { self.leftConnected = on } else { self.rightConnected = on }
                self.pushLog("\(side == .left ? "左" : "右") Joy-Con \(on ? "已连接" : "已断开")")
            }
            let slot = side == .left ? self?.leftSlot : self?.rightSlot
            if let slot { self?.dsu.updatePad(slot: slot, connected: on) }
        }
        dsu.onLog = { [weak self] line in
            DispatchQueue.main.async { self?.pushLog(line) }
        }
        dsu.onClientListChange = { [weak self] count in
            DispatchQueue.main.async { self?.clientCount = count }
        }
        watchdog.onLog = { [weak self] line in
            DispatchQueue.main.async { self?.pushLog(line) }
        }

        // 1 Hz rate meter.
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let l = self.sampleCounter[.left, default: 0]
            let r = self.sampleCounter[.right, default: 0]
            self.sampleCounter = [:]
            self.leftHz = Double(l)
            self.rightHz = Double(r)
        }
    }

    func startAll() {
        hid.start()
        dsu.start(port: 26760)
        watchdog.start()
        // 首次运行默认开启登录自启（之后以用户开关为准）。
        if UserDefaults.standard.object(forKey: "loginItemEnabled") == nil {
            setLoginItem(true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.serverRunning = self.dsu.isRunning
        }
        pushLog("JoyConBridge 已启动")
    }

    func setWatchdog(_ on: Bool) {
        watchdogEnabled = on
        watchdog.enabled = on
        UserDefaults.standard.set(on, forKey: "watchdogEnabled")
        pushLog("假连接看门狗\(on ? "已开启" : "已关闭")")
    }

    func setLoginItem(_ on: Bool) {
        do {
            try LoginItem.setEnabled(on)
            loginItemEnabled = LoginItem.isEnabled
            UserDefaults.standard.set(loginItemEnabled, forKey: "loginItemEnabled")
            if loginItemEnabled {
                pushLog(LoginItem.needsApproval
                        ? "开机自启已注册，请在 系统设置 → 登录项 中批准"
                        : "开机自启已开启")
            } else {
                pushLog("开机自启已关闭")
            }
        } catch {
            loginItemEnabled = LoginItem.isEnabled
            pushLog("开机自启设置失败：\(error.localizedDescription)")
        }
    }

    func stopServer() {
        dsu.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            self.serverRunning = self.dsu.isRunning
        }
    }

    func startServer() {
        dsu.start(port: 26760)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.serverRunning = self.dsu.isRunning
        }
    }

    func quit() {
        watchdog.stop()
        hid.stop()
        dsu.stop()
        exit(0)
    }

    /// Hidden `--selftest` mode: marks slot 0 connected and streams synthetic
    /// motion so `tools/probe_dsu.py` can validate the pad-data packet layout
    /// end-to-end without physical hardware.
    func runSelfTest() {
        NSLog("BridgeModel: runSelfTest engaged")
        dsu.updatePad(slot: 0, connected: true)
        pushLog("selftest: slot 0 合成体感注入中")
        var t: Float = 0
        Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            t += 0.05
            self.dsu.submitMotion(slot: 0,
                                  gx: sin(t) * 10, gy: cos(t) * 10, gz: 1,
                                  ax: sin(t) * 0.2, ay: 0, az: 1)
            if t > 12 { timer.invalidate(); self.dsu.updatePad(slot: 0, connected: false) }
        }
    }

    func pushLog(_ line: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logLines.append("[\(stamp)] \(line)")
        if logLines.count > 200 { logLines.removeFirst(logLines.count - 200) }
    }

    /// Joy-Con raw snapshot → DSU button/stick wire values.
    ///
    /// DSU buttons1: 7=DPadL 6=DPadD 5=DPadR 4=DPadU 3=Options 2=R3 1=L3 0=Share
    /// DSU buttons2: 7=Y 6=B 5=A 4=X 3=R1 2=L1 1=R2 0=L2
    /// Joy-Con bytes: [2]=right-side (0=Y 1=X 2=B 3=A 4=SR 5=SL 6=R 7=ZR)
    ///                [3]=misc (0=Minus 1=Plus 2=RStick 3=LStick 4=Home 5=Capture)
    ///                [4]=left-side (0=Down 1=Up 2=Right 3=Left 4=SR 5=SL 6=L 7=ZL)
    private func dsuInput(from snap: JoyConHIDService.InputSnapshot)
        -> (buttons1: UInt8, buttons2: UInt8, ps: UInt8, touch: UInt8,
            lx: UInt8, ly: UInt8, rx: UInt8, ry: UInt8, battery: UInt8) {
        let b0 = snap.buttonBytes.0, b1 = snap.buttonBytes.1, b2 = snap.buttonBytes.2

        var buttons1: UInt8 = 0
        if b2 & 0x08 != 0 { buttons1 |= 1 << 7 } // D-Pad Left
        if b2 & 0x01 != 0 { buttons1 |= 1 << 6 } // D-Pad Down
        if b2 & 0x04 != 0 { buttons1 |= 1 << 5 } // D-Pad Right
        if b2 & 0x02 != 0 { buttons1 |= 1 << 4 } // D-Pad Up
        if b1 & 0x02 != 0 { buttons1 |= 1 << 3 } // Options ← Plus
        if b1 & 0x04 != 0 { buttons1 |= 1 << 2 } // R3 ← RStick press
        if b1 & 0x08 != 0 { buttons1 |= 1 << 1 } // L3 ← LStick press
        if b1 & 0x01 != 0 { buttons1 |= 1 << 0 } // Share ← Minus

        var buttons2: UInt8 = 0
        if b0 & 0x01 != 0 { buttons2 |= 1 << 7 } // Y
        if b0 & 0x04 != 0 { buttons2 |= 1 << 6 } // B
        if b0 & 0x08 != 0 { buttons2 |= 1 << 5 } // A
        if b0 & 0x02 != 0 { buttons2 |= 1 << 4 } // X
        if b0 & 0x40 != 0 { buttons2 |= 1 << 3 } // R1 ← R
        if b2 & 0x40 != 0 { buttons2 |= 1 << 2 } // L1 ← L
        if b0 & 0x80 != 0 { buttons2 |= 1 << 1 } // R2 ← ZR
        if b2 & 0x80 != 0 { buttons2 |= 1 << 0 } // L2 ← ZL

        let ps: UInt8 = (b1 & 0x10 != 0) ? 1 : 0      // Home
        let touch: UInt8 = (b1 & 0x20 != 0) ? 1 : 0   // Capture

        // Stick: 12-bit raw → 8-bit DSU. Y inverted (DSU is up-positive).
        func to8(_ v: UInt16) -> UInt8 {
            UInt8(max(0, min(255, Int(v) * 255 / 4095)))
        }
        let lx = to8(snap.stickX)
        let ly = 255 - to8(snap.stickY)

        // Battery nibble 0...8 → DSU 0x01 dying … 0x05 full.
        let battery: UInt8
        switch snap.batteryLevel {
        case 0: battery = 0x01
        case 1, 2: battery = 0x02
        case 3: battery = 0x03
        case 4: battery = 0x04
        default: battery = 0x05
        }

        return (buttons1, buttons2, ps, touch, lx, ly, 128, 128, battery)
    }
}
