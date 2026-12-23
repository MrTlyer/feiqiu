#!/usr/bin/env python3
"""FeiQ / IPMSG protocol probe — no broadcast needed.

Validates the three assumptions the iOS client rests on, from any
Python 3 machine (Windows/macOS/Linux), before writing Swift:

  1. Unicast BR_ENTRY to a FeiQ host gets a unicast ANSENTRY back
     (this is what replaces broadcast discovery on iOS).
  2. A GBK-encoded SENDMSG shows up correctly in Windows FeiQ,
     and its RECVMSG receipt comes back.
  3. Messages FeiQ sends to this probe decode correctly
     (GB18030, or UTF-8 when UTF8OPT is set).

Usage:
  python feiq_probe.py discover 192.168.1.10
  python feiq_probe.py scan 192.168.1.0/24
  python feiq_probe.py send 192.168.1.10 "你好，这是探针测试"
  python feiq_probe.py listen            # Ctrl+C to stop

Notes:
  - Binds UDP 2425 by default (FeiQ replies to the sender's port,
    so a non-2425 source port also works: --port 2426).
  - If FeiQ is running on the same machine it already owns 2425;
    use --port 2426 then. The peer will still reply to that port.
  - Windows Firewall may block inbound UDP; allow Python when asked.
"""
import argparse
import ipaddress
import socket
import sys
import time

BR_ENTRY, BR_EXIT, ANSENTRY = 0x01, 0x02, 0x03
SENDMSG, RECVMSG = 0x20, 0x21
SENDCHECKOPT = 0x00000100
FILEATTACHOPT = 0x00200000
UTF8OPT = 0x00800000

_packet_no = int(time.time()) % 100000


def next_no():
    global _packet_no
    _packet_no += 1
    return _packet_no


def presence_extra(name, group=""):
    """BR_ENTRY/ANSENTRY extra: nickname\\0group\\0 (GBK, both NULs).

    Parsers match (.*?)\\0(.*?)\\0; a missing trailing NUL after an
    empty group can make FeiQiu drop the packet entirely.
    """
    return name.encode("gbk", "replace") + b"\x00" + group.encode("gbk", "replace") + b"\x00"


def build(command, extra=b"", user="feiq-probe", host="probe"):
    if isinstance(extra, str):
        extra = extra.encode("gbk", "replace")
    head = f"1:{next_no()}:{user}:{host}:{command}:".encode("ascii")
    return head + extra


def parse(data):
    """Return dict or None. Command field is decimal in IPMSG."""
    parts = data.split(b":", 5)
    if len(parts) < 6:
        return None
    try:
        command = int(parts[4].decode("ascii"))
    except ValueError:
        return None
    extra = parts[5]
    if command & UTF8OPT:
        text = extra.split(b"\x00")[0].decode("utf-8", "replace")
    else:
        text = extra.split(b"\x00")[0].decode("gb18030", "replace")
    return {
        "packet_no": parts[1].decode("ascii", "replace"),
        "user": parts[2].decode("gb18030", "replace"),
        "host": parts[3].decode("gb18030", "replace"),
        "command": command,
        "mode": command & 0xFF,
        "extra": extra,
        "text": text,
    }


def encode_message(text):
    """GBK first (Windows FeiQ ANSI convention); UTF-8+UTF8OPT if needed."""
    try:
        return text.encode("gbk"), 0
    except UnicodeEncodeError:
        return text.encode("utf-8"), UTF8OPT


def open_socket(port):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("", port))
    return s


