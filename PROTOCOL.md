# AndroidFinder protocol (v2)

One byte stream carries everything. The **tablet app listens**; the **Mac host connects**, over one of:

* **USB accessory (no developer mode)** — Android Open Accessory 2. The host sends the AOA control
  requests (GET_PROTOCOL 51, SEND_STRING 52, START 53) with these strings:
  manufacturer `AndroidFinder`, model `AndroidFinder Mac`, description `your Mac` (Android's
  permission dialog reads "Allow AndroidFinder to access your Mac?"), version `1`, URI `` (empty),
  serial `androidfinder`.
  The tablet re-enumerates as `18d1:2d00` (or `18d1:2d01` with USB debugging on) with the same USB
  serial number; the app matches the accessory by manufacturer + model (`res/xml/accessory_filter.xml`),
  opens it, and the stream runs over the accessory interface's bulk pipes (host OUT `0x01`, IN `0x81`).
  Link rules (USB bulk has transfer, not stream, semantics):
  * Readers always ask for whole 16 KiB transfers (Android: `read(buf, 0, 16384)`; host: 16 KiB or a
    multiple) and keep their own leftover buffer; a read never asks for less than a full transfer.
  * Writers never send a transfer whose length is a multiple of 512: such a buffer gets an empty
    `PING` message appended, so the far side's read completes on the short packet.
  * There is no TCP keepalive: both sides rely on the 1 s PING / 5 s silence rule below.
  * The link outlives sessions (the tablet keeps the accessory open while attached). The host opens
    every connection with a whole `PING` transfer and repeats `PING` once a second until `HELLO`; on
    an idle link the tablet starts a session only on a transfer that begins with a whole `PING`
    (anything else is leftover from a dead connection and is dropped). The host skips any non-HELLO
    leftovers before `HELLO`. A `HELLO` in the middle of a session means the tablet restarted it:
    the host answers with a new `STREAM_START` and a keyframe.
  * USB has no FIN: whichever side ends a session sends `BYE`, so the other side is ready for the
    next session at once (instead of after the 5 s silence rule).
* **USB with adb (developer mode)**: `adb -s <serial> forward tcp:<localPort> tcp:1450`, host connects
  to `127.0.0.1:<localPort>` (one local port per USB device, from 1456 up).
* **Wi-Fi**: host connects to `<tablet-ip>:1450`. The tablet advertises `_androidfinder._tcp` via
  NSD/Bonjour while it accepts connections: service name = the device's user-visible name, TXT
  record `id=<deviceId>` (same value as HELLO `deviceId`).

A Mac may drive **several tablets at once** (one connection and one virtual display each). A tablet
serves one Mac over one link at a time: while a session is open (TCP or accessory) it refuses any
other. The host prefers, for the same tablet: accessory > adb > Wi-Fi; it asks the user once before
switching an Android device it has not seen into accessory mode, and once before connecting a Wi-Fi
tablet it has not seen.

All integers are **little-endian**.

## Framing (both directions)

```text
u8  type
u32 payloadLength      (0 … 32 MiB)
u8  payload[payloadLength]
```

A receiver that sees an unknown `type` skips `payloadLength` bytes. Either side closes the
connection after **5 s** without receiving any message; both sides send `PING` once a second
when they have nothing else to send.

## Session

1. Host connects. The tablet immediately sends `HELLO`.
2. Host answers `STREAM_START` with the geometry it will actually send (it may clamp).
3. Host sends `VIDEO` (the first frame is a keyframe carrying the sequence header),
   `CURSOR_SHAPE`, `CURSOR_POS`. Tablet sends `FRAME_DONE` per frame plus input messages.
4. Tablet may send `CONFIG` at any time; host replies with a new `STREAM_START` and a keyframe.
   Every `STREAM_START` means: (re)configure the decoder for these dimensions. Exception: a
   `CONFIG` that changes only `audio` starts / stops sound without touching the video.

## Tablet → host

