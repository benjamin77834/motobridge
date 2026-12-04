#!/usr/bin/env python3
"""Mono Bridge "Reviewer Echo": a relay participant that repeats what it hears.
Python 3.9+, stdlib only. No wire-format changes: it is an ordinary client of the
relay (REGISTER / PING / RELAY, see README.md).

When a member stops talking, the bot re-emits what it heard (up to MAX_RECORD_S)
under its own identity, so a reviewer with one phone hears their own voice.

Audio is NOT decoded, so PCM, ADPCM and Opus all work. The RELAY data is the
app packet: [mesh header 9 B: origin u32, packet u32, ttl u8] (only if the sender
has the mesh on) + [channel header 6 B: 'V', type, targetId u32] + codec frame.
The bot keeps frames byte for byte and changes only what identifies the sender:
  - RELAY header: its own originId and its own packetId counter.
  - mesh header (if the sender used one): its own originId, new packetId, ttl 6.
    Without this the speaker's app would drop the echo as a duplicate of its own
    (origin, packet) pair (MeshRelay.processIncoming).
Only group voice (channel type 0) is echoed; presence, text, whispers and alarms
are ignored.
"""
import asyncio
import os
import random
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
R_NOT_REGISTERED = 5

CHANNEL_MAGIC = 0x56  # 'V'
CHANNEL_GROUP = 0
CHANNEL_MAX_TYPE = 7
CHANNEL_HEADER = 6
MESH_HEADER = 9
MESH_TTL = 6  # MeshRelay.defaultTTL (iOS and Android)
MAX_RELAY = 1200

DISPLAY_NAME = "Reviewer Echo"
UID = "reviewer-echo-bot"
MAX_RECORD_S = 10.0     # audio kept per utterance
GAP_S = 0.8             # silence that ends an utterance
MIN_FRAMES = 5          # shorter bursts (clicks) are not echoed
MAX_FRAMES = 1500       # hard cap per utterance (10 s at 100 frames/s plus margin)
MIN_STEP_S = 0.012      # keeps the bot under the relay's 100 packets/s per member
MAX_STEP_S = GAP_S
LEAD_S = 0.3            # pause between the end of speech and the echo
MAX_QUEUED = 3000       # datagrams waiting to be sent

REGISTER_EVERY_S = 7.0  # relay allows 10 REGISTER per minute per IP
BAD_GROUP_WAIT_S = 60.0
PING_EVERY_S = 5.0
SILENCE_S = 15.0


def _hdr(t):
    return bytes([MAGIC, VERSION, t, 0])


def _field(s):
    b = s.encode("utf-8")[:64]
    return bytes([len(b)]) + b


def encode_register(group, uid=UID, name=DISPLAY_NAME):
    return _hdr(T_REGISTER) + _field(group) + _field(uid) + _field(name)


def encode_ping(t_ms):
    return _hdr(T_PING) + struct.pack(">Q", t_ms & 0xFFFFFFFFFFFFFFFF)


def encode_relay(origin, packet, data):
    return _hdr(T_RELAY) + struct.pack(">II", origin, packet) + data


def _is_channel(b, i):
    return len(b) > i + CHANNEL_HEADER and b[i] == CHANNEL_MAGIC and b[i + 1] <= CHANNEL_MAX_TYPE


def split_app_packet(data):
    """Splits the RELAY data into (has_mesh, channel_packet) or None if it is not
    a group voice packet. Prefers the mesh layout when both could match."""
    if _is_channel(data, MESH_HEADER) and 1 <= data[8] <= MESH_TTL:
        has_mesh, ch = True, data[MESH_HEADER:]
    elif _is_channel(data, 0):
        has_mesh, ch = False, data
    else:
        return None
    if ch[1] != CHANNEL_GROUP:
        return None
    return has_mesh, ch