def cmd_discover(args, targets):
    s = open_socket(args.port)
    s.settimeout(0.3)
    for ip in targets:
        # Individual entry: plain BR_ENTRY sent unicast, no broadcast.
        s.sendto(build(BR_ENTRY, presence_extra(args.name)), (ip, 2425))
    found, deadline = {}, time.time() + args.wait
    while time.time() < deadline:
        try:
            data, addr = s.recvfrom(8192)
        except socket.timeout:
            continue
        p = parse(data)
        if p and p["mode"] == ANSENTRY:
            found[addr[0]] = p
    if not found:
        print("没有收到 ANSENTRY 回复。检查：飞秋是否在运行、IP 是否正确、"
              "Windows 防火墙是否放行 UDP 2425、两端是否同一网段/TS 互通。")
        return 1
    for ip, p in sorted(found.items()):
        print(f"{ip}\t昵称={p['text'] or p['user']}\t用户={p['user']}\t主机={p['host']}")
    print(f"共发现 {len(found)} 个飞秋联系人，单播发现成立。")
    return 0


def cmd_send(args):
    s = open_socket(args.port)
    s.settimeout(args.wait)
    body, opt = encode_message(args.text)
    pkt = build(SENDMSG | SENDCHECKOPT | opt, body)
    packet_no = pkt.split(b":")[1].decode()
    s.sendto(pkt, (args.ip, 2425))
    print(f"已发送（包号 {packet_no}，{'UTF-8' if opt else 'GBK'}），等送达确认…")
    deadline = time.time() + args.wait
    while time.time() < deadline:
        try:
            data, addr = s.recvfrom(8192)
        except socket.timeout:
            break
        p = parse(data)
        if p and p["mode"] == RECVMSG and p["text"].strip() == packet_no:
            print(f"收到 RECVMSG，{addr[0]} 已确认送达。")
            return 0
        if p:
            print(f"收到其他包 mode=0x{p['mode']:02x} text={p['text']!r}")
    print("未收到送达确认。消息可能已显示在对方飞秋里（对方关了确认），"
          "或被防火墙拦了。去对方屏幕上看一眼最准。")
    return 1


def cmd_listen(args):
    s = open_socket(args.port)
    print(f"监听 UDP {args.port}，在飞秋里给本机 IP 发消息试试，Ctrl+C 退出。")
    try:
        while True:
            data, addr = s.recvfrom(8192)
            p = parse(data)
            if not p:
                print(addr, "无法解析:", data[:80])
                continue
            print(f"{addr[0]} mode=0x{p['mode']:02x} user={p['user']} "
                  f"host={p['host']} text={p['text']!r}")
            if p["mode"] in (BR_ENTRY, 0):  # FeiQiu diagnosis probes with NOOPERATION too
                s.sendto(build(ANSENTRY, presence_extra(args.name)), addr)
            elif p["mode"] == SENDMSG and (p["command"] & SENDCHECKOPT):
                s.sendto(build(RECVMSG, p["packet_no"]), addr)
    except KeyboardInterrupt:
        return 0


def main():
    ap = argparse.ArgumentParser(description="飞秋/IPMSG 协议探针")
    ap.add_argument("--port", type=int, default=2425,
                    help="本机 UDP 端口（本机飞秋占用 2425 时用 2426）")
    ap.add_argument("--name", default="探针", help="显示昵称")
    sub = ap.add_subparsers(dest="cmd", required=True)
    d = sub.add_parser("discover"); d.add_argument("ip")
    d.add_argument("--wait", type=float, default=3)
    sc = sub.add_parser("scan"); sc.add_argument("cidr")
    sc.add_argument("--wait", type=float, default=4)
    se = sub.add_parser("send"); se.add_argument("ip"); se.add_argument("text")
    se.add_argument("--wait", type=float, default=5)
    sub.add_parser("listen")
    args = ap.parse_args()
    if args.cmd == "discover":
        return cmd_discover(args, [args.ip])
    if args.cmd == "scan":
        net = ipaddress.ip_network(args.cidr, strict=False)
        if net.num_addresses > 1024:
            print("网段太大，最多扫 /22。"); return 2
        return cmd_discover(args, [str(ip) for ip in net.hosts()])
    if args.cmd == "send":
        return cmd_send(args)
    return cmd_listen(args)


if __name__ == "__main__":
    sys.exit(main())
