#!/usr/bin/env python3
"""Test client for the Mono Bridge relay. stdlib only.

  testclient.py --host H --port P --group CODE --name Ana send "texto"
  testclient.py --host H --port P --group CODE --name Ana listen
"""
import argparse
import socket
import struct
import sys
import time


def field(s):
    b = s.encode("utf-8")
    return bytes([len(b)]) + b


def register_packet(group, uid, name):
    return bytes([0x4D, 1, 0x20, 0]) + field(group) + field(uid) + field(name)


def relay_packet(origin, packet, data):
    return bytes([0x4D, 1, 0x02, 0]) + struct.pack(">II", origin, packet) + data


class Client:
    def __init__(self, host, port, group, name, uid):
        self.addr = (host, int(port))
        self.group, self.name, self.uid = group, name, uid
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.settimeout(0.5)

    def recv(self, timeout):
        """Returns (type, datagram) or None."""
        end = time.time() + timeout
        while time.time() < end:
            try:
                data, _ = self.sock.recvfrom(2048)
            except socket.timeout:
                continue
            if len(data) >= 4 and data[0] == 0x4D:
                return data[2], data
        return None

    def register(self, timeout=5.0):
        """Returns ('ok', count) or ('reject', reason) or ('timeout', None)."""
        end = time.time() + timeout
        while time.time() < end:
            self.sock.sendto(register_packet(self.group, self.uid, self.name), self.addr)
            r = self.recv(1.0)
            while r:
                t, d = r
                if t == 0x21:
                    return "ok", d[4]
                if t == 0x22:
                    return "reject", d[4]
                r = self.recv(0.2)
        return "timeout", None

    def send_relay(self, origin, packet, data):
        self.sock.sendto(relay_packet(origin, packet, data), self.addr)

    def wait_relay(self, timeout):
        end = time.time() + timeout
        while time.time() < end:
            r = self.recv(max(0.05, end - time.time()))
            if r and r[0] == 0x02:
                return r[1]
        return None

    def ping(self):
        self.sock.sendto(bytes([0x4D, 1, 0x23, 0]) + struct.pack(">Q", int(time.time() * 1000)), self.addr)

    def bye(self):
        self.sock.sendto(bytes([0x4D, 1, 0x26, 0]), self.addr)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", required=True)
    ap.add_argument("--port", type=int, default=47800)
    ap.add_argument("--group", required=True)
    ap.add_argument("--name", default="test")
    ap.add_argument("--uid", default=None)
    ap.add_argument("mode", choices=["send", "listen"])
    ap.add_argument("text", nargs="?", default="hola")
    a = ap.parse_args()
    c = Client(a.host, a.port, a.group, a.name, a.uid or "tc-" + a.name)
    status, val = c.register()
    print("register:", status, val)
    if status != "ok":
        sys.exit(1)
    if a.mode == "send":
        c.send_relay(1, 1, a.text.encode())
        c.bye()
        return
    last = 0
    try:
        while True:
            if time.time() - last > 5:
                c.ping()
                last = time.time()
            d = c.wait_relay(1.0)
            if d:
                print("relay from origin %d: %r" % (struct.unpack(">I", d[4:8])[0], d[12:]))
    except KeyboardInterrupt:
        c.bye()


if __name__ == "__main__":
    main()
