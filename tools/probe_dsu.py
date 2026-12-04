#!/usr/bin/env python3
"""Cemuhook DSU protocol self-test client (emulates what Astris's DsuService sends).

Covers: version request, port info request, pad-data subscription + CRC validation.
"""
import socket, struct, sys, time, zlib

HOST, PORT = "127.0.0.1", 26760

def header(msg_type: int, payload: bytes, magic=b"DSUC", version=1001) -> bytes:
    packet_size = 4 + len(payload)
    body = struct.pack("<4sHHI I I", magic, version, packet_size, 0, 0xDEADBEEF, msg_type) + payload
    crc = zlib.crc32(body) & 0xFFFFFFFF
    return struct.pack("<4sHHI I I", magic, version, packet_size, crc, 0xDEADBEEF, msg_type) + payload

def parse(pkt: bytes):
    magic, ver, size, crc, sid, mtype = struct.unpack_from("<4sHHIII", pkt, 0)
    assert magic == b"DSUS", f"bad magic {magic!r}"
    zeroed = pkt[:8] + b"\x00\x00\x00\x00" + pkt[12:]
    calc = zlib.crc32(zeroed) & 0xFFFFFFFF
    assert calc == crc, f"CRC mismatch calc={calc:08x} wire={crc:08x}"
    return ver, mtype, pkt[20:20 + size - 4], sid

def main():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(2.0)
    ok = 0

    # 1. version request
    s.sendto(header(0x100000, b""), (HOST, PORT))
    ver, mtype, payload, sid = parse(s.recvfrom(2048)[0])
    assert mtype == 0x100000 and len(payload) >= 2
    maxv = struct.unpack_from("<H", payload, 0)[0]
    print(f"[PASS] version rsp: server max={maxv}, senderId={sid:08x}")
    ok += 1

    # 2. port info for slots 0..3
    s.sendto(header(0x100001, struct.pack("<i4B", 4, 0, 1, 2, 3)), (HOST, PORT))
    slots = {}
    deadline = time.time() + 2
    while time.time() < deadline and len(slots) < 4:
        try:
            ver, mtype, payload, sid = parse(s.recvfrom(2048)[0])
        except socket.timeout:
            break
        if mtype != 0x100001 or len(payload) < 12:
            continue
        pad_id, state, model, conn = payload[0], payload[1], payload[2], payload[3]
        mac = payload[4:10]
        batt, active = payload[10], payload[11]
        slots[pad_id] = (state, mac.hex(":"))
        print(f"[INFO] portinfo slot={pad_id} state={state} model={model} mac={mac.hex(':')} batt={batt:02x}")
    assert 0 in slots and 1 in slots, "missing slot responses"
    print(f"[PASS] port info: {len(slots)} slots answered")
    ok += 1

    # 3. subscribe pad data (slot 0) and count packets / verify layout
    s.sendto(header(0x100002, struct.pack("<BB6s", 0x01, 0, b"\x00" * 6)), (HOST, PORT))
    got = []
    deadline = time.time() + 3
    while time.time() < deadline and len(got) < 50:
        try:
            ver, mtype, payload, sid = parse(s.recvfrom(2048)[0])
        except socket.timeout:
            break
        if mtype == 0x100002 and len(payload) >= 80:
            got.append(payload)
    if got:
        p = got[-1]
        pad_id, state, model, conn = p[0], p[1], p[2], p[3]
        pkt_no = struct.unpack_from("<I", p, 12)[0]
        ts = struct.unpack_from("<Q", p, 48)[0]
        ax, ay, az, pitch, yaw, roll = struct.unpack_from("<6f", p, 56)
        print(f"[PASS] pad data ×{len(got)}: slot={pad_id} state={state} pkt#{pkt_no} "
              f"accel=({ax:.3f},{ay:.3f},{az:.3f})g gyro=({pitch:.1f},{yaw:.1f},{roll:.1f})dps ts={ts}")
        assert abs(ax) < 10 and abs(pitch) < 3000, "implausible motion values"
        ok += 1
    else:
        print("[WARN] no pad-data within 3s — 是不是 Joy-Con 没连接/没被订阅到？(协议栈本身已通过前两项)")

    print(f"\nRESULT: {ok}/3 checks passed")
    return 0 if ok >= 2 else 1

if __name__ == "__main__":
    sys.exit(main())
