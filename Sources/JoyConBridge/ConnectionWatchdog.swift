import Foundation
import IOBluetooth
import IOKit.hid

/// 假连接看门狗。
///
/// Joy-Con 的已知故障模式：蓝牙 ACL 链路活着（系统显示「已连接」），
/// 但 HID 服务睡死 —— IORegistry 里枚举不到 VID 0x057E 的手柄，
/// JoyConHIDService 无设备可接管，Astris 侧自然收不到体感。
///
/// 检测：周期性对比「IOBluetooth 配对设备的连接状态」与「内核 HID
/// 层的实际枚举结果」。两者背离持续超过阈值即判定假连接。
/// 处置：disconnect() 踢掉死链路，稍后 openConnection() 尝试自动重连；
/// 若手柄深度休眠重连失败，则提示按键唤醒（手柄按键会触发全新握手）。
///
/// 内核 HID 枚举独立于 JoyConHIDService 的 IOHIDManager ——
/// 客户端卡住或被停止都不会蒙蔽看门狗。
final class ConnectionWatchdog {

    static let shared = ConnectionWatchdog()

    /// 日志钩子（BridgeModel 接入菜单日志区）。
    var onLog: ((String) -> Void)?

    /// 总开关（菜单项绑定，持久化由 BridgeModel 负责）。
    var enabled = true

    private let queue = DispatchQueue(label: "joyconbridge.watchdog")
    private var timer: DispatchSourceTimer?
    private var strikes: [String: Int] = [:]
    private var lastKickAt: [String: Date] = [:]

    private let pollInterval: TimeInterval = 5
    /// 连续 N 次轮询背离才动手（约 20 s），避免误伤正常连接握手窗口。
    private let strikesToKick = 4
    /// 同一设备两次踢线的最小间隔，防止反复横跳。
    private let kickCooldown: TimeInterval = 90

    func start() {
        queue.async { [self] in
            guard self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 5, repeating: self.pollInterval)
            t.setEventHandler { [weak self] in self?.poll() }
            t.resume()
            self.timer = t
            NSLog("ConnectionWatchdog: started (poll %.0fs, kick after %d strikes)",
                  self.pollInterval, self.strikesToKick)
        }
    }

    func stop() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
        }
    }

    // MARK: - Poll

    private func poll() {
        guard enabled else { return }
        let hidPIDs = currentJoyConHIDPIDs()
        guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return }

        for dev in paired {
            let name = dev.name ?? ""
            guard name.localizedCaseInsensitiveContains("Joy-Con")
                    || name.localizedCaseInsensitiveContains("Joycon") else { continue }
            let isL = name.contains("(L)")
            let isR = name.contains("(R)")
            guard isL || isR else { continue }
            let pid = isL ? 0x2006 : 0x2007
            let addr = dev.addressString ?? name

            // 蓝牙未连接 ≠ 假连接（可能只是关了/睡了），重置计数跳过。
            guard dev.isConnected() else {
                strikes[addr] = 0
                continue
            }
            // HID 活着：健康，重置计数。
            if hidPIDs.contains(pid) {
                strikes[addr] = 0
                continue
            }

            // 蓝牙在线但 HID 缺席 —— 疑似假连接，累计证据。
            let n = (strikes[addr] ?? 0) + 1
            strikes[addr] = n
            guard n >= strikesToKick else {
                if n == 1 {
                    NSLog("ConnectionWatchdog: %@ 蓝牙在线但 HID 缺席，观察中…", name)
                }
                continue
            }
            strikes[addr] = 0
            if let last = lastKickAt[addr], Date().timeIntervalSince(last) < kickCooldown { continue }
            lastKickAt[addr] = Date()
            kick(dev, name: name)
        }
    }

    private func kick(_ dev: IOBluetoothDevice, name: String) {
        NSLog("ConnectionWatchdog: 假连接确认（%@）— 踢下线", name)
        onLog?("看门狗：\(name) 假连接（蓝牙在线、HID 睡死），踢下线重连中…")
        _ = dev.closeConnection()

        // 尽力自动重连：手柄若只是 HID 卡死（还醒着）会立刻回来；
        // 深度休眠则失败，留给按键唤醒。
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            guard self.enabled else {
                self.onLog?("看门狗：\(name) 已断开，按任意键唤醒重连")
                return
            }
            let result = dev.openConnection()
            if result == kIOReturnSuccess {
                NSLog("ConnectionWatchdog: %@ 自动重连成功", name)
                self.onLog?("看门狗：\(name) 已自动重连")
            } else {
                NSLog("ConnectionWatchdog: %@ 自动重连失败 0x%08x", name, result)
                self.onLog?("看门狗：\(name) 已断开，请按任意键唤醒重连")
            }
        }
    }

    // MARK: - Kernel HID presence (read-only, independent of JoyConHIDService)

    private func currentJoyConHIDPIDs() -> Set<Int> {
        var pids = Set<Int>()
        let matching = IOServiceMatching("IOHIDDevice")
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else {
            return pids
        }
        var entry = IOIteratorNext(iter)
        while entry != 0 {
            let vid = IORegistryEntryCreateCFProperty(
                entry, kIOHIDVendorIDKey as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? NSNumber
            let pid = IORegistryEntryCreateCFProperty(
                entry, kIOHIDProductIDKey as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? NSNumber
            if vid?.intValue == 0x057E, let p = pid?.intValue, p == 0x2006 || p == 0x2007 {
                pids.insert(p)
            }
            IOObjectRelease(entry)
            entry = IOIteratorNext(iter)
        }
        IOObjectRelease(iter)
        return pids
    }
}
