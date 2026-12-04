import Foundation

/// Cemuhook DSU (UDP) motion server.
///
/// Wire format verified against three independent sources:
/// - v1993/cemuhook-protocol reference (header + byte layouts)
/// - kozec/sc-controller `cemuhook_server.c` (packed structs, CRC handling)
/// - kmicki/SteamDeckGyroDSU (battle-tested with yuzu-family clients)
///
/// Header (16B): "DSUS"(server→client)/"DSUC"(client→server), u16 version
/// (1001), u16 packetSize (= 4 + payload), u32 crc32 (zlib, field zeroed),
/// u32 senderId. Then u32 messageType, then payload.
///
/// Serves 4 slots. Slot 0 = Joy-Con L, slot 1 = Joy-Con R by default.
final class DsuServer {

    enum Message {
        static let version: UInt32 = 0x100000
        static let portInfo: UInt32 = 0x100001
        static let padData: UInt32 = 0x100002
    }

    /// Per-slot pad state mirrored into DSU packets.
    struct PadState {
        var connected = false
        /// (buttons1, buttons2, ps, touch) — DSU bit layout, computed upstream.
        var buttons: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
        /// LX, LY, RX, RY in 0...255 (128 neutral, Y up-positive).
        var sticks: (UInt8, UInt8, UInt8, UInt8) = (128, 128, 128, 128)
        var battery: UInt8 = 0x05
        var motion: (Float, Float, Float, Float, Float, Float) = (0, 0, 0, 0, 0, 0)
        var motionTimestampUs: UInt64 = 0
    }

    private struct Client {
        var wantedSlots: Set<UInt8>  // empty = all slots
        var lastSeen: TimeInterval
        var packetNumber: UInt32
    }

    // MARK: - Config / state

    private(set) var isRunning = false
    private(set) var port: UInt16 = 26760
    /// Stable pseudo-MAC per slot (locally administered).
    private func mac(for slot: UInt8) -> [UInt8] { [0x05, 0x0C, 0x0C, 0x00, 0x00, slot & 0xFF] }

    private var pads: [UInt8: PadState] = [0: PadState(), 1: PadState(), 2: PadState(), 3: PadState()]
    private var clients: [Peer: Client] = [:]
    private let queue = DispatchQueue(label: "joyconbridge.dsu")
    private let serverId = UInt32.random(in: 1...UInt32.max)
    private let clientTimeout: TimeInterval = 5.0

    /// Stats for the UI.
    var onClientListChange: ((Int) -> Void)?
    var onLog: ((String) -> Void)?

    // MARK: - Lifecycle

