#!/usr/bin/env python3
"""End-to-end test. RELAY_HOST / RELAY_PORT / RELAY_GROUP point at a real server;
without them a local server is started with a temporary group."""
import os
import subprocess
import sys
import tempfile
import time

from testclient import Client

HERE = os.path.dirname(os.path.abspath(__file__))


def main():
    host = os.environ.get("RELAY_HOST")
    port = int(os.environ.get("RELAY_PORT", "47800"))
    group = os.environ.get("RELAY_GROUP")
    proc = None
    tmp = None
    if not host:
        host, port, group = "127.0.0.1", 47811, "e2e-grupo-temporal-0001"
        tmp = tempfile.NamedTemporaryFile("w", suffix=".conf", delete=False)
        tmp.write(group + "\n")
        tmp.close()
        env = dict(os.environ, RELAY_PORT=str(port), RELAY_GROUPS_FILE=tmp.name)
        proc = subprocess.Popen([sys.executable, os.path.join(HERE, "relay.py")], env=env,
                                stdout=subprocess.DEVNULL)
        time.sleep(1.0)
    elif not group:
        print("RELAY_GROUP is required with RELAY_HOST")
        return 2
    ok = True
    try:
        a = Client(host, port, group, "E2E-A", "e2e-uid-a")
        b = Client(host, port, group, "E2E-B", "e2e-uid-b")
        ra, rb = a.register(), b.register()
        assert ra[0] == "ok" and rb[0] == "ok", (ra, rb)
        payload = b"e2e-" + os.urandom(8)
        a.send_relay(0xAABBCCDD, 1, payload)
        got = b.wait_relay(3)
        c1 = got is not None and got[12:] == payload and got[4:8] == bytes.fromhex("AABBCCDD")
        print("1 send/receive same group:", "OK" if c1 else "FAIL")
        echo = a.wait_relay(1.5)
        c2 = echo is None
        print("2 sender gets no echo:", "OK" if c2 else "FAIL")
        bad = Client(host, port, "codigo-invalido-" + os.urandom(4).hex(), "E2E-X", "e2e-uid-x")
        rr = bad.register(timeout=4)
        c3 = rr == ("reject", 1)
        print("3 invalid code rejected:", "OK" if c3 else "FAIL (%r)" % (rr,))
        others = [Client(host, port, group, "E2E-%d" % i, "e2e-uid-%d" % i) for i in range(4)]
        full = all(c.register()[0] == "ok" for c in others)
        seventh = Client(host, port, group, "E2E-7", "e2e-uid-7")
        r7 = seventh.register(timeout=4)
        c4 = full and r7 == ("reject", 3)
        print("4 seventh member rejected (FULL):", "OK" if c4 else "FAIL (%r)" % (r7,))
        for c in others:
            c.bye()
        a.bye()
        b.bye()
        ok = c1 and c2 and c3 and c4
    finally:
        if proc:
            proc.terminate()
            proc.wait()
        if tmp:
            os.unlink(tmp.name)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
