#!/usr/bin/env python3
"""fake_tablet.py - loopback test for the AndroidFinder Mac engine (PROTOCOL.md).

Plays the AndroidFinder tablet app: listens on 127.0.0.1:<port>, sends HELLO, ACKs every VIDEO frame with
FRAME_DONE, sends a CONFIG (1920x1200, benchmark motion) half-way through, and writes each stream's
access units to <out>-<n>.<obu|hevc|h264> (AV1 low-overhead OBUs, or Annex-B). Then it decodes every
file with ffmpeg and checks the codec, the decoded frame count and size, so a broken bitstream fails.

    python3 fake_tablet.py --spawn ../AndroidFinder.app/Contents/MacOS/AndroidFinder [--codec hevc]
"""
import argparse, json, os, select, socket, struct, subprocess, sys, threading, time

T_HELLO, T_CONFIG, T_FRAME_DONE, T_KEYREQ = 0x01, 0x02, 0x03, 0x04
T_START, T_VIDEO, T_CPOS, T_CSHAPE, T_NOTICE, T_HSTATS, T_PING = 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x7F
# STREAM_START.codec -> ffmpeg demuxer (also the file extension); HELLO codec -> expected STREAM_START.codec
FORMATS = {"av01": "obu", "hvc1": "hevc", "avc1": "h264"}
TAGS = {"av1": "av01", "hevc": "hvc1", "h264": "avc1"}


LAST_SEND = [0.0]


def send(conn, lock, t, payload=b""):
    with lock:
        conn.sendall(struct.pack("<BI", t, len(payload)) + payload)
        LAST_SEND[0] = time.time()


