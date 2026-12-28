#!/usr/bin/env python3
from __future__ import annotations
"""
Combined BOOTP/DHCP (UDP 67) + TFTP (UDP 69) + link-local IPv4 keeper
for booting an Apple Open Firmware 3.x iMac G3 / PowerMac over direct Ethernet.
Set IMAC_MAC=xx:xx:xx:xx:xx:xx to restrict replies to a single MAC address (recommended on shared LANs).
"""
import os
import socket
import struct
import subprocess
import sys
import threading
import time

IFACE = os.environ.get("IMAC_IFACE", "en10")
SERVER_IP = os.environ.get("IMAC_SERVER_IP", "169.254.73.1")
CLIENT_IP = os.environ.get("IMAC_CLIENT_IP", "169.254.73.2")
_MAC_ENV = os.environ.get("IMAC_MAC", "").replace(":", "").replace("-", "").strip()
CLIENT_MAC = bytes.fromhex(_MAC_ENV) if _MAC_ENV else None
BOOT_FILE = os.environ.get("IMAC_BOOTFILE", "pmac-boot.elf")
BASE_DIR = os.path.dirname(os.path.abspath(__file__))
TFTP_ROOT = os.environ.get("IMAC_TFTP_ROOT", os.path.join(BASE_DIR, "run", "physical", "tftp"))
LOG_FILE = os.path.join(BASE_DIR, "run", "physical", "netboot.log")


def log(msg: str) -> None:
    line = f"[{time.strftime('%H:%M:%S')}] {msg}"
    print(line, flush=True)
    try:
        with open(LOG_FILE, "a") as f:
            f.write(line + "\n")
    except OSError:
        pass