class EchoBot:
    """Pure logic: feed() received datagrams, poll() the datagrams due to be sent."""

    def __init__(self, origin_id=None, clock=time.monotonic, rng=random.Random):
        r = rng() if callable(rng) else rng
        self.origin = origin_id if origin_id is not None else r.randint(1, 0xFFFFFFFF)
        self.clock = clock
        self.packet = 0
        self.rec = {}      # relay origin -> {"first", "last", "frames": [(t, has_mesh, channel)]}
        self.out = []      # (due, datagram), ordered by due
        self.tail = 0.0    # when the last queued echo ends
        self.stats = {"heard": 0, "echoed": 0, "ignored": 0, "dropped": 0}

    def feed(self, datagram, now=None):
        now = self.clock() if now is None else now
        if len(datagram) < 12 or datagram[0] != MAGIC or datagram[1] != VERSION or datagram[2] != T_RELAY:
            return
        origin = struct.unpack(">I", datagram[4:8])[0]
        if origin == self.origin:
            return
        parsed = split_app_packet(datagram[12:])
        if parsed is None:
            self.stats["ignored"] += 1
            return
        has_mesh, ch = parsed
        r = self.rec.get(origin)
        if r is None:
            r = {"first": now, "last": now, "frames": []}
            self.rec[origin] = r
        r["last"] = now
        if now - r["first"] > MAX_RECORD_S or len(r["frames"]) >= MAX_FRAMES:
            self.stats["dropped"] += 1  # utterance longer than the limit: keep the first part
            return
        r["frames"].append((now, has_mesh, ch))
        self.stats["heard"] += 1

    def _next_packet(self):
        self.packet = (self.packet + 1) & 0xFFFFFFFF
        return self.packet

    def _schedule(self, frames, now):
        start = max(now + LEAD_S, self.tail)
        due = start
        prev = None
        queued = []
        for t, has_mesh, ch in frames:
            if prev is not None:
                due += min(max(t - prev, MIN_STEP_S), MAX_STEP_S)
            prev = t
            pid = self._next_packet()
            data = ch
            if has_mesh:
                data = struct.pack(">IIB", self.origin, pid, MESH_TTL) + ch
            if len(data) + 12 > MAX_RELAY:
                continue
            queued.append((due, encode_relay(self.origin, pid, data)))
        if not queued or len(self.out) + len(queued) > MAX_QUEUED:
            self.stats["dropped"] += len(queued)
            return
        self.out.extend(queued)
        self.tail = queued[-1][0] + LEAD_S
        self.stats["echoed"] += len(queued)

    def poll(self, now=None):
        """Closes utterances whose speaker went quiet and returns datagrams that are due."""
        now = self.clock() if now is None else now
        for origin in [o for o, r in self.rec.items() if now - r["last"] >= GAP_S]:
            r = self.rec.pop(origin)
            if len(r["frames"]) >= MIN_FRAMES:
                self._schedule(r["frames"], now)
        ready = []
        while self.out and self.out[0][0] <= now:
            ready.append(self.out.pop(0)[1])
        return ready


class EchoClient:
    """Keeps the bot registered with the relay (same behavior as InternetTransport)."""

    def __init__(self, group, bot, clock=time.monotonic, wall=time.time):
        self.group = group
        self.bot = bot
        self.clock = clock
        self.wall = wall
        self.connected = False
        self.last_rx = clock()
        self.next_register = 0.0
        self.last_ping = 0.0
        self.log = lambda msg: None

    def on_datagram(self, data, now=None):
        now = self.clock() if now is None else now
        if len(data) < 4 or data[0] != MAGIC or data[1] != VERSION:
            return
        t = data[2]
        self.last_rx = now
        if t == T_REGISTER_OK:
            if not self.connected:
                self.log("registered as %r" % DISPLAY_NAME)
            self.connected = True
        elif t == T_REJECT:
            reason = data[4] if len(data) > 4 else 0
            self.connected = False
            if reason == R_BAD_GROUP:
                self.next_register = now + BAD_GROUP_WAIT_S
                self.log("relay rejected the group code (will retry in %d s)" % BAD_GROUP_WAIT_S)
            elif reason == R_NOT_REGISTERED:
                self.next_register = 0.0
            else:
                self.next_register = now + REGISTER_EVERY_S
        elif t == T_RELAY and self.connected:
            self.bot.feed(data, now)

    def tick(self, now=None):
        """Returns the datagrams to send now (control + due echo frames)."""
        now = self.clock() if now is None else now
        out = []
        if self.connected and now - self.last_rx > SILENCE_S:
            self.connected = False
            self.log("relay silent, re-registering")
        if not self.connected:
            if now >= self.next_register:
                self.next_register = now + REGISTER_EVERY_S
                out.append(encode_register(self.group))
        elif now - self.last_ping >= PING_EVERY_S:
            self.last_ping = now
            out.append(encode_ping(int(self.wall() * 1000)))
        out += self.bot.poll(now) if self.connected else []
        return out


class _Proto(asyncio.DatagramProtocol):
    def __init__(self, client):
        self.client = client
        self.transport = None

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, addr):
        try:
            self.client.on_datagram(data)
        except Exception as e:  # never die on a bad packet
            print("error handling packet: %r" % (e,), flush=True)


def log(msg):
    print(time.strftime("%Y-%m-%dT%H:%M:%S ") + msg, flush=True)


async def main():
    group = os.environ.get("ECHO_GROUP_CODE", "").strip()
    if not group:
        sys.exit("ECHO_GROUP_CODE is not set")
    host = os.environ.get("ECHO_RELAY_HOST", "127.0.0.1")
    port = int(os.environ.get("ECHO_RELAY_PORT", "47800"))
    bot = EchoBot()
    client = EchoClient(group, bot)
    client.log = log
    loop = asyncio.get_running_loop()
    transport, proto = await loop.create_datagram_endpoint(
        lambda: _Proto(client), remote_addr=(host, port))
    log("echo bot sending to %s:%d origin=%08x" % (host, port, bot.origin))
    n = 0
    while True:
        await asyncio.sleep(0.01)
        for d in client.tick():
            transport.sendto(d)
        n += 1
        if n % 6000 == 0:
            log("stats connected=%s %s" % (client.connected, " ".join(
                "%s=%d" % kv for kv in sorted(bot.stats.items()))))


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        sys.exit(0)
