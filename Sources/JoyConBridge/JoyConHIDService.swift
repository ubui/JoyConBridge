import Foundation
import IOKit.hid

/// Direct Joy-Con HID access — bypasses Apple Game Controller, which
/// recognises Joy-Cons but never exposes their IMU on macOS.
///
/// The protocol flow is ported from the battle-tested SDL `SDL_hidapi_switch.c`
/// sequence (zlib): enable vibration → enable IMU → SPI calibration read →
/// input report mode 0x30, each subcommand ACK-gated via 0x21 replies.
/// Calibration math follows dekuNukem's Nintendo_Switch_Reverse_Engineering
/// notes cross-checked against SDL's `LoadIMUCalibration`.
///
/// Each hand is a separate HID device (VID 0x057E, PID 0x2006 = L / 0x2007 = R).
/// IOKit manager-level callbacks always carry the report ID at buf[0]
/// (raw-probe verified), so parsing offsets below are id-stripped (buf+1).
/// Report 0x30 payload layout (per SDL `SwitchControllerStatePacket_t`):
/// counter@0, battery@1, buttons@2..4, stickL@5..7, stickR@8..10,
/// vibrationCode@11, IMU 3×12B @12/24/36.
public final class JoyConHIDService {

    public static let shared = JoyConHIDService()

    public enum Side: String, Sendable {
        case left, right
    }

    /// Converted IMU sample in wire units: gyro deg/s, accel G.
    public struct MotionSample: Sendable {
        public var gx: Float, gy: Float, gz: Float
        public var ax: Float, ay: Float, az: Float
    }

    /// Button/stick snapshot decoded from report 0x30 (per-hand raw bits).
    public struct InputSnapshot: Sendable {
        /// dekuNukem bytes 3-5: [right-side, misc, left-side] button bits.
        public var buttonBytes: (UInt8, UInt8, UInt8) = (0, 0, 0)
        /// Decoded stick of this half, 0..4095 raw, center ~2048.
        public var stickX: UInt16 = 2048
        public var stickY: UInt16 = 2048
        /// Battery nibble 0..8 from status byte.
        public var batteryLevel: Int = 4
    }

    // MARK: - Public state

    public private(set) var lastSample: [Side: MotionSample] = [:]
    public private(set) var lastInput: [Side: InputSnapshot] = [:]
    public private(set) var connected: Set<Side> = []
    /// Set false to pause IMU forwarding without detaching devices.
    public var motionEnabled = true

    /// Forwarding hooks (called on the HID queue).
    public var onMotion: ((Side, MotionSample) -> Void)?
    public var onInput: ((Side, InputSnapshot) -> Void)?
    public var onConnectionChange: ((Side, Bool) -> Void)?

    // MARK: - Private state

    private var manager: IOHIDManager?
    private let queue = DispatchQueue(label: "joyconbridge.hid")
    private var states: [DeviceState] = []
    private var started = false

    // MARK: - Lifecycle