| type | name | payload |
|---|---|---|
| `0x01` | HELLO | UTF-8 JSON, see below |
| `0x02` | CONFIG | UTF-8 JSON, same fields as HELLO (all optional except the ones changed) |
| `0x03` | FRAME_DONE | `u32 seq`, `u32 decodeMicros` (input queued → output rendered) |
| `0x04` | KEYFRAME_REQUEST | empty (decoder reset, surface recreated, decode error) |
| `0x20` | MOUSE | `u8 action` (0 move, 1 down, 2 up), `u8 button` (0 left, 1 right, 2 middle), `u16 x`, `u16 y` |
| `0x21` | SCROLL | `i16 dx`, `i16 dy`, `u8 phase` |
| `0x22` | PEN | `u8 flags`, `u16 x`, `u16 y`, `u16 pressure`, `i16 tiltX`, `i16 tiltY` |
| `0x7F` | PING | empty |
| `0x7E` | BYE | empty: the tablet ended the session (USB accessory; TCP just closes) |

HELLO JSON:

```json
{
  "proto": 2, "app": "AndroidFinder", "appVersion": "1.0",
  "device": "SM-X900", "deviceId": "3f9c2a7b1e04d8c5", "deviceName": "Galaxy Tab S8 Ultra",
  "panelWidth": 2960, "panelHeight": 1848, "panelRefresh": [60, 120],
  "width": 1920, "height": 1200, "fps": 60, "quality": "high", "codec": "av1",
  "decoder": "c2.android.av1-dav1d", "hardwareDecoder": false,
  "decoders": {"av1": {"name": "c2.android.av1-dav1d", "hardware": false},
               "hevc": {"name": "c2.qti.hevc.decoder", "hardware": true},
               "h264": {"name": "c2.qti.avc.decoder", "hardware": true}}
}
```

