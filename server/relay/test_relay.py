import struct
import unittest

import relay as R

CODE = "codigo-de-prueba-0001"
A = ("10.0.0.1", 1000)
B = ("10.0.0.2", 2000)
C = ("10.0.0.3", 3000)


def field(s):
    b = s.encode()
    return bytes([len(b)]) + b


def register(group, uid, name):
    return bytes([0x4D, 1, 0x20, 0]) + field(group) + field(uid) + field(name)


def relay_pkt(origin=1, packet=1, data=b"hola"):
    return bytes([0x4D, 1, 0x02, 0]) + struct.pack(">II", origin, packet) + data


class Clock:
    def __init__(self):
        self.t = 100.0

    def __call__(self):
        return self.t


class RelayTests(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.s = R.RelayState(codes=[CODE], clock=self.clock)

    def join(self, addr, uid, name, code=CODE):
        return self.s.handle(register(code, uid, name), addr)

    def test_register_ok_vector(self):
        out = self.join(A, "u1", "Ana")
        self.assertEqual(out[0], (bytes([0x4D, 1, 0x21, 0, 1]), A))

    def test_invalid_code_reject_1(self):
        out = self.join(A, "u1", "Ana", code="x" * 20)
        self.assertEqual(out, [(bytes([0x4D, 1, 0x22, 0, 1]), A)])

    def test_malformed_reject_2(self):
        out = self.s.handle(bytes([0x4D, 1, 0x20, 0, 5, 65]), A)
        self.assertEqual(out, [(bytes([0x4D, 1, 0x22, 0, 2]), A)])

    def test_forward_to_others_not_sender(self):
        self.join(A, "u1", "Ana")
        self.join(B, "u2", "Beto")
        p = relay_pkt()
        out = self.s.handle(p, A)
        self.assertEqual(out, [(p, B)])

    def test_groups_isolated(self):
        s = R.RelayState(codes=[CODE, "otro-codigo-de-prueba"], clock=self.clock)
        s.handle(register(CODE, "u1", "Ana"), A)
        s.handle(register("otro-codigo-de-prueba", "u2", "Beto"), B)
        self.assertEqual(s.handle(relay_pkt(), A), [])

    def test_expiry_30s(self):
        self.join(A, "u1", "Ana")
        self.join(B, "u2", "Beto")
        self.clock.t += 29
        self.s.handle(bytes([0x4D, 1, 0x23, 0]) + struct.pack(">Q", 5), B)
        self.assertEqual(self.s.expire(), [])
        self.clock.t += 2  # A silent for 31 s
        out = self.s.expire()
        self.assertEqual(len(self.s.members), 1)
        self.assertEqual(out[0][1], B)
        self.assertEqual(out[0][0][2], 0x25)
        self.assertEqual(self.s.handle(relay_pkt(), A)[0][0][2:5], bytes([0x22, 0, 5]))

    def test_move_member(self):
        self.join(A, "u1", "Ana")
        self.join(B, "u2", "Beto")
        A2 = ("10.9.9.9", 7777)
        self.join(A2, "u1", "Ana")
        self.assertEqual(len(self.s.members), 2)
        p = relay_pkt()
        self.assertEqual(self.s.handle(p, B), [(p, A2)])
        self.assertEqual(self.s.handle(p, A)[0][0][2], 0x22)  # old address unregistered

    def test_rate_limit(self):
        self.join(A, "u1", "Ana")
        self.join(B, "u2", "Beto")
        sent = sum(len(self.s.handle(relay_pkt(), A)) for _ in range(500))
        self.assertEqual(sent, 200)
        self.assertGreater(self.s.stats["dropped_rate"], 0)
        self.clock.t += 1
        self.assertEqual(len(self.s.handle(relay_pkt(), A)), 1)

    def test_register_rate_limit_per_ip(self):
        outs = [self.s.handle(register("x" * 20, "u", "n"), A) for _ in range(12)]
        self.assertEqual(outs[0][0][0][4], 1)
        self.assertEqual(outs[10][0][0][4], 4)

    def test_size_limits(self):
        self.join(A, "u1", "Ana")
        self.join(B, "u2", "Beto")
        self.assertEqual(self.s.handle(relay_pkt(data=b"x" * 1189), A), [])  # 1201
        self.assertEqual(len(self.s.handle(relay_pkt(data=b"x" * 1188), A)), 1)  # 1200
        self.assertEqual(self.s.handle(bytes([0x4D, 1, 2, 0]) + b"1234567", A), [])  # 11
        self.assertEqual(self.s.stats["dropped_size"], 2)

    def test_unregistered_reject_5(self):
        out = self.s.handle(relay_pkt(), C)
        self.assertEqual(out, [(bytes([0x4D, 1, 0x22, 0, 5]), C)])

    def test_reject_not_amplifying(self):
        n = sum(len(self.s.handle(relay_pkt(), C)) for _ in range(100))
        self.assertEqual(n, R.REJECT_PER_MIN)

    def test_group_full(self):
        for i in range(6):
            self.join(("10.0.1.%d" % i, 1), "u%d" % i, "n%d" % i)
        out = self.join(("10.0.2.1", 1), "u9", "n9")
        self.assertEqual(out, [(bytes([0x4D, 1, 0x22, 0, 3]), ("10.0.2.1", 1))])

    def test_ping_pong_roster(self):
        self.join(A, "u1", "Ana")
        self.join(B, "u2", "Beto")
        out = self.s.handle(bytes([0x4D, 1, 0x23, 0]) + struct.pack(">Q", 42), A)
        self.assertEqual(out, [(bytes([0x4D, 1, 0x24, 0]) + struct.pack(">Q", 42)
                                + bytes([1, 4]) + b"Beto", A)])

    def test_bye(self):
        self.join(A, "u1", "Ana")
        self.join(B, "u2", "Beto")
        out = self.s.handle(bytes([0x4D, 1, 0x26, 0]), A)
        self.assertEqual(len(self.s.members), 1)
        self.assertEqual(out, [(bytes([0x4D, 1, 0x25, 0, 0]), B)])

    def test_join_roster_notifies_others(self):
        self.join(A, "u1", "Ana")
        out = self.join(B, "u2", "Beto")
        self.assertIn((bytes([0x4D, 1, 0x25, 0, 1, 4]) + b"Beto", A), out)

    def test_load_groups_min_length(self):
        import tempfile, os
        with tempfile.NamedTemporaryFile("w", delete=False) as f:
            f.write("# c\n\ncorto\n" + CODE + "\n")
        try:
            self.assertEqual(R.load_groups(f.name), [CODE])
        finally:
            os.unlink(f.name)


if __name__ == "__main__":
    unittest.main()