    public func start() {
        queue.async { [self] in
            guard !started else { return }
            started = true

            let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            self.manager = manager

            let matching: [[String: Any]] = [
                [kIOHIDVendorIDKey: 0x057E, kIOHIDProductIDKey: 0x2006], // Joy-Con L
                [kIOHIDVendorIDKey: 0x057E, kIOHIDProductIDKey: 0x2007], // Joy-Con R
            ]
            IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)

            let opaque = Unmanaged.passUnretained(self).toOpaque()
            IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
                guard let context else { return }
                let service = Unmanaged<JoyConHIDService>.fromOpaque(context).takeUnretainedValue()
                service.attach(device)
            }, opaque)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
                guard let context else { return }
                let service = Unmanaged<JoyConHIDService>.fromOpaque(context).takeUnretainedValue()
                service.detach(device)
            }, opaque)

            // Reports go through the MANAGER-level callback, registered before
            // activation. Per-device IOHIDDeviceRegisterInputReportCallback is
            // illegal after IOHIDManagerActivate ("Device has already been
            // activated/cancelled" assertion) — that was the launch crash.
            // Signature is (manager, callback, context): no buffer parameter.
            IOHIDManagerRegisterInputReportCallback(manager, { context, _, sender, _, reportID, report, length in
                guard let context, let sender else { return }
                let service = Unmanaged<JoyConHIDService>.fromOpaque(context).takeUnretainedValue()
                let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
                service.handleInput(device: device, reportID: reportID, report: UnsafePointer(report), length: length)
            }, opaque)

            IOHIDManagerSetDispatchQueue(manager, queue)
            IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerActivate(manager)
            NSLog("JoyConHIDService: started (VID 0x057E PID 0x2006/0x2007)")
        }
    }

    public func stop() {
        queue.async { [self] in
            guard started else { return }
            started = false
            for state in states { close(state) }
            states.removeAll()
            connected.removeAll()
            if let manager {
                IOHIDManagerCancel(manager)
                IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            manager = nil
        }
    }

    // MARK: - Device attach / detach

    private func attach(_ device: IOHIDDevice) {
        let pid = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue ?? 0
        let side: Side = pid == 0x2006 ? .left : .right
        guard states.allSatisfy({ $0.device !== device }) else { return }

        // macOS 为每个 Joy-Con 同时暴露两个 HID 对象：
        //   IOHIDUserDevice              —— 原始报告（0x21 ACK / 0x30 IMU）
        //   AppleGCHIDUserEventDriver    —— 系统游戏控制器封装，不转发原始 IMU
        // 两者 PID 相同，若都初始化会重复发送握手命令、争抢 HID 接口，
        // 严重时启动后报告停更。只接管原始接口。
        let service = IOHIDDeviceGetService(device)
        guard IOObjectConformsTo(service, "IOHIDUserDevice") != 0 else {
            NSLog("JoyConHIDService: 忽略 %@ 的系统游戏控制器封装对象", side.rawValue)
            return
        }

        var regID: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service, &regID)
        if states.contains(where: { $0.regID == regID && regID != 0 }) {
            NSLog("JoyConHIDService: Joy-Con \(side.rawValue) 重复 HID 对象 (regID=0x%lx)，忽略", regID)
            return
        }

        // IOHIDManagerOpen already opened matched devices; do NOT re-open or
        // register per-device callbacks here (both assert post-activation).
        let state = DeviceState(device: device, side: side)
        state.regID = regID
        states.append(state)

        NSLog("JoyConHIDService: attached Joy-Con \(side.rawValue) (regID=0x%lx)", regID)
        connected.insert(side)
        onConnectionChange?(side, true)
        sendNextStep(state)
    }

    private func detach(_ device: IOHIDDevice) {
        guard let state = states.first(where: { $0.device === device }) else { return }
        NSLog("JoyConHIDService: detached Joy-Con \(state.side.rawValue)")
        close(state)
        states.removeAll { $0 === state }
        connected.remove(state.side)
        onConnectionChange?(state.side, false)
    }

    private func close(_ state: DeviceState) {
        // Nothing per-device to unregister: input callback lives on the manager.
    }

    // MARK: - Init sequencer (SDL blueprint)

    fileprivate enum InitStep: Equatable {
        case subcommand(UInt8, Data)
        case readSPI(UInt32, UInt8) // address, length
    }

    private static let initStepTimeout: TimeInterval = 2.0
    private static let initMaxRetries = 3

    private func makeInitSteps() -> [InitStep] {
        [
            // SDL order. 0x41 (SetIMUSensitivity) deliberately skipped:
            // factory defaults are accel ±8G / gyro ±2000 dps — the ranges the
            // calibration coefficients assume.
            .subcommand(0x48, Data([0x01])),          // Enable vibration
            .subcommand(0x40, Data([0x01])),          // Enable IMU
            .readSPI(0x6020, 24),                     // factory IMU calibration
            .readSPI(0x8026, 24),                     // user IMU calibration (magic 0xA1B2)
            .subcommand(0x03, Data([0x30])),          // standard full report mode (IMU on)
        ]
    }

    private func sendNextStep(_ state: DeviceState) {
        if !state.initStarted {
            state.initStarted = true
            state.initSteps = makeInitSteps()
            // Stagger multi-device init: offset each device by 500 ms so two
            // Joy-Cons connecting simultaneously don't race their subcommands.
            let stagger = Double(states.firstIndex(where: { $0 === state }) ?? 0) * 0.5
            if stagger > 0 {
                queue.asyncAfter(deadline: .now() + stagger) { [weak self] in
                    self?.advanceInit(state)
                }
                return
            }
        }
        advanceInit(state)
    }

    private func advanceInit(_ state: DeviceState) {
        guard state.initStarted, !state.initDone else { return }
        guard state.currentStep == nil else { return }
        guard !state.initSteps.isEmpty else {
            if !state.initDone {
                state.initDone = true
                NSLog("JoyConHIDService: %@ init complete, IMU live", state.side.rawValue)
            }
            return
        }
        let step = state.initSteps[0]
        state.currentStep = step
        switch step {
        case .subcommand(let id, let payload):
            sendSubcommand(state, id: id, payload: payload)
        case .readSPI(let address, let length):
            var payload = Data(count: 5)
            payload[0] = UInt8(address & 0xFF)
            payload[1] = UInt8((address >> 8) & 0xFF)
            payload[2] = UInt8((address >> 16) & 0xFF)
            payload[3] = UInt8((address >> 24) & 0xFF)
            payload[4] = length
            sendSubcommand(state, id: 0x10, payload: payload) // SPI flash read
        }
        scheduleTimeout(state, step: step, attempt: state.initRetryCount)
    }

    private func scheduleTimeout(_ state: DeviceState, step: InitStep, attempt: Int) {
        queue.asyncAfter(deadline: .now() + Self.initStepTimeout) { [weak self] in
            guard let self else { return }
            guard state.currentStep == step else { return }
            if attempt < Self.initMaxRetries {
                NSLog("JoyConHIDService: %@ init timeout, retry %d",
                      state.side.rawValue, attempt + 1)
                state.initRetryCount = attempt + 1
                switch step {
                case .subcommand(let id, let payload):
                    self.sendSubcommand(state, id: id, payload: payload)
                case .readSPI(let address, let length):
                    var payload = Data(count: 5)
                    payload[0] = UInt8(address & 0xFF)
                    payload[1] = UInt8((address >> 8) & 0xFF)
                    payload[2] = UInt8((address >> 16) & 0xFF)
                    payload[3] = UInt8((address >> 24) & 0xFF)
                    payload[4] = length
                    self.sendSubcommand(state, id: 0x10, payload: payload)
                }
                self.scheduleTimeout(state, step: step, attempt: attempt + 1)
            } else {
                NSLog("JoyConHIDService: %@ init step 0x%02x gave up after %d retries",
                      state.side.rawValue, self.stepId(step), Self.initMaxRetries)
                state.initRetryCount = 0
                state.currentStep = nil
                if !state.initSteps.isEmpty { state.initSteps.removeFirst() }
                self.advanceInit(state)
            }
        }
    }

    private func stepId(_ step: InitStep) -> UInt8 {
        switch step {
        case .subcommand(let id, _): return id
        case .readSPI: return 0x10
        }
    }

    private func completeStep(_ state: DeviceState, replyData: Data) {
        if let step = state.currentStep, case .readSPI(let address, let requestedLength) = step {
            // SPI read replies echo: 4B little-endian address + 1B length,
            // followed by the flash bytes. Both calibration reads use
            // subcommand 0x10, so a delayed reply from the previous read can
            // otherwise be mistaken for the current one. Verify the echoed
            // address/length before touching calibration state.
            guard replyData.count >= 5 else { return }
            let echoedAddress = UInt32(replyData[0])
                | (UInt32(replyData[1]) << 8)
                | (UInt32(replyData[2]) << 16)
                | (UInt32(replyData[3]) << 24)
            guard echoedAddress == address, Int(replyData[4]) == requestedLength else {
                NSLog("JoyConHIDService: %@ 忽略错位 SPI 应答（期望 0x%04x/%dB，收到 0x%04x/%dB）",
                      state.side.rawValue, address, requestedLength,
                      echoedAddress, Int(replyData[4]))
                return
            }
            let flash = Data(replyData.dropFirst(5).prefix(Int(requestedLength)))
            switch address {
            case 0x6020:
                NSLog("JoyConHIDService: %@ 出厂校准 0x6020 %d B: %@",
                      state.side.rawValue, flash.count,
                      flash.map { String(format: "%02x", $0) }.joined(separator: " "))
                state.calib.applyFactory(flash)
            case 0x8026:
                NSLog("JoyConHIDService: %@ 用户校准 0x8026 %d B: %@",
                      state.side.rawValue, flash.count,
                      flash.map { String(format: "%02x", $0) }.joined(separator: " "))
                state.calib.applyUser(flash)
            default:
                break
            }
            NSLog("JoyConHIDService: %@ 校准生效 accelScale=%@ gyroScale=%@ gyroOffset=%@",
                  state.side.rawValue,
                  "\(state.calib.accelScale)",
                  "\(state.calib.gyroScale)",
                  "\(state.calib.gyroOffset)")
        }
        state.currentStep = nil
        state.initRetryCount = 0
        if !state.initSteps.isEmpty { state.initSteps.removeFirst() }
        sendNextStep(state)
    }

    /// Output report 0x01: report ID + counter + neutral rumble (8B) +
    /// subcommand + payload.  macOS Bluetooth HID requires the report ID at
    /// buffer[0] (raw-probe verified: without it the Joy-Con silently drops
    /// subcommands — no 0x21 ACK ever arrives).
    private func sendSubcommand(_ state: DeviceState, id: UInt8, payload: Data) {
        var buf = [UInt8](repeating: 0, count: 49)
        buf[0] = 0x01                       // report ID
        buf[1] = state.packetCounter
        state.packetCounter = (state.packetCounter + 1) & 0x0F
        // Neutral HD-rumble block (dekuNukem): 00 01 40 40 × 2
        buf[2] = 0x00; buf[3] = 0x01; buf[4] = 0x40; buf[5] = 0x40
        buf[6] = 0x00; buf[7] = 0x01; buf[8] = 0x40; buf[9] = 0x40
        buf[10] = id
        let n = min(payload.count, 38)
        payload.copyBytes(to: &buf[11], count: n)

        let result = buf.withUnsafeBytes { raw -> IOReturn in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return kIOReturnBadArgument }
            return IOHIDDeviceSetReport(state.device, kIOHIDReportTypeOutput, 0x01, base, 49)
        }
        if result != kIOReturnSuccess {
            NSLog("JoyConHIDService: SetReport(0x%02x) failed 0x%08x for %@",
                  id, result, state.side.rawValue)
        }
    }

    // MARK: - Input parsing

    private func handleInput(device: IOHIDDevice, reportID: UInt32, report: UnsafePointer<UInt8>, length: Int) {
        guard let state = states.first(where: { $0.device === device }) else { return }
        handleInput(state, reportID: reportID, report: report, length: length)
    }

    private func handleInput(_ state: DeviceState, reportID: UInt32, report: UnsafePointer<UInt8>, length: Int) {
        guard length >= 2 else { return }
        let rid = UInt8(reportID & 0xFF)

        // IOKit manager-level callbacks include the report ID at byte 0
        // (verified via raw probe: 0x21 ACK lands at report[13], 0x30 buttons
        // at report[3..5]).  All payload offsets are relative to buf+1.
        let base = 1

        guard length > base else { return }
        let payload = report + base
        let payloadLen = length - base

        switch rid {
        case 0x21: // subcommand reply
            guard payloadLen > 13 else { return }
            let ack = payload[12]
            let echo = payload[13]
            guard echo == awaitingSubcommand(state) else { return }
            let replyData = payloadLen > 14
                ? Data(bytes: payload + 14, count: payloadLen - 14)
                : Data()
            if ack & 0x80 == 0 {
                NSLog("JoyConHIDService: subcommand 0x%02x nacked (0x%02x) on %@",
                      echo, ack, state.side.rawValue)
            }
            completeStep(state, replyData: replyData)

        case 0x30, 0x31, 0x32, 0x33: // standard full / NFC / IR modes
            // Buttons + stick (SDL SwitchControllerStatePacket_t):
            // counter@0 battery@1 buttons@2..4 stickL@5..7 stickR@8..10 vib@11
            guard payloadLen >= 12 else { return }
            var snap = InputSnapshot()
            snap.buttonBytes = (payload[2], payload[3], payload[4])
            // Each half fills only its own stick slot (raw-verified:
            // left → stickL @5..7, right → stickR @8..10; the unused slot
            // is all zeros).  Each axis is 12-bit packed across 3 bytes.
            let sk = state.side == .left ? 5 : 8
            let b0 = payload[sk], b1 = payload[sk + 1], b2 = payload[sk + 2]
            snap.stickX = UInt16(b0) | (UInt16(b1 & 0x0F) << 8)
            snap.stickY = (UInt16(b1) >> 4) | (UInt16(b2) << 4)
            snap.batteryLevel = Int((payload[1] >> 4) & 0x0F)
            lastInput[state.side] = snap
            onInput?(state.side, snap)

            // 3 IMU samples × 12B at payload offsets 12, 24, 36
            if motionEnabled {
                for sample in 0..<3 {
                    let off = 12 + sample * 12
                    guard payloadLen >= off + 12 else { break }
                    let s = IMURawSample(payload + off)
                    forward(state, raw: s)
                }
            }

        default:
            break
        }
    }

    private func awaitingSubcommand(_ state: DeviceState) -> UInt8? {
        guard let step = state.currentStep else { return nil }
        switch step {
        case .subcommand(let id, _): return id
        case .readSPI: return 0x10
        }
    }

    // MARK: - Conversion + forwarding

    private struct IMURawSample: Equatable {
        var ax: Int16, ay: Int16, az: Int16
        var gx: Int16, gy: Int16, gz: Int16

        init(_ p: UnsafePointer<UInt8>) {
            func s(_ i: Int) -> Int16 {
                Int16(bitPattern: UInt16(p[i]) | (UInt16(p[i + 1]) << 8))
            }
            ax = s(0); ay = s(2); az = s(4)
            gx = s(6); gy = s(8); gz = s(10)
        }
    }

    /// 运行时陀螺零偏追踪。
    ///
    /// Joy-Con 出厂 SPI 校准可能读取失败（静止偏移未减掉）或解析出
    /// 错误数值（偏移巨大）。这里用「静止窗口均值」实测零偏并减掉，
    /// 不依赖 SPI 校准是否正确。静止判定：|accel| ≈ 1 g 且陀螺方差小。
    private struct GyroZeroTracker {
        var offset: (Float, Float, Float) = (0, 0, 0)
        private var ring: [(Float, Float, Float)] = []
        private var accelRing: [Float] = []
        private let window = 120        // ~2 s @ 60 Hz 独立样本
        private let accelLo: Float = 0.70
        private let accelHi: Float = 1.35
        private let gyroStdMax: Float = 8.0   // dps，静止时各轴 std 远小于此

        mutating func update(gx: Float, gy: Float, gz: Float, accelMag: Float) {
            ring.append((gx, gy, gz))
            accelRing.append(accelMag)
            guard ring.count >= window else { return }
            if ring.count > window {
                ring.removeFirst()
                accelRing.removeFirst()
            }
            // 静止 = 加速度全程在 1g 附近
            guard accelRing.allSatisfy({ $0 > accelLo && $0 < accelHi }) else { return }
            // 陀螺各轴 std < 阈值（对恒定大偏移也成立，偏移是均值不是方差）
            for axis in 0..<3 {
                let vals = ring.map { [$0.0, $0.1, $0.2][axis] }
                let mean = vals.reduce(0, +) / Float(vals.count)
                let varr = vals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(vals.count)
                guard varr.squareRoot() < gyroStdMax else { return }
            }
            // 用慢 IIR 跟踪，避免单次噪声抖动
            let alpha: Float = 0.1
            let mx = ring.reduce(0) { $0 + $1.0 } / Float(ring.count)
            let my = ring.reduce(0) { $0 + $1.1 } / Float(ring.count)
            let mz = ring.reduce(0) { $0 + $1.2 } / Float(ring.count)
            offset.0 += alpha * (mx - offset.0)
            offset.1 += alpha * (my - offset.1)
            offset.2 += alpha * (mz - offset.2)
        }
    }

    private var gyroZero: [Side: GyroZeroTracker] = [:]
    private var lastRaw: [Side: IMURawSample] = [:]
    private var lastForwardAt: [Side: TimeInterval] = [:]

    private func forward(_ state: DeviceState, raw: IMURawSample) {
        // 同一 0x30 报告内 3 个 IMU 槽常为同一份数据的复制（实测字节级
        // 相同）。只转发变化的样本；真静止时至少每 30ms 放行一条，
        // 保证 Astris 侧时间戳持续推进。
        let now = Date().timeIntervalSince1970
        if let last = lastRaw[state.side], last == raw,
           let lastAt = lastForwardAt[state.side], now - lastAt < 0.03 {
            return
        }
        lastRaw[state.side] = raw
        lastForwardAt[state.side] = now

        let c = state.calib
        var gx = (Float(raw.gx) - c.gyroOffset.0) * c.gyroScale.0
        var gy = (Float(raw.gy) - c.gyroOffset.1) * c.gyroScale.1
        var gz = (Float(raw.gz) - c.gyroOffset.2) * c.gyroScale.2
        let ax = Float(raw.ax) * c.accelScale.0
        let ay = Float(raw.ay) * c.accelScale.1
        let az = Float(raw.az) * c.accelScale.2

        // 运行时自动校零：静止窗口实测零偏并减掉。
        let accelMag = (ax * ax + ay * ay + az * az).squareRoot()
        var tracker = gyroZero[state.side] ?? GyroZeroTracker()
        tracker.update(gx: gx, gy: gy, gz: gz, accelMag: accelMag)
        gyroZero[state.side] = tracker
        gx -= tracker.offset.0
        gy -= tracker.offset.1
        gz -= tracker.offset.2

        let sample = MotionSample(gx: gx, gy: gy, gz: gz, ax: ax, ay: ay, az: az)
        lastSample[state.side] = sample
        onMotion?(state.side, sample)
    }
}

