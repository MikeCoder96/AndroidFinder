#!/usr/bin/env python3
"""Fake AndroidFinder Mac host (PROTOCOL.md v2) for testing the Android receiver.

Connects to the tablet through `adb forward tcp:<port> tcp:1450`, reads HELLO, sends
STREAM_START, then streams AV1 from ffmpeg/libsvtav1 (testsrc2) while respecting the
3-frame FRAME_DONE window. Sends a 16x16 arrow cursor moving in a circle, PINGs once a
second, logs every message from the tablet, handles CONFIG (restart at the new size +
new STREAM_START, honouring "benchmark") and KEYFRAME_REQUEST (restart the encoder), and
sends HOST_STATS once a second (sentFps / mbps measured; encode times are synthetic 0 because
ffmpeg -re paces the encoder, so the time spent waiting for a frame is not encode cost).
"""
import argparse
import json
import math
import socket
import struct
import subprocess
import sys
import threading
import time

HELLO, CONFIG, FRAME_DONE, KEYFRAME_REQUEST = 0x01, 0x02, 0x03, 0x04
MOUSE, SCROLL, PEN, PING = 0x20, 0x21, 0x22, 0x7F
STREAM_START, VIDEO, CURSOR_POS, CURSOR_SHAPE, NOTICE, HOST_STATS = 0x81, 0x82, 0x83, 0x84, 0x85, 0x86
WINDOW = 3

MOUSE_ACTIONS = {0: "move", 1: "down", 2: "up"}
BUTTONS = {0: "left", 1: "right", 2: "middle"}
PHASES = {0: "discrete", 1: "began", 2: "changed", 3: "ended", 4: "momentum", 5: "momentum-ended"}

T0 = time.monotonic()


def log(msg):
    print(f"[{time.monotonic() - T0:7.3f}] {msg}", flush=True)


