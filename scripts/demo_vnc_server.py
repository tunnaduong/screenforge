#!/usr/bin/env python3
"""Tiny RFB 3.8 demo server for developing ScreenForge without a real VNC server.

    python3 scripts/demo_vnc_server.py [--port 5999] [--size 1280x800]

- Security type "None" (development only — never expose it beyond localhost).
- Serves an animated test pattern using Raw rectangles in 32-bit BGRX.
- Draws a dot wherever the client clicks and logs pointer/key/clipboard events,
  which makes input handling easy to verify by eye.
"""
import argparse
import socket
import struct
import threading
import time


def recv_exact(sock, n):
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            raise ConnectionError("client closed")
        data += chunk
    return data


class Session:
    def __init__(self, sock, width, height):
        self.sock, self.w, self.h = sock, width, height
        self.fb = bytearray(width * height * 4)
        self.lock = threading.Lock()
        self.frame = 0
        self.pending_request = threading.Event()
        self.dirty = [(0, 0, width, height)]
        self.paint_background()

    def put(self, x, y, b, g, r):
        if 0 <= x < self.w and 0 <= y < self.h:
            o = (y * self.w + x) * 4
            self.fb[o:o + 4] = bytes((b, g, r, 0))

    def fill(self, x0, y0, w, h, b, g, r):
        px = bytes((b, g, r, 0)) * w
        for y in range(max(y0, 0), min(y0 + h, self.h)):
            o = (y * self.w + x0) * 4
            self.fb[o:o + w * 4] = px

    def paint_background(self):
        bars = [(255, 255, 255), (0, 255, 255), (255, 255, 0), (0, 255, 0),
                (255, 0, 255), (0, 0, 255), (255, 0, 0), (40, 40, 40)]
        bw = self.w // len(bars)
        for i, (b, g, r) in enumerate(bars):
            self.fill(i * bw, 0, bw if i < len(bars) - 1 else self.w - i * bw, self.h * 2 // 3, b, g, r)
        # Grey gradient strip
        for x in range(self.w):
            v = x * 255 // max(self.w - 1, 1)
            for y in range(self.h * 2 // 3, self.h * 5 // 6):
                self.put(x, y, v, v, v)
        self.fill(0, self.h * 5 // 6, self.w, self.h - self.h * 5 // 6, 60, 30, 20)

    def handshake(self):
        s = self.sock
        s.sendall(b"RFB 003.008\n")
        recv_exact(s, 12)
        s.sendall(bytes([1, 1]))          # one security type: None
        recv_exact(s, 1)
        s.sendall(struct.pack(">I", 0))   # SecurityResult OK
        recv_exact(s, 1)                  # ClientInit
        name = b"ScreenForge Demo"
        fmt = bytes([32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
        s.sendall(struct.pack(">HH", self.w, self.h) + fmt + struct.pack(">I", len(name)) + name)

    def reader(self):
        s = self.sock
        while True:
            t = recv_exact(s, 1)[0]
            if t == 0:
                recv_exact(s, 19)
            elif t == 2:
                recv_exact(s, 1)
                n = struct.unpack(">H", recv_exact(s, 2))[0]
                recv_exact(s, 4 * n)
            elif t == 3:
                inc, x, y, w, h = struct.unpack(">BHHHH", recv_exact(s, 9))
                with self.lock:
                    if not inc:
                        self.dirty.append((0, 0, self.w, self.h))
                self.pending_request.set()
            elif t == 4:
                down, _, key = struct.unpack(">BHI", recv_exact(s, 7))
                print(f"key {'down' if down else 'up  '} keysym=0x{key:04x}", flush=True)
            elif t == 5:
                mask, x, y = struct.unpack(">BHH", recv_exact(s, 5))
                if mask & 1:
                    with self.lock:
                        self.fill(x - 4, y - 4, 9, 9, 0, 0, 255)
                        self.dirty.append((max(x - 4, 0), max(y - 4, 0), 9, 9))
                if mask & ~1:
                    print(f"pointer mask={mask:08b} at {x},{y}", flush=True)
            elif t == 6:
                recv_exact(s, 3)
                n = struct.unpack(">I", recv_exact(s, 4))[0]
                text = recv_exact(s, n).decode("latin-1")
                print(f"clipboard from client: {len(text)} characters", flush=True)
            else:
                raise ConnectionError(f"unknown message {t}")

    def animate(self):
        # Moving box in the bottom strip.
        size = max(self.h // 12, 8)
        y = self.h * 5 // 6 + (self.h // 6 - size) // 2
        old_x = (self.frame * 6) % (self.w - size)
        self.frame += 1
        new_x = (self.frame * 6) % (self.w - size)
        self.fill(old_x, y, size, size, 60, 30, 20)
        self.fill(new_x, y, size, size, 255, 200, 0)
        self.dirty.append((min(old_x, new_x), y, abs(new_x - old_x) + size if abs(new_x - old_x) < self.w // 2 else self.w, size))

    def rect_bytes(self, x, y, w, h):
        w = min(w, self.w - x)
        rows = [bytes(self.fb[((y + r) * self.w + x) * 4:((y + r) * self.w + x + w) * 4]) for r in range(h)]
        return struct.pack(">HHHHi", x, y, w, h, 0) + b"".join(rows)

    def writer(self):
        while True:
            self.pending_request.wait()
            self.pending_request.clear()
            time.sleep(1 / 60)
            with self.lock:
                self.animate()
                rects, self.dirty = self.dirty, []
                payload = b"".join(self.rect_bytes(*r) for r in rects)
            self.sock.sendall(struct.pack(">BBH", 0, 0, len(rects)) + payload)


def serve(port, width, height):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen()
    print(f"Demo VNC server on vnc://127.0.0.1:{port} ({width}x{height}, no auth)", flush=True)
    while True:
        sock, addr = srv.accept()
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        print(f"client connected from {addr[0]}", flush=True)

        def run(sock=sock):
            session = Session(sock, width, height)
            try:
                session.handshake()
                threading.Thread(target=session.writer, daemon=True).start()
                session.reader()
            except (ConnectionError, OSError) as e:
                print(f"client gone: {e}", flush=True)
            finally:
                sock.close()

        threading.Thread(target=run, daemon=True).start()


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, default=5999)
    p.add_argument("--size", default="1280x800")
    a = p.parse_args()
    w, h = (int(v) for v in a.size.lower().split("x"))
    serve(a.port, w, h)