// MARK: - Per-device state

private final class DeviceState {
    let device: IOHIDDevice
    let side: JoyConHIDService.Side

    var regID: UInt64 = 0
    var packetCounter: UInt8 = 0
    var calib = IMUCalibration.fallback
    var initStarted = false
    var initDone = false
    var initSteps: [JoyConHIDService.InitStep] = []
    var currentStep: JoyConHIDService.InitStep?
    var initRetryCount = 0

    init(device: IOHIDDevice, side: JoyConHIDService.Side) {
        self.device = device
        self.side = side
    }
}

// MARK: - IMU calibration (dekuNukem ⇄ SDL cross-checked)

/// Factory block 0x6020 (24B): accel origin xyz, accel sens xyz,
/// gyro origin xyz, gyro sens xyz — all int16 LE.
/// Accel (G):  `raw * 4.0 / (sens - origin)`
/// Gyro (dps): `(raw - origin) * 936.0 / (sens - origin)`
struct IMUCalibration {
    private var accelOrigin: (Float, Float, Float) = (0, 0, 0)
    private var accelSens: (Float, Float, Float) = (16384, 16384, 16384)
    private var gyroOrigin: (Float, Float, Float) = (0, 0, 0)
    private var gyroSens: (Float, Float, Float) = (13371, 13371, 13371)

