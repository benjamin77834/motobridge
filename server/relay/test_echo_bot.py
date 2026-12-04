import struct
import unittest

import echo_bot as E
import relay as R

CODE = "codigo-demo-0000001"
SPEAKER = ("10.0.0.1", 1000)
OTHER = ("10.0.0.2", 2000)
BOT = ("127.0.0.1", 5000)
SPK_ORIGIN = 0x11223344


def channel(kind=0, target=0, audio=b"\x01abc"):
    return bytes([0x56, kind]) + struct.pack(">I", target) + audio


def mesh(origin, packet, ttl, payload):
    return struct.pack(">IIB", origin, packet, ttl) + payload


def relay_dgram(origin, packet, data):
    return E.encode_relay(origin, packet, data)


class Clock:
    def __init__(self):
        self.t = 1000.0

    def __call__(self):
        return self.t


def speak(bot, n, origin=SPK_ORIGIN, t0=1000.0, step=0.02, use_mesh=True, audio=None):
    for i in range(n):
        a = audio(i) if audio else bytes([1, i % 256]) + b"x" * 20
        payload = channel(audio=a)
        data = mesh(0xAAAA0001, 100 + i, 6, payload) if use_mesh else payload
        bot.feed(relay_dgram(origin, 1 + i, data), t0 + i * step)


def drain(bot, until, t=0.0):
    out = []
    now = t
    while now <= until:
        out += [(now, d) for d in bot.poll(now)]
        now += 0.005
    return out


class SplitTests(unittest.TestCase):
    def test_mesh_layout(self):
        ch = channel()
        self.assertEqual(E.split_app_packet(mesh(1, 2, 6, ch)), (True, ch))

    def test_plain_layout(self):
        ch = channel(audio=b"\x00" * 40)
        self.assertEqual(E.split_app_packet(ch), (False, ch))

    def test_other_channel_types_ignored(self):
        for kind in (1, 2, 3, 4, 5, 6, 7):
            self.assertIsNone(E.split_app_packet(channel(kind=kind)))
            self.assertIsNone(E.split_app_packet(mesh(1, 2, 6, channel(kind=kind))))

    def test_garbage_ignored(self):
        self.assertIsNone(E.split_app_packet(b"\x00" * 30))
        self.assertIsNone(E.split_app_packet(b""))