def recv_exact(sock, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("tablet closed the connection")
        buf += chunk
    return bytes(buf)


def arrow_cursor():
    """16x16 premultiplied RGBA arrow (white with black outline), hotspot (0,0)."""
    w = h = 16
    px = bytearray(w * h * 4)
    for y in range(h):
        for x in range(w):
            right = int(y * 0.7)
            inside = y < 14 and x <= right
            edge = inside and (x == 0 or x == right or y == 13)
            if inside:
                c = 0 if edge else 255
                i = (y * w + x) * 4
                px[i:i + 4] = bytes((c, c, c, 255))
    return w, h, 0, 0, bytes(px)


STREAM_CODECS = {"av1": "av01", "hevc": "hvc1", "h264": "avc1"}
ENCODER_NAMES = {"av1": "SVT-AV1 (software, ffmpeg)", "hevc": "VideoToolbox HEVC (ffmpeg)",
                 "h264": "VideoToolbox H.264 (ffmpeg)"}


class Encoder:
    """ffmpeg testsrc2 → one access unit per read(): AV1 temporal units from IVF, or Annex-B
    access units (split on inserted AUDs, AUDs dropped, 4-byte start codes)."""

    def __init__(self, codec, w, h, fps, svt_params):
        self.codec = codec
        src = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-re",
               "-f", "lavfi", "-i", f"testsrc2=size={w}x{h}:rate={fps}", "-pix_fmt", "yuv420p"]
        if codec == "av1":
            enc = ["-c:v", "libsvtav1", "-preset", "10", "-crf", "30",
                   "-svtav1-params", svt_params, "-g", "600", "-f", "ivf", "pipe:1"]
        else:
            vt = "hevc_videotoolbox" if codec == "hevc" else "h264_videotoolbox"
            bsf = "hevc_metadata=aud=insert" if codec == "hevc" else "h264_metadata=aud=insert"
            fmt = "hevc" if codec == "hevc" else "h264"
            enc = ["-c:v", vt, "-realtime", "1", "-bf", "0", "-g", "600", "-b:v", "30M",
                   "-bsf:v", bsf, "-f", fmt, "pipe:1"]
        self.proc = subprocess.Popen(src + enc, stdout=subprocess.PIPE, bufsize=0)
        self.first = True
        self.buf = bytearray()
        self.nals = []       # complete NAL payloads not yet grouped
        self.cur = []        # NALs of the access unit being collected
        self.eof = False
        if codec == "av1":
            hdr = self.proc.stdout.read(32)
            if len(hdr) != 32 or hdr[:4] != b"DKIF":
                raise RuntimeError("ffmpeg produced no IVF header")

    def stop(self):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait()

    def read(self):
        """(access unit bytes, keyframe) or None at EOF."""
        if self.codec == "av1":
            hdr = self.proc.stdout.read(12)
            if len(hdr) < 12:
                return None
            size = struct.unpack("<I", hdr[:4])[0]
            data = bytearray()
            while len(data) < size:
                chunk = self.proc.stdout.read(size - len(data))
                if not chunk:
                    return None
                data += chunk
            key, self.first = self.first, False
            return bytes(data), key
        return self._read_annexb()

    def _nal_type(self, nal):
        return nal[0] & 0x1F if self.codec == "h264" else (nal[0] >> 1) & 0x3F

    def _is_aud(self, nal):
        return self._nal_type(nal) == (9 if self.codec == "h264" else 35)

    def _is_key(self, nal):
        t = self._nal_type(nal)
        return t == 5 if self.codec == "h264" else 16 <= t <= 21

    def _pack(self, nals):
        return b"".join(b"\x00\x00\x00\x01" + n for n in nals), any(self._is_key(n) for n in nals)

    def _split(self):
        starts = []
        i = self.buf.find(b"\x00\x00\x01")
        while i != -1:
            starts.append(i)
            i = self.buf.find(b"\x00\x00\x01", i + 3)
        if len(starts) < 2:
            return
        for a, b in zip(starts, starts[1:]):
            nal = bytes(self.buf[a + 3:b]).rstrip(b"\x00")
            if nal:
                self.nals.append(nal)
        del self.buf[:starts[-1]]

    def _read_annexb(self):
        while True:
            while self.nals:
                nal = self.nals.pop(0)
                if self._is_aud(nal):
                    if self.cur:
                        au, self.cur = self.cur, []
                        return self._pack(au)
                else:
                    self.cur.append(nal)
            if self.eof:
                if self.cur:
                    au, self.cur = self.cur, []
                    return self._pack(au)
                return None
            chunk = self.proc.stdout.read(1 << 16)
            if not chunk:
                self.eof = True
                self.buf += b"\x00\x00\x01"  # flush the last NAL
            else:
                self.buf += chunk
            self._split()


