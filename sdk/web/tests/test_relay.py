import socket
import subprocess
import sys
import threading
import unittest

from gateway_check import ForwardConnection


SIZE = 512 * 1024
PEER = """
import sys
import time

size = int(sys.argv[1])
time.sleep(0.3)
sys.stdout.buffer.write(b"y" * size)
sys.stdout.buffer.flush()
if sys.stdin.buffer.read(size) != b"x" * size:
    sys.exit(1)
sys.stdout.buffer.write(b"OK")
sys.stdout.buffer.flush()
"""


class RelayTests(unittest.TestCase):
    def test_both_peers_can_send_before_the_other_accepts_input(self):
        client, server = socket.socketpair()
        with client, server, subprocess.Popen(
            [sys.executable, "-c", PEER, str(SIZE)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0,
        ) as process:
            relay = ForwardConnection.__new__(ForwardConnection)
            relay.request = server
            forwarder = threading.Thread(target=relay.forward, args=(process,), daemon=True)
            sent = threading.Event()

            def send():
                try:
                    client.sendall(b"x" * SIZE)
                    client.shutdown(socket.SHUT_WR)
                    sent.set()
                except OSError:
                    return

            sender = threading.Thread(target=send, daemon=True)
            client.settimeout(4)
            forwarder.start()
            sender.start()
            try:
                received = bytearray()
                while chunk := client.recv(65536):
                    received.extend(chunk)
                    if len(received) >= SIZE + 2:
                        break
                self.assertEqual(received, b"y" * SIZE + b"OK")
                self.assertTrue(sent.wait(timeout=2))
                self.assertEqual(process.wait(timeout=2), 0)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=4)
                forwarder.join(timeout=2)
                sender.join(timeout=2)
            self.assertFalse(forwarder.is_alive())
            self.assertFalse(sender.is_alive())