class EchoLogicTests(unittest.TestCase):
    def setUp(self):
        self.bot = E.EchoBot(origin_id=0xBEEF0001)

    def test_no_echo_while_speaking(self):
        speak(self.bot, 50)
        self.assertEqual(self.bot.poll(1000.0 + 49 * 0.02 + 0.5), [])

    def test_echo_after_silence_same_payload_own_identity(self):
        speak(self.bot, 50)
        end = 1000.0 + 49 * 0.02
        out = drain(self.bot, end + 5, t=end + 0.9)
        self.assertEqual(len(out), 50)
        for i, (_, d) in enumerate(out):
            self.assertEqual(d[:4], bytes([0x4D, 1, 0x02, 0]))
            o, p = struct.unpack(">II", d[4:12])
            self.assertEqual(o, 0xBEEF0001)
            self.assertEqual(p, i + 1)
            mo, mp, ttl = struct.unpack(">IIB", d[12:21])
            self.assertEqual((mo, mp, ttl), (0xBEEF0001, i + 1, 6))
            self.assertEqual(d[21:], channel(audio=bytes([1, i % 256]) + b"x" * 20))

    def test_no_mesh_header_when_sender_had_none(self):
        speak(self.bot, 10, use_mesh=False)
        out = drain(self.bot, 1000.0 + 6, t=1000.0 + 0.9)
        self.assertEqual(len(out), 10)
        self.assertEqual(out[0][1][12:], channel(audio=bytes([1, 0]) + b"x" * 20))

    def test_all_codec_payloads_byte_exact(self):
        # codec byte 0 = PCM, 1 = Opus, 2 = ADPCM (AudioCodecId); the bot never touches them
        frames = [bytes([c]) + bytes(range(c, c + 50)) for c in (0, 1, 2, 1, 0, 2)]
        speak(self.bot, len(frames), audio=lambda i: frames[i])
        out = drain(self.bot, 1000.0 + 6, t=1000.0 + 0.9)
        got = [d[21 + E.CHANNEL_HEADER:] for _, d in out]
        self.assertEqual(got, frames)

    def test_timing_preserved(self):
        speak(self.bot, 20, step=0.02)
        out = drain(self.bot, 1000.0 + 6, t=1000.0 + 0.9)
        gaps = [round(b[0] - a[0], 2) for a, b in zip(out, out[1:])]
        self.assertTrue(all(0.015 <= g <= 0.03 for g in gaps), gaps)

    def test_ten_second_cap(self):
        speak(self.bot, 700, step=0.02)  # 14 s
        out = drain(self.bot, 1000.0 + 30, t=1000.0 + 14.0 + 0.9)
        self.assertGreater(len(out), 400)
        self.assertLessEqual(len(out), 501)  # first 10 s only
        self.assertGreater(self.bot.stats["dropped"], 0)

    def test_short_blip_not_echoed(self):
        speak(self.bot, E.MIN_FRAMES - 1)
        self.assertEqual(drain(self.bot, 1000.0 + 5, t=1000.0 + 0.9), [])

    def test_ignores_non_voice_and_own_origin(self):
        self.bot.feed(relay_dgram(SPK_ORIGIN, 1, mesh(1, 1, 6, channel(kind=5, audio=b"presence"))), 1000.0)
        self.bot.feed(relay_dgram(0xBEEF0001, 1, mesh(1, 1, 6, channel())), 1000.0)
        self.bot.feed(bytes([0x4D, 1, 0x23, 0]) + b"12345678", 1000.0)
        self.assertEqual(self.bot.rec, {})

    def test_two_speakers_are_echoed_one_after_the_other(self):
        speak(self.bot, 20, origin=1, audio=lambda i: b"\x01A" * 10)
        speak(self.bot, 20, origin=2, audio=lambda i: b"\x01B" * 10)
        out = drain(self.bot, 1000.0 + 8, t=1000.0 + 0.9)
        self.assertEqual(len(out), 40)
        who = [d[21 + E.CHANNEL_HEADER + 1:][:1] for _, d in out]
        self.assertEqual(who, [b"A"] * 20 + [b"B"] * 20)
        pids = [struct.unpack(">I", d[8:12])[0] for _, d in out]
        self.assertEqual(pids, list(range(1, 41)))

    def test_packets_fit_relay_limits(self):
        speak(self.bot, 10, audio=lambda i: b"\x00" * 1000)  # 12+9+6+1000 = 1027
        out = drain(self.bot, 1000.0 + 6, t=1000.0 + 0.9)
        self.assertTrue(all(12 <= len(d) <= R.MAX_RELAY for _, d in out))
        speak(self.bot, 10, t0=2000.0, audio=lambda i: b"\x00" * 1190)  # too large for RELAY
        self.assertEqual(drain(self.bot, 2000.0 + 6, t=2000.0 + 0.9), [])


class EndToEndWithRelayTests(unittest.TestCase):
    """The bot talks to the real RelayState: the speaker (and only the group) hears the echo."""

    def setUp(self):
        self.clock = Clock()
        self.state = R.RelayState(codes=[CODE], clock=self.clock)
        self.bot = E.EchoBot(origin_id=0xBEEF0002, clock=self.clock)
        self.client = E.EchoClient(CODE, self.bot, clock=self.clock)

    def pump(self, datagrams, addr):
        """Delivers client datagrams to the relay and returns what the relay sends back."""
        out = []
        for d in datagrams:
            out += self.state.handle(d, addr)
        return out

    def register_bot(self):
        for d in self.client.tick():
            for data, to in self.state.handle(d, BOT):
                if to == BOT:
                    self.client.on_datagram(data)
        self.assertTrue(self.client.connected)

    def test_bot_appears_in_roster_as_reviewer_echo(self):
        self.register_bot()
        out = self.state.handle(E.encode_register(CODE, "phone-1", "iPhone"), SPEAKER)
        names = [d for d, a in out if a == SPEAKER and d[2] == 0x25][-1]
        self.assertIn(b"Reviewer Echo", names)

    def test_speaker_hears_own_audio_back(self):
        self.register_bot()
        self.state.handle(E.encode_register(CODE, "phone-1", "iPhone"), SPEAKER)
        sent = []
        for i in range(30):
            payload = mesh(SPK_ORIGIN, 500 + i, 6, channel(audio=bytes([1, i]) + b"o" * 30))
            sent.append(payload)
            for data, to in self.state.handle(relay_dgram(SPK_ORIGIN, i + 1, payload), SPEAKER):
                self.assertEqual(to, BOT)
                self.client.on_datagram(data)
            self.clock.t += 0.02
        heard = []
        for _ in range(600):
            self.clock.t += 0.01
            for d in self.client.tick():
                for data, to in self.state.handle(d, BOT):
                    if to == SPEAKER and data[2] == 0x02:
                        heard.append(data)
        self.assertEqual(len(heard), 30)
        origins = {struct.unpack(">I", d[4:8])[0] for d in heard}
        self.assertEqual(origins, {0xBEEF0002})
        # the app dedupes by the mesh (origin, packet): none may equal the speaker's own
        for d in heard:
            self.assertNotEqual(struct.unpack(">I", d[12:16])[0], SPK_ORIGIN)
        self.assertEqual([d[21:] for d in heard], [p[9:] for p in sent])