    private(set) var accelScale: (Float, Float, Float) = (1 / 4096, 1 / 4096, 1 / 4096)
    private(set) var gyroScale: (Float, Float, Float) = (1 / 14.2842, 1 / 14.2842, 1 / 14.2842)
    private(set) var gyroOffset: (Float, Float, Float) = (0, 0, 0)

    static var fallback: IMUCalibration { IMUCalibration() }

    mutating func applyFactory(_ data: Data) {
        guard data.count >= 24 else { return }
        let candidate = Self.Candidate(
            accelOrigin: triple(data, 0), accelSens: triple(data, 6),
            gyroOrigin: triple(data, 12), gyroSens: triple(data, 18)
        )
        guard Self.isPlausible(candidate) else {
            NSLog("JoyConHIDService: 出厂校准数值不合理，保留默认系数")
            return
        }
        accelOrigin = candidate.accelOrigin
        accelSens = candidate.accelSens
        gyroOrigin = candidate.gyroOrigin
        gyroSens = candidate.gyroSens
        recompute()
    }

    mutating func applyUser(_ data: Data) {
        guard data.count >= 26 else { return }
        let magic = UInt16(data[0]) | (UInt16(data[1]) << 8)
        guard magic == 0xA1B2 else { return }
        let candidate = Self.Candidate(
            accelOrigin: triple(data, 2), accelSens: triple(data, 8),
            gyroOrigin: triple(data, 14), gyroSens: triple(data, 20)
        )
        guard Self.isPlausible(candidate) else {
            NSLog("JoyConHIDService: 用户校准数值不合理，保留当前系数")
            return
        }
        accelOrigin = candidate.accelOrigin
        accelSens = candidate.accelSens
        gyroOrigin = candidate.gyroOrigin
        gyroSens = candidate.gyroSens
        recompute()
    }