def recv_exact(conn, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise EOFError
        buf += chunk
    return bytes(buf)


def send_input(conn, lock):
    """A scripted gesture sequence, as the tablet app would send it (PROTOCOL.md)."""
    mouse = lambda act, btn, x, y: send(conn, lock, 0x20, struct.pack("<BBHH", act, btn, x, y))
    scroll = lambda dx, dy, ph: send(conn, lock, 0x21, struct.pack("<hhB", dx, dy, ph))
    pen = lambda fl, x, y, pr, tx, ty: send(conn, lock, 0x22, struct.pack("<BHHHhh", fl, x, y, pr, tx, ty))
    time.sleep(0.5)
    mouse(0, 0, 32768, 32768)                       # pointer to the centre of the virtual display
    time.sleep(0.2)
    scroll(0, 12, 1)                                # two-finger pan: began, changed x3, ended
    for _ in range(3):
        time.sleep(0.016); scroll(0, 20, 2)
    scroll(0, 0, 3)
    for dy in (30, 20, 10):                         # fling momentum, then momentum ended
        time.sleep(0.016); scroll(0, dy, 4)
    scroll(0, 0, 5)
    time.sleep(0.2)
    pen(0x02, 30000, 30000, 0, 0, 0)                # hover
    pen(0x03, 30000, 30000, 40000, 1500, -1000)     # contact, pressure ~0.61, tilt 15 / -10 deg
    pen(0x03, 31000, 30500, 50000, 1500, -1000)     # drag
    pen(0x02, 31000, 30500, 0, 0, 0)                # lift
    pen(0x00, 31000, 30500, 0, 0, 0)                # out of range


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=14500)
    ap.add_argument("--seconds", type=float, default=6)
    ap.add_argument("--out", default="/tmp/fake_tablet")
    ap.add_argument("--spawn", help="host executable to launch against this fake tablet")
    ap.add_argument("--input", action="store_true",
                    help="after the first frame, send MOUSE/SCROLL/PEN messages (pair with an event listener)")
    ap.add_argument("--codec", choices=["av1", "hevc", "h264"], default="av1")
    ap.add_argument("--device-id", help="HELLO deviceId (16 hex); default derived from the port")
    ap.add_argument("--device-name", help="HELLO deviceName; default 'Fake Tablet <port>'")
    ap.add_argument("--bind", default="127.0.0.1", help="listen address (0.0.0.0 for Bonjour tests)")
    ap.add_argument("--bonjour", action="store_true",
                    help="advertise _androidfinder._tcp with TXT id=<deviceId>, like the real app")
    a = ap.parse_args()
    device_id = a.device_id or f"{a.port:016x}"
    device_name = a.device_name or f"Fake Tablet {a.port}"

    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((a.bind, a.port))
    srv.listen(1)
    bonjour = None
    if a.bonjour:
        bonjour = subprocess.Popen(["dns-sd", "-R", device_name, "_androidfinder._tcp", "local", str(a.port),
                                    f"id={device_id}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    proc = None
    if a.spawn:
        proc = subprocess.Popen([a.spawn, "127.0.0.1", "--seconds", str(a.seconds + 4)]
                                + ([] if a.input else ["--no-inject"]) + (["--tablet-port", str(a.port)] if a.port != 1450 else []),
                                stdout=open(a.out + "-host.log", "w"), stderr=subprocess.STDOUT)
    srv.settimeout(20)
    conn, _ = srv.accept()
    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    lock = threading.Lock()
    hello = {"proto": 2, "app": "fake", "device": "FakeTablet", "deviceId": device_id, "deviceName": device_name,
             "panelWidth": 2960, "panelHeight": 1848,
             "panelRefresh": [60, 120], "width": 1280, "height": 800, "fps": 60, "quality": "high",
             "codec": a.codec, "decoder": "none", "hardwareDecoder": False}
    send(conn, lock, T_HELLO, json.dumps(hello).encode())

    streams, frames, keys, cursor_pos, cursor_shapes, notices, host_stats = [], 0, 0, 0, 0, [], []
    current = None
    t0 = time.time()
    config_sent = False
    conn.settimeout(5)
    try:
        while time.time() - t0 < a.seconds:
            if not config_sent and time.time() - t0 > a.seconds / 2 and streams:
                send(conn, lock, T_CONFIG, json.dumps({"width": 1920, "height": 1200, "fps": 60, "benchmark": True}).encode())
                config_sent = True
            # Like the real app (PROTOCOL.md): PING after 1 s without sending anything, so a static
            # screen (no frames to acknowledge) does not trip the host's 5 s silence timeout.
            if not select.select([conn], [], [], 0.25)[0]:
                if time.time() - LAST_SEND[0] >= 1.0:
                    send(conn, lock, T_PING)
                continue
            t, n = struct.unpack("<BI", recv_exact(conn, 5))
            p = recv_exact(conn, n) if n else b""
            if t == T_START:
                info = json.loads(p)
                if current:
                    current["file"].close()
                fmt = FORMATS.get(info.get("codec"), "unknown")
                path = f"{a.out}-{len(streams)}.{fmt}"
                current = {"info": info, "file": open(path, "wb"), "path": path, "frames": 0, "fmt": fmt,
                           "firstKey": None}
                streams.append(current)
                print("STREAM_START", info, flush=True)
            elif t == T_VIDEO:
                seq, pts, flags = struct.unpack("<IQB", p[:13])
                current["file"].write(p[13:])
                if current["firstKey"] is None:
                    current["firstKey"] = bool(flags & 1)
                current["frames"] += 1
                frames += 1
                keys += flags & 1
                send(conn, lock, T_FRAME_DONE, struct.pack("<II", seq, 1000))
                if a.input and frames == 1:
                    threading.Thread(target=send_input, args=(conn, lock), daemon=True).start()
            elif t == T_CPOS:
                cursor_pos += 1
            elif t == T_CSHAPE:
                w, h, hx, hy = struct.unpack("<HHHH", p[:8])
                assert len(p) == 8 + w * h * 4, "CURSOR_SHAPE size mismatch"
                cursor_shapes += 1
            elif t == T_NOTICE:
                notices.append(json.loads(p))
            elif t == T_HSTATS:
                host_stats.append(json.loads(p))
            elif t == T_PING:
                send(conn, lock, T_PING)
    except (EOFError, socket.timeout) as e:
        print("connection ended:", repr(e))
    if current:
        current["file"].close()
    conn.close()
    if bonjour:
        bonjour.terminate()
    if proc:
        proc.terminate()
        proc.wait(timeout=15)

    print(f"frames={frames} keyframes={keys} cursorPos={cursor_pos} cursorShapes={cursor_shapes} notices={notices}")
    print("HOST_STATS (last 3):", host_stats[-3:])
    ok = frames > 0 and len(streams) == 2 and cursor_shapes > 0 and len(host_stats) > 0
    ok = ok and all(s["frames"] > 0 and s["firstKey"] and s["info"].get("codec") == TAGS[a.codec] for s in streams)
    for s in streams:
        w, h, fmt = s["info"]["width"], s["info"]["height"], s["fmt"]
        r = subprocess.run(["ffmpeg", "-v", "error", "-f", fmt, "-i", s["path"], "-f", "null", "-"],
                           capture_output=True, text=True)
        probe = subprocess.run(["ffprobe", "-v", "error", "-count_frames", "-select_streams", "v:0",
                                "-show_entries", "stream=width,height,nb_read_frames", "-of", "csv=p=0",
                                "-f", fmt, s["path"]], capture_output=True, text=True).stdout.strip()
        png = s["path"].rsplit(".", 1)[0] + ".png"
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", fmt, "-i", s["path"], "-frames:v", "1",
                        "-update", "1", png], capture_output=True)
        decoded = probe.split(",")
        good = r.returncode == 0 and not r.stderr.strip() and decoded[:2] == [str(w), str(h)] \
            and int(decoded[2]) == s["frames"]
        print(f"stream {w}x{h} {s['info'].get('codec')} ({s['info'].get('encoder')}): sent {s['frames']} frames, "
              f"decoded {probe} -> {'OK' if good else 'FAIL'} "
              f"{r.stderr.strip()[:200]} (first frame: {png})")
        ok = ok and good
    print("VERDICT:", "PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
