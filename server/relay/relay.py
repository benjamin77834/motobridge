#!/usr/bin/env python3
"""Mono Bridge UDP relay. Python 3.9+, stdlib only.

Clients register with (group code, uid, name) and the server forwards every
RELAY datagram unmodified to the other members of the same group.
Wire format: see README.md. Not encrypted.
"""
import asyncio
import hashlib
import hmac
import os
import struct
import sys
import time

MAGIC = 0x4D
VERSION = 0x01
T_RELAY = 0x02
T_REGISTER = 0x20
T_REGISTER_OK = 0x21
T_REJECT = 0x22
T_PING = 0x23
T_PONG = 0x24
T_ROSTER = 0x25
T_BYE = 0x26

R_BAD_GROUP = 1
R_MALFORMED = 2
R_FULL = 3
R_RATE = 4
R_NOT_REGISTERED = 5

MAX_FIELD = 64
MIN_RELAY = 12
MAX_RELAY = 1200
MAX_DATAGRAM = 1500
RATE_PER_S = 100.0
BURST = 200.0
REGISTER_PER_MIN = 10
REJECT_PER_MIN = 20
MAX_PER_GROUP = 6
MAX_TOTAL = 64
EXPIRY_S = 30.0
MIN_CODE_LEN = 16

HEADER = bytes([MAGIC, VERSION])


def _hdr(t):
    return HEADER + bytes([t, 0])


def encode_reject(reason):
    return _hdr(T_REJECT) + bytes([reason])


def _names(names):
    out = bytearray([min(len(names), 255)])
    for n in names[:255]:
        b = n.encode("utf-8")[:MAX_FIELD]
        out.append(len(b))
        out += b
    return bytes(out)


def parse_register(payload):
    """Returns (group, uid, name) or None."""
    out = []
    pos = 0
    for _ in range(3):
        if pos >= len(payload):
            return None
        n = payload[pos]
        pos += 1
        if n > MAX_FIELD or pos + n > len(payload):
            return None
        try:
            out.append(payload[pos:pos + n].decode("utf-8"))
        except UnicodeDecodeError:
            return None
        pos += n
    if pos != len(payload) or not out[0] or not out[1]:
        return None
    return tuple(out)


def load_groups(path):
    codes = []
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if len(line) >= MIN_CODE_LEN:
                codes.append(line)
    return codes


def code_tag(code):
    return hashlib.sha256(code.encode("utf-8")).hexdigest()[:4]


class Bucket:
    def __init__(self, rate, burst, now):
        self.rate = rate
        self.burst = burst
        self.tokens = burst
        self.t = now

    def take(self, now):
        self.tokens = min(self.burst, self.tokens + (now - self.t) * self.rate)
        self.t = now
        if self.tokens >= 1.0:
            self.tokens -= 1.0
            return True
        return False


class Member:
    def __init__(self, group, uid, name, addr, now):
        self.group = group
        self.uid = uid
        self.name = name
        self.addr = addr
        self.last = now
        self.bucket = Bucket(RATE_PER_S, BURST, now)