    private struct Candidate {
        let accelOrigin: (Float, Float, Float)
        let accelSens: (Float, Float, Float)
        let gyroOrigin: (Float, Float, Float)
        let gyroSens: (Float, Float, Float)
    }

    /// Reject corrupted/misaligned calibration blocks. Valid Joy-Con values
    /// are near accel sens ≈ 16384 and gyro sens ≈ 13371; garbage commonly
    /// yields multi-g acceleration and hundreds of dps while the pad is still.
    private static func isPlausible(_ c: Candidate) -> Bool {
        func valid(_ origin: Float, _ sens: Float, _ lo: Float, _ hi: Float) -> Bool {
            abs(origin) <= 4096 && sens >= lo && sens <= hi
        }
        return valid(c.accelOrigin.0, c.accelSens.0, 8000, 24000)
            && valid(c.accelOrigin.1, c.accelSens.1, 8000, 24000)
            && valid(c.accelOrigin.2, c.accelSens.2, 8000, 24000)
            && valid(c.gyroOrigin.0, c.gyroSens.0, 8000, 20000)
            && valid(c.gyroOrigin.1, c.gyroSens.1, 8000, 20000)
            && valid(c.gyroOrigin.2, c.gyroSens.2, 8000, 20000)
    }

    private mutating func recompute() {
        func scale(_ sens: Float, _ origin: Float, _ mult: Float, _ fallback: Float) -> Float {
            let span = sens - origin
            return abs(span) > 1 ? mult / span : fallback
        }
        accelScale = (
            scale(accelSens.0, accelOrigin.0, 4.0, 1 / 4096),
            scale(accelSens.1, accelOrigin.1, 4.0, 1 / 4096),
            scale(accelSens.2, accelOrigin.2, 4.0, 1 / 4096)
        )
        gyroScale = (
            scale(gyroSens.0, gyroOrigin.0, 936.0, 1 / 14.2842),
            scale(gyroSens.1, gyroOrigin.1, 936.0, 1 / 14.2842),
            scale(gyroSens.2, gyroOrigin.2, 936.0, 1 / 14.2842)
        )
        gyroOffset = gyroOrigin
    }

    private func triple(_ data: Data, _ offset: Int) -> (Float, Float, Float) {
        func v(_ i: Int) -> Float {
            let bits = UInt16(data[offset + i]) | (UInt16(data[offset + i + 1]) << 8)
            return Float(Int16(bitPattern: bits))
        }
        return (v(0), v(2), v(4))
    }
}