* `deviceId`: stable per tablet (and per app install), 16 lowercase hex digits; the host keys
  display placement, Wi-Fi approval and USB/Wi-Fi de-duplication on it. `deviceName`: the name the
  user gave the device (Android's device name), shown on the Mac. Both optional for older apps
  (the host then falls back to the adb serial or the Bonjour name, and `device`).
* `quality`: `"balanced" | "high" | "max"`.
* `width`/`height`: requested stream (= virtual monitor) size in pixels, landscape, even.
* `codec` (optional, default `"av1"`): `"av1" | "hevc" | "h264"`. `decoder`/`hardwareDecoder` describe
  the decoder for the requested codec; `decoders` lists every codec the tablet can decode (a codec
  missing there must not be requested). The host may substitute a codec it cannot encode and says
  so in `STREAM_START.codec` (the tablet always configures its decoder from STREAM_START).
* `benchmark` (optional, default `false`): when `true` the host streams **synthetic full motion**
  (the Mac's main-display picture scrolling continuously) at the requested `fps`, whether or not
  the screen changes, so the tablet can measure what it sustains. The value sticks until the
  tablet sends `CONFIG {"benchmark": false}`.
* `audio` (optional, default `false`): the tablet wants the Mac's sound (see Sound below).

Coordinates `x`/`y` in MOUSE and PEN are **normalised 0…65535 over the video content
rectangle** (not over the whole screen when the video is letterboxed).

MOUSE: `move` positions the pointer; `down`/`up` press/release `button` at that point. The
tablet turns gestures into these (tap = move+down+up, drag = down+moves+up,
long-press / two-finger tap = right click). The host derives double-click counts.

SCROLL: `dx`/`dy` are the **finger movement in stream pixels** since the previous SCROLL
(content follows the finger, like a touchscreen). `phase`: 0 discrete, 1 began, 2 changed,
3 ended, 4 momentum, 5 momentum ended.

PEN `flags`: bit0 contact, bit1 in range (hover), bit2 barrel button, bit3 eraser.
`pressure` 0…65535. `tiltX`/`tiltY` in hundredths of a degree (−9000…9000).
A PEN with flags `0` means the stylus left proximity.

## Host → tablet

| type | name | payload |
|---|---|---|
| `0x81` | STREAM_START | UTF-8 JSON `{"proto":2,"width":1920,"height":1200,"fps":60,"codec":"av01","host":"MacBook Pro","bitrateKbps":25000,"benchmark":false,"encoder":"SVT-AV1 (software)"}` — `codec`: `"av01"`, `"hvc1"` or `"avc1"` |
| `0x82` | VIDEO | `u32 seq`, `u64 ptsMicros`, `u8 flags` (bit0 keyframe), then one access unit: `av01` = AV1 temporal unit (low-overhead OBU format); `hvc1`/`avc1` = Annex-B (4-byte start codes), VPS/SPS/PPS in-band before every keyframe, no B-frames |
| `0x83` | CURSOR_POS | `i32 x`, `i32 y` (hotspot position in stream pixels), `u8 visible` |
| `0x84` | CURSOR_SHAPE | `u16 width`, `u16 height`, `u16 hotX`, `u16 hotY`, then `width*height*4` bytes premultiplied RGBA (R,G,B,A byte order), in stream pixels |
| `0x85` | NOTICE | UTF-8 JSON `{"level":"info|warning|error","text":"…"}` |
| `0x86` | HOST_STATS | UTF-8 JSON once a second: `{"encodeMs":6.7,"encodeP95Ms":14.5,"capturedFps":60,"sentFps":60,"droppedFps":0,"mbps":1.3,"preset":9}` |
| `0x7F` | PING | empty |
| `0x7E` | BYE | empty: the host ended the session (USB accessory; TCP just closes) |
| `0x87` | AUDIO_START | UTF-8 JSON `{"rate":48000,"channels":2,"format":"s16le"}`: sound follows in this format |
| `0x88` | AUDIO | interleaved PCM in the AUDIO_START format, whole frames (~10 ms per message) |
| `0x89` | AUDIO_STOP | empty: no more AUDIO until the next AUDIO_START |

`CURSOR_POS.visible = 0` means the Mac pointer is on another screen: hide the overlay.
The cursor is **not** part of the video; the tablet draws it as an overlay, so pointer motion
costs no encoding and has no video latency.

## Flow control

The host keeps at most **4** `VIDEO` frames without a `FRAME_DONE` (sized from its measured encode +
round trip). The tablet must send one
`FRAME_DONE` for **every** `VIDEO` frame, as soon as the decoded frame is released to the
surface (or immediately if the frame was dropped or failed), otherwise the stream stalls.
The host drops captured frames (newest wins) while the window is full, so latency stays
bounded by the window instead of growing in a queue.

## Sound

While the tablet's `audio` is `true` (HELLO or CONFIG) it is a **sound output of the Mac**, named
after the tablet (System Settings → Sound → Output, and the menu-bar sound menu). The host sends
whatever plays to that output, and only that (other outputs such as the Mac's speakers are
unaffected): `AUDIO_START`, then `AUDIO` messages while something plays (none during silence),
`AUDIO_STOP` when the tablet turns `audio` off (or the host cannot capture sound; a `NOTICE` says
why). A new `AUDIO_START` may follow at any time (sample rate changed): reconfigure the player.
`rate` is the output's rate (44100, 48000, 96000…), `channels` is 2, `format` is `s16le`. 48 kHz
stereo is ~1.5 Mbit/s, small next to the video.

The output has a stable identity per tablet, so macOS remembers it as the chosen output when the
tablet comes back. It disappears when the session ends or `audio` turns off; macOS then moves the
sound back to another output.

Tablet playback: a low-latency player (`AudioTrack`, PCM 16-bit). The reader thread never blocks on
it (non-blocking writes). Once started the player keeps running through silence (starting it again
costs ~100–150 ms, which would cut the start of every sound). Aim for ~40–60 ms queued; once the
player is consuming, when more than ~150 ms is queued (after a link stall) drop incoming audio
until it is back under the target, so sound stays in step with the picture.