def keep_en10_ip_alive(stop_evt: threading.Event) -> None:
    had_ip = False
    while not stop_evt.is_set():
        try:
            out = subprocess.check_output(["ifconfig", IFACE], text=True, stderr=subprocess.DEVNULL)
            active = "status: active" in out
            has_ip = SERVER_IP in out
            if active and not has_ip:
                subprocess.run(
                    ["ifconfig", IFACE, "inet", SERVER_IP, "netmask", "255.255.0.0", "alias"],
                    check=False,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                log(f"{IFACE} link active -> pinned {SERVER_IP}/16")
                had_ip = True
            elif not active and had_ip:
                log(f"{IFACE} link went inactive (iMac rebooting)")
                had_ip = False
        except Exception:
            pass
        stop_evt.wait(0.5)


def parse_tftp_rrq(pkt: bytes):
    parts = pkt[2:].split(b"\x00")
    if len(parts) < 2:
        return None, "octet", {}
    filename = parts[0].decode("latin1")
    mode = parts[1].decode("latin1").lower()
    opts = {}
    i = 2
    while i + 1 < len(parts) and parts[i]:
        k = parts[i].decode("latin1").lower()
        v = parts[i + 1].decode("latin1")
        opts[k] = v
        i += 2
    return filename, mode, opts


def handle_tftp_session(client_addr, pkt: bytes, tftp_root: str, bind_ip: str = "0.0.0.0") -> None:
    filename, _mode, opts = parse_tftp_rrq(pkt)
    if not filename:
        return
    clean = filename.lstrip("/\\").replace("\\", "/")
    full = os.path.abspath(os.path.join(tftp_root, clean))
    if not full.startswith(os.path.abspath(tftp_root) + os.sep) or not os.path.isfile(full):
        log(f"TFTP RRQ from {client_addr}: '{filename}' -> NOT FOUND ({full})")
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        err = struct.pack("!HH", 5, 1) + b"File not found\x00"
        s.sendto(err, client_addr)
        s.close()
        return

    data = open(full, "rb").read()
    blksize = 512
    oack_opts = {}
    if "blksize" in opts:
        try:
            blksize = max(8, min(1428, int(opts["blksize"])))
            oack_opts["blksize"] = str(blksize)
        except ValueError:
            pass
    if "tsize" in opts:
        oack_opts["tsize"] = str(len(data))

    log(f"TFTP RRQ from {client_addr}: '{filename}' -> {len(data)} bytes (blksize={blksize}, oack={bool(oack_opts)})")
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((bind_ip, 0))
    s.settimeout(1.5)
    try:
        if oack_opts:
            oack = bytearray(struct.pack("!H", 6))
            for k, v in oack_opts.items():
                oack.extend(k.encode("ascii") + b"\x00" + v.encode("ascii") + b"\x00")
            for _ in range(5):
                s.sendto(bytes(oack), client_addr)
                try:
                    ack, addr = s.recvfrom(512)
                    if addr == client_addr and len(ack) >= 4:
                        op, blk = struct.unpack("!HH", ack[:4])
                        if op == 4 and blk == 0:
                            break
                        if op == 5:
                            return
                except socket.timeout:
                    continue
            else:
                log(f"TFTP OACK timeout for {filename}")
                return

        total_blocks = (len(data) // blksize) + 1
        for seq in range(1, total_blocks + 1):
            offset = (seq - 1) * blksize
            chunk = data[offset : offset + blksize]
            wire_blk = seq & 0xFFFF
            dpkt = struct.pack("!HH", 3, wire_blk) + chunk
            for _ in range(8):
                s.sendto(dpkt, client_addr)
                try:
                    ack, addr = s.recvfrom(512)
                    if addr == client_addr and len(ack) >= 4:
                        op, ablk = struct.unpack("!HH", ack[:4])
                        if op == 4 and ablk == wire_blk:
                            break
                        if op == 5:
                            return
                except socket.timeout:
                    continue
            else:
                log(f"TFTP block {seq}/{total_blocks} timeout for {filename}")
                return
        log(f"TFTP DONE: '{filename}' ({len(data)} bytes sent to {client_addr[0]})")
    finally:
        s.close()


def run_tftp_server(port: int, tftp_root: str, stop_evt: threading.Event, ready_evt=None) -> None:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("0.0.0.0", port))
    s.settimeout(0.5)
    log(f"TFTP server listening on 0.0.0.0:{port} (root={tftp_root})")
    if ready_evt:
        ready_evt.set()
    try:
        while not stop_evt.is_set():
            try:
                pkt, addr = s.recvfrom(2048)
            except socket.timeout:
                continue
            if len(pkt) >= 4 and struct.unpack("!H", pkt[:2])[0] == 1:
                threading.Thread(target=handle_tftp_session, args=(addr, pkt, tftp_root), daemon=True).start()
    finally:
        s.close()


def build_bootp_reply(req: bytes) -> bytes | None:
    if len(req) < 236 or req[0] != 1:
        return None
    chaddr = req[28:34]
    if CLIENT_MAC is not None and chaddr != CLIENT_MAC:
        return None
    xid = req[4:8]
    flags = req[10:12]
    is_dhcp = False
    dhcp_msg_type = 0
    if len(req) >= 240 and req[236:240] == b"\x63\x82\x53\x63":
        i = 240
        while i < len(req):
            opt = req[i]
            if opt == 255:
                break
            if opt == 0:
                i += 1
                continue
            if i + 1 >= len(req):
                break
            olen = req[i + 1]
            oval = req[i + 2 : i + 2 + olen]
            if opt == 53 and olen >= 1:
                is_dhcp = True
                dhcp_msg_type = oval[0]
            i += 2 + olen

    rep = bytearray(300)
    rep[0] = 2  # BOOTREPLY
    rep[1] = 1  # Ethernet
    rep[2] = 6  # HLEN
    rep[4:8] = xid
    rep[10:12] = flags
    rep[16:20] = socket.inet_aton(CLIENT_IP)  # yiaddr
    rep[20:24] = socket.inet_aton(SERVER_IP)  # siaddr
    rep[28:34] = chaddr
    sname = b"imac-host"
    rep[44 : 44 + len(sname)] = sname
    bfile = BOOT_FILE.encode("ascii")
    rep[108 : 108 + len(bfile)] = bfile
    rep[236:240] = b"\x63\x82\x53\x63"  # magic cookie

    opts = bytearray()
    if is_dhcp:
        reply_type = 2 if dhcp_msg_type == 1 else 5  # OFFER for DISCOVER, ACK for REQUEST
        opts.extend(bytes([53, 1, reply_type]))
        opts.extend(bytes([54, 4]) + socket.inet_aton(SERVER_IP))
        opts.extend(bytes([51, 4]) + struct.pack("!I", 3600))
    opts.extend(bytes([1, 4]) + socket.inet_aton("255.255.0.0"))  # subnet mask
    opts.extend(bytes([66, len(SERVER_IP)]) + SERVER_IP.encode("ascii"))
    opts.extend(bytes([67, len(bfile)]) + bfile)
    opts.append(255)
    rep[240 : 240 + len(opts)] = opts
    return bytes(rep[: max(300, 240 + len(opts))])


def run_bootp_server(port: int, reply_port: int, stop_evt: threading.Event, ready_evt=None) -> None:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    s.bind(("0.0.0.0", port))
    s.settimeout(0.5)
    mac_desc = ":".join(f"{b:02x}" for b in CLIENT_MAC) if CLIENT_MAC else "any"
    log(f"BOOTP/DHCP server listening on 0.0.0.0:{port} (MAC filter={mac_desc} -> {CLIENT_IP})")
    if ready_evt:
        ready_evt.set()
    try:
        while not stop_evt.is_set():
            try:
                req, addr = s.recvfrom(1500)
            except socket.timeout:
                continue
            rep = build_bootp_reply(req)
            if not rep:
                continue
            log(f"BOOTP/DHCP request from iMac ({addr}) -> assigning {CLIENT_IP}, server={SERVER_IP}, file={BOOT_FILE}")
            tx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            tx.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            tx.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            try:
                if sys.platform == "darwin" and port == 67:
                    ifidx = socket.if_nametoindex(IFACE)
                    tx.setsockopt(socket.IPPROTO_IP, 25, struct.pack("I", ifidx))  # IP_BOUND_IF
            except OSError:
                pass
            ports = {reply_port}
            if addr[1]:
                ports.add(addr[1])  # Apple OF 3.x uses source port 1234!
            dst_ip = "255.255.255.255" if (port == 67 and addr[0] == "0.0.0.0") else (CLIENT_IP if addr[0] == "0.0.0.0" else addr[0])
            for dport in sorted(ports):
                try:
                    tx.sendto(rep, (dst_ip, dport))
                except OSError as e:
                    log(f"BOOTP send error to {(dst_ip, dport)}: {e}")
            tx.close()
    finally:
        s.close()


def self_test() -> None:
    import tempfile

    stop = threading.Event()
    r1, r2 = threading.Event(), threading.Event()
    with tempfile.TemporaryDirectory() as td:
        payload = os.urandom(3000)
        with open(os.path.join(td, "grub.elf"), "wb") as f:
            f.write(payload)
        t1 = threading.Thread(target=run_tftp_server, args=(19069, td, stop, r1), daemon=True)
        t2 = threading.Thread(target=run_bootp_server, args=(19067, 19068, stop, r2), daemon=True)
        t1.start()
        t2.start()
        r1.wait(2)
        r2.wait(2)

        # 1. Test plain RFC 1350 TFTP
        c = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        c.settimeout(2)
        c.sendto(b"\x00\x01\\grub.elf\x00octet\x00", ("127.0.0.1", 19069))
        got = bytearray()
        blk = 1
        while True:
            pkt, saddr = c.recvfrom(2048)
            op, bnum = struct.unpack("!HH", pkt[:4])
            assert op == 3 and bnum == blk
            chunk = pkt[4:]
            got.extend(chunk)
            c.sendto(struct.pack("!HH", 4, bnum), saddr)
            if len(chunk) < 512:
                break
            blk += 1
        assert bytes(got) == payload
        c.close()

        # 2. Test RFC 2347 OACK TFTP (blksize=1024, tsize=0)
        c = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        c.settimeout(2)
        c.sendto(b"\x00\x01/grub.elf\x00octet\x00blksize\x001024\x00tsize\x000\x00", ("127.0.0.1", 19069))
        pkt, saddr = c.recvfrom(2048)
        assert struct.unpack("!H", pkt[:2])[0] == 6 and b"3000" in pkt
        c.sendto(struct.pack("!HH", 4, 0), saddr)
        got = bytearray()
        blk = 1
        while True:
            pkt, saddr = c.recvfrom(2048)
            op, bnum = struct.unpack("!HH", pkt[:4])
            assert op == 3 and bnum == blk
            chunk = pkt[4:]
            got.extend(chunk)
            c.sendto(struct.pack("!HH", 4, bnum), saddr)
            if len(chunk) < 1024:
                break
            blk += 1
        assert bytes(got) == payload
        c.close()

        # 3. Test BOOTP reply
        req = bytearray(300)
        req[0], req[1], req[2] = 1, 1, 6
        req[4:8] = b"\x12\x34\x56\x78"
        req[28:34] = CLIENT_MAC or b"\x00\x30\x65\x11\x22\x33"
        rep = build_bootp_reply(bytes(req))
        assert rep is not None and rep[0] == 2
        assert rep[16:20] == socket.inet_aton(CLIENT_IP)
        assert rep[20:24] == socket.inet_aton(SERVER_IP)
        assert BOOT_FILE.encode("ascii") in rep[108:136]
        stop.set()
    print("SELF_TEST_OK")


def main() -> None:
    if "--self-test" in sys.argv:
        self_test()
        return
    if os.geteuid() != 0:
        print("ERROR: Run with sudo so UDP ports 67 & 69 and en10 IP alias can bind.", file=sys.stderr)
        sys.exit(1)

    stop = threading.Event()
    threading.Thread(target=keep_en10_ip_alive, args=(stop,), daemon=True).start()
    threading.Thread(target=run_bootp_server, args=(67, 68, stop), daemon=True).start()
    log("Ready! On the iMac Open Firmware '0 >' prompt, run:")
    log(f"  setenv boot-device enet:{SERVER_IP},{BOOT_FILE},{CLIENT_IP}")
    log("  reset-all")
    try:
        run_tftp_server(69, TFTP_ROOT, stop)
    except KeyboardInterrupt:
        stop.set()


if __name__ == "__main__":
    main()