class Host:
    def __init__(self, args):
        self.args = args
        self.sock = None
        self.send_lock = threading.Lock()
        self.cv = threading.Condition()
        self.outstanding = {}           # seq -> send time
        self.done_times = []            # (arrival time, decodeMicros, rtt ms)
        self.pending_config = None
        self.keyframe_requested = False
        self.closed = False
        self.last_rx = time.monotonic()
        self.size = None
        self.fps = None
        self.stats = {"sent": 0, "done": 0, "done_zero": 0, "input": 0}
        self.done_by_seq = {}           # seq -> decodeMicros (isolated mode)
        self.codec = args.codec
        self.benchmark = False
        self.sec_frames = 0
        self.sec_bytes = 0

    # ------------------------------------------------------------ io
    def send(self, mtype, payload=b""):
        with self.send_lock:
            self.sock.sendall(struct.pack("<BI", mtype, len(payload)) + payload)

    def send_json(self, mtype, obj):
        self.send(mtype, json.dumps(obj).encode())

    def read_msg(self):
        mtype, length = struct.unpack("<BI", recv_exact(self.sock, 5))
        payload = recv_exact(self.sock, length) if length else b""
        self.last_rx = time.monotonic()
        return mtype, payload

    def reader(self):
        try:
            while not self.closed:
                mtype, p = self.read_msg()
                self.handle(mtype, p)
        except (EOFError, OSError) as e:
            if not self.closed:
                log(f"reader: {e}")
        finally:
            with self.cv:
                self.closed = True
                self.cv.notify_all()

    def handle(self, mtype, p):
        w, h = self.size or (1, 1)
        if mtype == FRAME_DONE:
            seq, micros = struct.unpack("<II", p)
            now = time.monotonic()
            with self.cv:
                sent = self.outstanding.pop(seq, None)
                self.stats["done"] += 1
                if micros == 0:
                    self.stats["done_zero"] += 1
                if sent is not None:
                    self.done_times.append((now, micros, (now - sent) * 1000))
                self.done_by_seq[seq] = (micros, (now - sent) * 1000 if sent else -1)
                self.cv.notify_all()
            if self.args.verbose:
                log(f"FRAME_DONE seq={seq} decode={micros / 1000:.2f}ms")
        elif mtype == MOUSE:
            a, b, x, y = struct.unpack("<BBHH", p)
            self.stats["input"] += 1
            log(f"MOUSE {MOUSE_ACTIONS.get(a, a)} {BUTTONS.get(b, b) if a else ''} "
                f"norm=({x},{y}) px=({x * w / 65535:.0f},{y * h / 65535:.0f})")
        elif mtype == SCROLL:
            dx, dy, ph = struct.unpack("<hhB", p)
            self.stats["input"] += 1
            log(f"SCROLL dx={dx} dy={dy} phase={PHASES.get(ph, ph)}")
        elif mtype == PEN:
            flags, x, y, pr, tx, ty = struct.unpack("<BHHHhh", p)
            self.stats["input"] += 1
            names = [n for bit, n in ((1, "contact"), (2, "inrange"), (4, "barrel"), (8, "eraser")) if flags & bit]
            log(f"PEN flags={flags}({'|'.join(names) or 'out'}) px=({x * w / 65535:.0f},{y * h / 65535:.0f}) "
                f"pressure={pr} tilt=({tx / 100:.1f},{ty / 100:.1f})")
        elif mtype == CONFIG:
            cfg = json.loads(p)
            log(f"CONFIG {cfg}")
            with self.cv:
                self.pending_config = cfg
                self.cv.notify_all()
        elif mtype == KEYFRAME_REQUEST:
            log("KEYFRAME_REQUEST")
            with self.cv:
                self.keyframe_requested = True
                self.cv.notify_all()
        elif mtype == HELLO:
            log(f"HELLO (again?) {p.decode()}")
        elif mtype == PING:
            pass
        else:
            log(f"unknown type 0x{mtype:02x} len={len(p)}")

    def pinger(self):
        while not self.closed:
            time.sleep(1.0)
            if self.closed:
                break
            frames, nbytes = self.sec_frames, self.sec_bytes
            self.sec_frames = self.sec_bytes = 0
            stats = {"encodeMs": 0.0, "encodeP95Ms": 0.0, "capturedFps": self.fps or 0,
                     "sentFps": frames, "droppedFps": 0, "mbps": round(nbytes * 8 / 1e6, 1),
                     "preset": 10}
            try:
                self.send(PING)
                self.send_json(HOST_STATS, stats)
            except OSError:
                break
            if time.monotonic() - self.last_rx > 5:
                log("no message from tablet for 5 s -> closing")
                self.close()

    def close(self):
        with self.cv:
            self.closed = True
            self.cv.notify_all()
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    # ------------------------------------------------------------ encoder
    def start_encoder(self):
        w, h = self.size
        return Encoder(self.codec, w, h, self.fps, self.args.svt_params)

    def stream_start(self, w, h, fps):
        # Same clamps as the real host: even, >= 640x400, 24..120 fps.
        w, h, fps = max(640, w) & ~1, max(400, h) & ~1, min(120, max(24, fps))
        self.size, self.fps = (w, h), fps
        msg = {"proto": 2, "width": w, "height": h, "fps": fps, "codec": STREAM_CODECS[self.codec],
               "host": "Fake Mac", "bitrateKbps": 25000, "benchmark": self.benchmark,
               "encoder": ENCODER_NAMES[self.codec]}
        log(f"-> STREAM_START {msg}")
        self.send_json(STREAM_START, msg)
        cw, ch, hx, hy, px = arrow_cursor()
        self.send(CURSOR_SHAPE, struct.pack("<HHHH", cw, ch, hx, hy) + px)

    # ------------------------------------------------------------ main
    def report(self, since):
        now = time.monotonic()
        with self.cv:
            recent = [d for d in self.done_times if d[0] >= since]
            self.done_times = [d for d in self.done_times if d[0] >= now - 10]
        if not recent:
            log(f"stats: no FRAME_DONE in window (sent={self.stats['sent']} done={self.stats['done']})")
            return
        dec = sorted(d[1] / 1000 for d in recent if d[1] > 0)
        rtt = sorted(d[2] for d in recent)

        def pct(v, q):
            return v[min(len(v) - 1, int(q * len(v)))] if v else 0.0

        fps = len(recent) / (now - since)
        log(f"stats {self.size[0]}x{self.size[1]}@{self.fps}: done-fps={fps:.1f} "
            f"decode p50={pct(dec, .5):.2f}ms p95={pct(dec, .95):.2f}ms "
            f"send->done p50={pct(rtt, .5):.1f}ms p95={pct(rtt, .95):.1f}ms "
            f"total sent={self.stats['sent']} done={self.stats['done']} dropped(0us)={self.stats['done_zero']} "
            f"outstanding={len(self.outstanding)}")

    def run(self):
        a = self.args
        if not a.no_forward:
            subprocess.run(["adb", "forward", f"tcp:{a.port}", "tcp:1450"], check=True)
        self.sock = socket.create_connection(("127.0.0.1", a.port), timeout=10)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        mtype, p = self.read_msg()
        self.sock.settimeout(None)
        if mtype != HELLO:
            raise RuntimeError(f"expected HELLO, got 0x{mtype:02x}")
        hello = json.loads(p)
        log(f"HELLO {json.dumps(hello)}")

        w = a.width or hello.get("width", 1920)
        h = a.height or hello.get("height", 1200)
        fps = a.fps or hello.get("fps", 60)
        threading.Thread(target=self.reader, daemon=True).start()
        threading.Thread(target=self.pinger, daemon=True).start()
        if not self.codec:
            self.codec = hello.get("codec", "av1") if hello.get("codec") in STREAM_CODECS else "av1"
        self.stream_start(w, h, fps)

        enc = self.start_encoder()
        first = True
        seq = 0
        t_end = time.monotonic() + a.seconds
        last_report = time.monotonic()
        last_restart = 0.0
        angle = 0.0
        isolated = []
        try:
            while time.monotonic() < t_end and not self.closed:
                cfg = None
                restart = False
                with self.cv:
                    if self.pending_config is not None:
                        cfg, self.pending_config = self.pending_config, None
                    if self.keyframe_requested:
                        self.keyframe_requested = False
                        restart = time.monotonic() - last_restart > 0.5
                if cfg is not None:
                    enc.stop()
                    self.benchmark = bool(cfg.get("benchmark", self.benchmark))
                    if cfg.get("codec") in STREAM_CODECS:
                        self.codec = cfg["codec"]
                    self.stream_start(int(cfg.get("width", self.size[0])),
                                      int(cfg.get("height", self.size[1])),
                                      int(cfg.get("fps", self.fps)))
                    enc, last_restart = self.start_encoder(), time.monotonic()
                elif restart:
                    log("restarting encoder for a keyframe")
                    enc.stop()
                    enc, last_restart = self.start_encoder(), time.monotonic()

                got = enc.read()
                if got is None:
                    log("ffmpeg ended unexpectedly, restarting")
                    enc.stop()
                    enc = self.start_encoder()
                    continue
                frame, first = got

                with self.cv:
                    t_wait = time.monotonic()
                    while len(self.outstanding) >= WINDOW and not self.closed and time.monotonic() < t_end:
                        self.cv.wait(0.5)
                        if time.monotonic() - t_wait > 5:
                            log(f"STALL: window full for 5 s, outstanding={sorted(self.outstanding)}")
                            t_wait = time.monotonic()
                    if self.closed or len(self.outstanding) >= WINDOW:
                        break
                    self.outstanding[seq] = time.monotonic()
                pts = int((time.monotonic() - T0) * 1e6)
                if seq in a.corrupt:
                    log(f"-> VIDEO seq={seq} CORRUPTED on purpose")
                    frame = bytes(len(frame))  # all zeros: invalid bitstream
                self.send(VIDEO, struct.pack("<IQB", seq, pts, 1 if first else 0) + frame)
                if a.verbose or first:
                    log(f"-> VIDEO seq={seq} {len(frame)} B{' KEY' if first else ''}")
                self.stats["sent"] += 1
                self.sec_frames += 1
                self.sec_bytes += len(frame)
                seq += 1

                if not a.still_cursor:
                    angle += 2 * math.pi / (self.fps * 4)
                cx = int(self.size[0] / 2 + self.size[1] / 3 * math.cos(angle))
                cy = int(self.size[1] / 2 + self.size[1] / 3 * math.sin(angle))
                self.send(CURSOR_POS, struct.pack("<iiB", cx, cy, 1))

                if a.isolated:
                    # Static-screen check: nothing follows this frame until its FRAME_DONE (or
                    # 2 s), so a decoder that holds a picture until the next input shows up here.
                    sent_seq = seq - 1
                    t0 = time.monotonic()
                    with self.cv:
                        while sent_seq in self.outstanding and not self.closed and time.monotonic() - t0 < 2:
                            self.cv.wait(0.05)
                        res = self.done_by_seq.get(sent_seq)
                    if res is None:
                        log(f"isolated seq={sent_seq}: NO FRAME_DONE within 2 s (decoder waits for more input?)")
                    else:
                        isolated.append(res)
                        log(f"isolated seq={sent_seq}{' KEY' if first else ''}: decode={res[0] / 1000:.2f}ms "
                            f"send->done={res[1]:.1f}ms")
                    time.sleep(a.isolated)

                if time.monotonic() - last_report >= 2:
                    self.report(last_report)
                    last_report = time.monotonic()
        except (OSError, EOFError) as e:
            log(f"connection error: {e}")
        finally:
            enc.stop()
            if isolated:
                dec = sorted(r[0] / 1000 for r in isolated if r[0] > 0)
                rtt = sorted(r[1] for r in isolated)
                if dec:
                    log(f"isolated frames: n={len(isolated)} decode p50={dec[len(dec) // 2]:.2f}ms "
                        f"max={dec[-1]:.2f}ms send->done p50={rtt[len(rtt) // 2]:.1f}ms max={rtt[-1]:.1f}ms")
            time.sleep(0.3)
            self.report(last_report)
            log(f"done: sent={self.stats['sent']} frame_done={self.stats['done']} "
                f"(decode-failed/dropped={self.stats['done_zero']}) input_msgs={self.stats['input']}")
            self.close()
            self.sock.close()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", type=int, default=1460, help="local port forwarded to tablet:1450")
    ap.add_argument("--seconds", type=float, default=30)
    ap.add_argument("--width", type=int, help="override HELLO width")
    ap.add_argument("--height", type=int, help="override HELLO height")
    ap.add_argument("--fps", type=int, help="override HELLO fps")
    ap.add_argument("--codec", choices=sorted(STREAM_CODECS),
                    help="override HELLO codec (CONFIG {\"codec\": …} from the tablet switches it)")
    ap.add_argument("--still-cursor", action="store_true",
                    help="keep the cursor still (isolates video cost from cursor-overlay cost)")
    ap.add_argument("--isolated", type=float, default=0, metavar="SECONDS",
                    help="static-screen test: send one frame, wait for its FRAME_DONE, pause this long")
    ap.add_argument("--svt-params", default="pred-struct=1:lookahead=0:tile-columns=2:tile-rows=1",
                    help="libsvtav1 params (default matches the Mac host: low delay, 4x2 tiles)")
    ap.add_argument("--no-forward", action="store_true", help="do not run adb forward")
    ap.add_argument("--corrupt", type=int, nargs="*", default=[],
                    help="replace these VIDEO seq numbers with garbage (tests decoder recovery)")
    ap.add_argument("-v", "--verbose", action="store_true", help="log every VIDEO / FRAME_DONE")
    args = ap.parse_args()
    try:
        Host(args).run()
    except KeyboardInterrupt:
        pass
    except Exception as e:  # noqa: BLE001
        log(f"error: {e}")
        sys.exit(1)


if __name__ == "__main__":
    main()