class DemoGroupTests(unittest.TestCase):
    """The demo code is a normal secret entry with a later `expires`: valid at 100 days, a normal one is not."""

    def test_demo_entry_valid_beyond_seven_days(self):
        import importlib.util, json, os, time
        spec = importlib.util.spec_from_file_location(
            "create_demo_group", os.path.join(os.path.dirname(__file__), "deploy", "create_demo_group.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        now = int(time.time())
        demo = mod.new_entry("DEMOCODE23456789", 180, now)
        normal = dict(demo, id="n", expires=now + 7 * 86400)
        entries = R.parse_groups(json.dumps({"groups": [demo, normal]}))
        later = lambda: now + 100 * 86400
        s = R.RelayState(entries=entries[:1], wall=later)
        self.assertIsNotNone(s._match_group("DEMOCODE23456789"))
        s = R.RelayState(entries=entries[1:], wall=later)
        self.assertIsNone(s._match_group("DEMOCODE23456789"))
        self.assertEqual(demo["max"], 6)
        self.assertGreaterEqual((demo["expires"] - now) // 86400, 90)


class ClientTests(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.client = E.EchoClient(CODE, E.EchoBot(origin_id=1), clock=self.clock)

    def test_register_vector(self):
        out = self.client.tick()
        self.assertEqual(out, [bytes([0x4D, 1, 0x20, 0, 19]) + CODE.encode() + bytes([17]) + b"reviewer-echo-bot"
                               + bytes([13]) + b"Reviewer Echo"])

    def test_register_respects_relay_rate_limit(self):
        n = 0
        for _ in range(600):
            self.clock.t += 0.1
            n += len(self.client.tick())
        self.assertLessEqual(n, 10 * 1 + 1)  # 60 s -> at most 10 per minute

    def test_reregisters_after_not_registered_reject(self):
        self.client.tick()
        self.client.on_datagram(bytes([0x4D, 1, 0x21, 0, 2]))
        self.assertTrue(self.client.connected)
        self.client.on_datagram(bytes([0x4D, 1, 0x22, 0, 5]))
        self.assertFalse(self.client.connected)
        self.assertEqual(self.client.tick()[0][2], 0x20)

    def test_bad_group_waits_a_minute(self):
        self.client.tick()
        self.client.on_datagram(bytes([0x4D, 1, 0x22, 0, 1]))
        self.clock.t += 30
        self.assertEqual(self.client.tick(), [])
        self.clock.t += 31
        self.assertEqual(self.client.tick()[0][2], 0x20)

    def test_ping_every_5s_and_silence_reregisters(self):
        self.client.tick()
        self.client.on_datagram(bytes([0x4D, 1, 0x21, 0, 2]))
        self.assertEqual(self.client.tick()[0][2], 0x23)
        self.clock.t += 5
        self.assertEqual(self.client.tick()[0][2], 0x23)
        self.clock.t += 16
        self.assertEqual(self.client.tick()[0][2], 0x20)
        self.assertFalse(self.client.connected)


if __name__ == "__main__":
    unittest.main()