    /// Raw BSD UDP socket: simple, reliable for a many-client reply protocol.
    func start(port: UInt16) {
        queue.async { [self] in
            guard !self.isRunning else { return }
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { self.onLog?("socket() failed"); return }
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            #if os(macOS)
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
            #endif
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = INADDR_ANY
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else {
                self.onLog?("bind(:\(port)) failed: \(errno)")
                close(fd)
                return
            }
            self.bsdFD = fd
            self.port = port
            self.isRunning = true
            self.onLog?("DSU 服务器已启动 :\(port)")

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.queue)
            source.setEventHandler { [weak self] in self?.receiveOnce(fd: fd) }
            source.resume()
            self.readSource = source

            // Periodic client GC.
            self.gcTimer = DispatchSource.makeTimerSource(queue: self.queue)
            self.gcTimer?.schedule(deadline: .now() + 1, repeating: 1)
            self.gcTimer?.setEventHandler { [weak self] in self?.dropStaleClients() }
            self.gcTimer?.resume()
        }
    }

    func stop() {
        queue.async {
            self.readSource?.cancel()
            self.readSource = nil
            self.gcTimer?.cancel()
            self.gcTimer = nil
            if let fd = self.bsdFD { close(fd) }
            self.bsdFD = nil
            self.clients.removeAll()
            self.isRunning = false
            self.onClientListChange?(0)
            self.onLog?("DSU 服务器已停止")
        }
    }

    // MARK: - Pad state input (from JoyConHIDService)

    func updatePad(slot: UInt8, connected: Bool) {
        queue.async {
            var pad = self.pads[slot] ?? PadState()
            pad.connected = connected
            self.pads[slot] = pad
            self.broadcastPortInfo(slot: slot)
        }
    }

    func submitMotion(slot: UInt8, gx: Float, gy: Float, gz: Float, ax: Float, ay: Float, az: Float) {
        queue.async {
            guard var pad = self.pads[slot], pad.connected else { return }
            pad.motion = (ax, ay, az, gx, gy, gz) // x,y,z,pitch,yaw,roll
            pad.motionTimestampUs = Self.nowMicroseconds()
            self.pads[slot] = pad
            self.broadcastPadData(slot: slot)
        }
    }

    func submitInput(slot: UInt8, buttons1: UInt8, buttons2: UInt8, ps: UInt8, touch: UInt8,
                     lx: UInt8, ly: UInt8, rx: UInt8, ry: UInt8, battery: UInt8) {
        queue.async {
            guard var pad = self.pads[slot], pad.connected else { return }
            let changed = pad.buttons != (buttons1, buttons2, ps, touch)
                || pad.sticks != (lx, ly, rx, ry)
                || pad.battery != battery
            pad.buttons = (buttons1, buttons2, ps, touch)
            pad.sticks = (lx, ly, rx, ry)
            pad.battery = battery
            self.pads[slot] = pad
            // Motion packets (180 Hz) carry input anyway; only push on change
            // so idle input does not flood the channel.
            if changed { self.broadcastPadData(slot: slot) }
        }
    }

    // MARK: - UDP receive / parse (BSD socket path)

    private var bsdFD: Int32?
    private var readSource: DispatchSourceRead?
    private var gcTimer: DispatchSourceTimer?

    private struct Peer: Hashable {
        var addr: sockaddr_in
        func hash(into hasher: inout Hasher) { hasher.combine(addr.sin_addr.s_addr); hasher.combine(addr.sin_port) }
        static func == (l: Peer, r: Peer) -> Bool {
            l.addr.sin_addr.s_addr == r.addr.sin_addr.s_addr && l.addr.sin_port == r.addr.sin_port
        }
    }

    private func receiveOnce(fd: Int32) {
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var buffer = [UInt8](repeating: 0, count: 2048)
        let n = withUnsafeMutablePointer(to: &storage) { storagePtr -> Int in
            storagePtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                recvfrom(fd, &buffer, buffer.count, 0, saPtr, &len)
            }
        }
        guard n > 0 else { return }
        let peer = withUnsafePointer(to: &storage) { p -> Peer in
            p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { Peer(addr: $0.pointee) }
        }
        handle(Data(buffer[0..<n]), peer: peer, fd: fd)
    }

    private func handle(_ data: Data, peer: Peer, fd: Int32) {
        guard data.count >= 20 else { return }
        let bytes = [UInt8](data)
        guard bytes[0] == 0x44, bytes[1] == 0x53, bytes[2] == 0x55, bytes[3] == 0x43 else {
            return // magic "DSUC" (client→server) only
        }
        let version = readU16(bytes, 4)
        guard version <= 1001 else { return }
        let packetSize = Int(readU16(bytes, 6))
        guard data.count >= 16 + packetSize, packetSize >= 4 else { return }
        // CRC check is advisory: some clients send 0. Verify only when non-zero.
        let crcField = readU32(bytes, 8)
        if crcField != 0 {
            var copy = bytes
            copy[8] = 0; copy[9] = 0; copy[10] = 0; copy[11] = 0
            let crc = Crc32.hash(Data(copy[0..<data.count]))
            if crc != crcField { return }
        }
        let msgType = readU32(bytes, 16)
        let payload = Data(bytes[20..<min(data.count, 16 + packetSize)])

        switch msgType {
        case Message.version:
            sendVersion(peer: peer, fd: fd)

        case Message.portInfo:
            guard payload.count >= 4 else { return }
            let count = Int(Int32(bitPattern: readU32([UInt8](payload), 0)))
            guard count > 0, count <= 4 else { return }
            for i in 0..<count {
                guard payload.count >= 4 + i + 1 else { break }
                sendPortInfo(slot: payload[4 + i], peer: peer, fd: fd)
            }

        case Message.padData:
            guard payload.count >= 2 else { return }
            let flags = payload[0]
            let wanted: Set<UInt8>
            if flags & 0x01 != 0 {
                wanted = [payload[1] & 0x03]
            } else if flags & 0x02 != 0, payload.count >= 8 {
                // MAC-based: match against our fixed MACs.
                var set: Set<UInt8> = []
                for slot in UInt8(0)..<4 where Array(payload[2..<8]) == mac(for: slot) {
                    set.insert(slot)
                }
                wanted = set
            } else {
                wanted = [0, 1, 2, 3]
            }
            register(peer: peer, slots: wanted)

        default:
            break
        }
    }

    // MARK: - Client bookkeeping

    private func register(peer: Peer, slots: Set<UInt8>) {
        let now = Date().timeIntervalSince1970
        if var client = clients[peer] {
            client.lastSeen = now
            client.wantedSlots.formUnion(slots)
            clients[peer] = client
        } else {
            clients[peer] = Client(wantedSlots: slots, lastSeen: now,
                                   packetNumber: UInt32.random(in: 0...UInt32.max))
            onLog?("客户端订阅 slot \(slots.sorted().map(String.init).joined(separator: ","))")
            onClientListChange?(clients.count)
        }
    }

    private func dropStaleClients() {
        let now = Date().timeIntervalSince1970
        let stale = clients.filter { now - $0.value.lastSeen > clientTimeout }
        for key in stale.keys { clients.removeValue(forKey: key) }
        if !stale.isEmpty {
            onLog?("移除 \(stale.count) 个超时客户端")
            onClientListChange?(clients.count)
        }
    }

    // MARK: - Outgoing packets

    private func send(_ packet: Data, to peer: Peer, fd: Int32) {
        var addr = peer.addr
        _ = packet.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, raw.baseAddress, packet.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// Builds "DSUS" packet: header + msgType + payload, with CRC32 filled in.
    private func build(msgType: UInt32, payload: Data) -> Data {
        var packet = Data()
        packet.append(contentsOf: [0x44, 0x53, 0x55, 0x53]) // "DSUS"
        appendU16(&packet, 1001)                     // protocol version
        appendU16(&packet, UInt16(4 + payload.count)) // packetSize = msgType + payload
        appendU32(&packet, 0)                        // CRC placeholder
        appendU32(&packet, serverId)
        appendU32(&packet, msgType)
        packet.append(payload)
        // CRC32 over the whole packet with the CRC field zeroed.
        let crc = Crc32.hash(packet)
        packet.replaceSubrange(8..<12, with: withUnsafeBytes(of: crc.littleEndian) { Data($0) })
        return packet
    }

    private func sendVersion(peer: Peer, fd: Int32) {
        var payload = Data()
        appendU16(&payload, 1001) // max version
        appendU16(&payload, 0)    // min version
        send(build(msgType: Message.version, payload: payload), to: peer, fd: fd)
    }

    private func sendPortInfo(slot: UInt8, peer: Peer, fd: Int32, active: UInt8 = 0) {
        send(build(msgType: Message.portInfo, payload: portInfoBody(slot: slot, active: active)),
             to: peer, fd: fd)
    }

    private func broadcastPortInfo(slot: UInt8) {
        guard let fd = bsdFD else { return }
        for (peer, client) in clients where client.wantedSlots.contains(slot) || client.wantedSlots.isEmpty {
            sendPortInfo(slot: slot, peer: peer, fd: fd)
        }
    }

    /// 12B shared beginning (v1993 / sc-controller PortInfo).
    private func portInfoBody(slot: UInt8, active: UInt8) -> Data {
        let pad = pads[slot] ?? PadState()
        var body = Data()
        body.append(slot)
        body.append(pad.connected ? 2 : 0)   // state: 2 = connected
        body.append(pad.connected ? 2 : 0)   // model: 2 = full gyro
        body.append(pad.connected ? 2 : 0)   // connection: 2 = bluetooth
        body.append(contentsOf: mac(for: slot))
        body.append(pad.connected ? pad.battery : 0)
        body.append(active)                  // active / "is connected" byte
        return body
    }

    private func broadcastPadData(slot: UInt8) {
        guard let fd = bsdFD else { return }
        let pad = pads[slot] ?? PadState()
        guard pad.connected else { return }
        for (peer, var client) in clients
        where client.wantedSlots.contains(slot) || client.wantedSlots.isEmpty {
            var body = portInfoBody(slot: slot, active: 1) // 12B
            appendU32(&body, client.packetNumber)
            client.packetNumber &+= 1
            body.append(pad.buttons.0) // buttons1
            body.append(pad.buttons.1) // buttons2
            body.append(pad.buttons.2) // ps
            body.append(pad.buttons.3) // touch
            body.append(pad.sticks.0)  // LX
            body.append(pad.sticks.1)  // LY
            body.append(pad.sticks.2)  // RX
            body.append(pad.sticks.3)  // RY
            body.append(contentsOf: [UInt8](repeating: 0, count: 12)) // analog buttons
            body.append(contentsOf: [UInt8](repeating: 0, count: 12)) // 2 × touch points (6B each)
            appendU64(&body, pad.motionTimestampUs)
            appendF32(&body, pad.motion.0) // accel x (g)
            appendF32(&body, pad.motion.1) // accel y
            appendF32(&body, pad.motion.2) // accel z
            appendF32(&body, pad.motion.3) // gyro pitch (deg/s)
            appendF32(&body, pad.motion.4) // gyro yaw
            appendF32(&body, pad.motion.5) // gyro roll
            send(build(msgType: Message.padData, payload: body), to: peer, fd: fd)
            clients[peer] = client
        }
    }

    // MARK: - Little-endian helpers

    private func appendU16(_ data: inout Data, _ v: UInt16) {
        data.append(UInt8(v & 0xFF)); data.append(UInt8(v >> 8))
    }
    private func appendU32(_ data: inout Data, _ v: UInt32) {
        data.append(UInt8(v & 0xFF)); data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF)); data.append(UInt8((v >> 24) & 0xFF))
    }
    private func appendU64(_ data: inout Data, _ v: UInt64) {
        for i in 0..<8 { data.append(UInt8((v >> (8 * i)) & 0xFF)) }
    }
    private func appendF32(_ data: inout Data, _ v: Float) {
        var le = v.bitPattern.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    private func readU16(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }
    private func readU32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }

    private static func nowMicroseconds() -> UInt64 {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let t = mach_absolute_time()
        return t * UInt64(info.numer) / UInt64(info.denom) / 1000
    }
}