class RelayState:
    """Pure logic. handle() returns a list of (datagram, addr) to send."""

    def __init__(self, codes=None, clock=time.monotonic, log=None):
        self.clock = clock
        self.log = log or (lambda msg: None)
        self.codes = list(codes or [])
        self.members = {}  # (group_tag, uid) -> Member
        self.by_addr = {}  # addr -> Member
        self.ip_register = {}  # ip -> list of timestamps
        self.ip_reject = {}  # ip -> list of timestamps
        self.stats = {"relayed": 0, "dropped_size": 0, "dropped_rate": 0,
                      "rejected": 0, "registers": 0, "unregistered": 0}

    def set_codes(self, codes):
        self.codes = list(codes)

    def _match_group(self, group):
        found = None
        gb = group.encode("utf-8")
        for c in self.codes:  # no early exit: constant-ish time
            if hmac.compare_digest(gb, c.encode("utf-8")):
                found = c
        return found

    @staticmethod
    def _gkey(code):
        return hashlib.sha256(code.encode("utf-8")).hexdigest()

    def _window_ok(self, table, ip, limit, now):
        lst = [t for t in table.get(ip, []) if now - t < 60.0]
        if len(lst) >= limit:
            table[ip] = lst
            return False
        lst.append(now)
        table[ip] = lst
        return True

    def _reject(self, addr, reason, now):
        # Rate-limited per source IP so it cannot be used for amplification.
        if not self._window_ok(self.ip_reject, addr[0], REJECT_PER_MIN, now):
            return []
        self.stats["rejected"] += 1
        return [(encode_reject(reason), addr)]

    def _peers(self, m):
        return [x for x in self.members.values() if x.group == m.group and x is not m]

    def _roster_msgs(self, group, exclude=None):
        out = []
        ms = [x for x in self.members.values() if x.group == group]
        for m in ms:
            if m is exclude:
                continue
            names = [x.name for x in ms if x is not m]
            out.append((_hdr(T_ROSTER) + _names(names), m.addr))
        return out

    def _remove(self, m):
        self.members.pop((m.group, m.uid), None)
        if self.by_addr.get(m.addr) is m:
            del self.by_addr[m.addr]

    def handle(self, data, addr):
        now = self.clock()
        if len(data) < 4 or len(data) > MAX_DATAGRAM or data[0] != MAGIC or data[1] != VERSION:
            return []
        t = data[2]
        if t == T_REGISTER:
            return self._register(data[4:], addr, now)
        m = self.by_addr.get(addr)
        if t in (T_RELAY, T_PING, T_BYE):
            if m is None:
                self.stats["unregistered"] += 1
                return self._reject(addr, R_NOT_REGISTERED, now)
            if t == T_BYE:
                self._remove(m)
                self.log("leave group=%s name=%r addr=%s:%d" % (m.group[:4], m.name, addr[0], addr[1]))
                return self._roster_msgs(m.group)
            if not m.bucket.take(now):
                self.stats["dropped_rate"] += 1
                return []
            m.last = now
            if t == T_PING:
                if len(data) != 12:
                    return []
                names = [x.name for x in self._peers(m)]
                return [(_hdr(T_PONG) + data[4:12] + _names(names), addr)]
            if len(data) < MIN_RELAY or len(data) > MAX_RELAY:
                self.stats["dropped_size"] += 1
                return []
            self.stats["relayed"] += 1
            return [(data, x.addr) for x in self._peers(m)]
        return []

    def _register(self, payload, addr, now):
        if not self._window_ok(self.ip_register, addr[0], REGISTER_PER_MIN, now):
            self.stats["dropped_rate"] += 1
            return self._reject(addr, R_RATE, now)
        self.stats["registers"] += 1
        parsed = parse_register(payload)
        if parsed is None:
            return self._reject(addr, R_MALFORMED, now)
        group, uid, name = parsed
        code = self._match_group(group)
        if code is None:
            self.log("reject bad-group addr=%s:%d" % addr)
            return self._reject(addr, R_BAD_GROUP, now)
        gk = self._gkey(code)
        key = (gk, uid)
        m = self.members.get(key)
        joined = m is None
        if joined:
            if sum(1 for x in self.members.values() if x.group == gk) >= MAX_PER_GROUP:
                return self._reject(addr, R_FULL, now)
            if len(self.members) >= MAX_TOTAL:
                return self._reject(addr, R_FULL, now)
            m = Member(gk, uid, name, addr, now)
            self.members[key] = m
        else:
            if self.by_addr.get(m.addr) is m and m.addr != addr:
                del self.by_addr[m.addr]
            m.addr = addr
            m.name = name
            m.last = now
        # An address belongs to one member: drop any other member on it.
        other = self.by_addr.get(addr)
        if other is not None and other is not m:
            self._remove(other)
        self.by_addr[addr] = m
        count = sum(1 for x in self.members.values() if x.group == gk)
        self.log("%s group=%s name=%r addr=%s:%d members=%d" % (
            "join" if joined else "re-register", code_tag(code), name, addr[0], addr[1], count))
        out = [(_hdr(T_REGISTER_OK) + bytes([count]), addr)]
        if joined:
            out += self._roster_msgs(gk, exclude=m)
            out.append((_hdr(T_ROSTER) + _names([x.name for x in self._peers(m)]), addr))
        return out

    def expire(self):
        now = self.clock()
        out = []
        groups = set()
        for m in list(self.members.values()):
            if now - m.last > EXPIRY_S:
                self._remove(m)
                groups.add(m.group)
                self.log("expire name=%r addr=%s:%d" % (m.name, m.addr[0], m.addr[1]))
        for g in groups:
            out += self._roster_msgs(g)
        for table in (self.ip_register, self.ip_reject):
            for ip in list(table):
                table[ip] = [t for t in table[ip] if now - t < 60.0]
                if not table[ip]:
                    del table[ip]
        return out


class RelayProtocol(asyncio.DatagramProtocol):
    def __init__(self, state):
        self.state = state
        self.transport = None

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, addr):
        try:
            self.send_all(self.state.handle(data, addr[:2]))
        except Exception as e:  # never die on a bad packet
            print("error handling packet: %r" % (e,), flush=True)

    def send_all(self, msgs):
        for data, addr in msgs:
            self.transport.sendto(data, addr)


def log(msg):
    print(time.strftime("%Y-%m-%dT%H:%M:%S ") + msg, flush=True)


async def main():
    port = int(os.environ.get("RELAY_PORT", "47800"))
    path = os.environ.get("RELAY_GROUPS_FILE", "/etc/monobridge-relay/groups.conf")
    state = RelayState(log=log)

    mtime = None

    def reload():
        nonlocal mtime
        try:
            mt = os.stat(path).st_mtime
        except OSError:
            if mtime is not None or not state.codes:
                log("groups file not readable: %s" % path)
            mtime = None
            state.set_codes([])
            return
        if mt != mtime:
            codes = load_groups(path)
            state.set_codes(codes)
            mtime = mt
            log("groups loaded: %d (tags %s)" % (len(codes), ",".join(code_tag(c) for c in codes)))

    reload()
    loop = asyncio.get_running_loop()
    proto = RelayProtocol(state)
    await loop.create_datagram_endpoint(lambda: proto, local_addr=("0.0.0.0", port))
    log("relay listening on udp/%d" % port)
    tick = 0
    while True:
        await asyncio.sleep(5)
        tick += 1
        reload()
        proto.send_all(state.expire())
        if tick % 12 == 0:
            log("stats members=%d %s" % (len(state.members), " ".join(
                "%s=%d" % kv for kv in sorted(state.stats.items()))))


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        sys.exit(0)
