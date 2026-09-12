# Reverse-Engineering an ELKSMART / Ocrustar USB-C IR Blaster for a Custom iOS App

**Status:** **Solved end-to-end.** Learn and transmit both work from the custom iOS
app. Android's 62-byte raw-USB fragmentation and checksum bytes must not be reproduced
over an iAP2 ExternalAccessory session. On iOS, the complete application frame is
written contiguously to `EASession`; iOS handles iAP2 transport packetization.

---

## 1. Goal

Replace the vendor iOS app for a cheap (~¥500) USB-C IR blaster dongle with a custom
iOS app that can (a) learn an IR code from a physical remote and (b) re-transmit it.
Both learning and retransmission are working, including persistent named commands.

---

## 2. Hardware / Environment

**[Type-C Smart IR Blaster](https://www.aliexpress.us/item/3256812241703986.html)**
on AliExpress, around 876 JPY. Sold under several names; the Ocrustar family all
appear to share the same USB IDs and protocol.

<p align="center">
  <img src="docs/images/aliexpress-listing.png" width="860"
       alt="The AliExpress listing for a USB-C smart IR blaster dongle, with the two dongle variants outlined in a blue box.">
  <br>
  <em>The dongle, boxed in blue. The USB-C variant is the one this write-up
  covers; a Lightning version of the same device also exists.</em>
</p>

| Item | Detail |
|---|---|
| Dongle | "ELKSMART Smart IR Blaster" (Ocrustar family), plugs into USB-C |
| USB IDs | VID `0x045C` (1116), PID `0x0132` (306) |
| USB descriptor | USB 1.1, **single interface**, class `0xFF` (vendor), subclass `0xF0`, `iInterface` string = "iAP Interface" |
| Endpoints | Bulk OUT `0x02` (64B max), Bulk IN `0x82` (64B max) |
| Power | Bus-powered, 500 mA, full-speed (12 Mb/s) |
| Serial | `030820250001`; firmware string reported over session: `ET219i2606R8` |
| Phone | iPhone 17 Pro Max, iOS 26.6, **not jailbroken** (and preferred to keep it that way) |
| Dev host | macOS ("shika"), Xcode, wireless deploy via `devicectl` over the network |
| Bench instruments | Apple Studio Display built-in camera (IR shows as faint purple); Arduino + KY-022 IR receiver module (activity LED + optional raw-timing serial dump) |

**Key hardware fact:** subclass `0xF0` + "iAP Interface" string = this is an Apple
**iAP2 (MFi) accessory**. On connect over USB it emits the iAP2 detect sequence
`FF 55 02 00 EE 10`. This is why the iOS path uses Apple's ExternalAccessory framework.

---

## 3. Transport Investigation (how we reach the device)

### 3.1 macOS enumeration
- Device appears in System Information as "Smart IR Blaster", `0x045C:0x0132`.
- Triggers the macOS "Allow accessory to connect?" prompt (Apple-silicon USB security).
- `ioreg` initially seemed to show an `AppleUSBHostHIDDevice` match, but `hidutil list`
  and `hid.enumerate()` (Python hidapi) **do not** list it → **no real HID interface**.
  The earlier match was metadata on the USB device node, not a HID interface.
- `pyusb`/libusb descriptor dump confirmed the single vendor interface + bulk IN/OUT above.

### 3.2 macOS raw-USB attempt (pyusb)
- Claimed the vendor interface, wrote the iAP2 detect echo `FF 55 02 00 EE 10`.
- Device replied with an **iAP2 link-layer SYN**:
  `FF 5A 00 1A 80 50 00 00 BD 01 05 04 00 07 D0 01 F4 0A 03 11 00 01 20 02 01 E8`
  - `FF 5A` = link packet sync, `00 1A` = length 26, `80` = SYN, then link params and
    two session definitions (control `11 00 01`, EA `20 02 01`). Header + payload
    checksums verified (2's complement of byte sums).
- **Conclusion:** to talk to this device from macOS we'd have to implement a full iAP2
  host stack (link SYN/ACK, identification, authentication, EA session). Doable but
  multi-evening, and iOS already implements all of it. **We pivoted to iOS.**

### 3.3 iOS path (chosen)
- Extracted the vendor iOS app's ExternalAccessory protocol string from its Info.plist:
  **`com.OCRUSTAR.protocol`** (vendor app bundle id `com.elksmart.remote`, app "Ocrustar").
- Built a custom SwiftUI app using `ExternalAccessory`:
  `EASession(accessory:forProtocol:"com.OCRUSTAR.protocol")`, using the session's
  input/output streams. iOS handles all iAP2 framing beneath the session; we operate
  at the vendor's application-protocol byte layer.
- Personal sideload with a free Apple developer account works (7-day expiry). Wireless
  build/deploy via `xcodebuild -destination generic/platform=iOS` + `devicectl install/launch`.
- **Result:** session opens reliably (green "Connected", firmware string read back).

---

## 4. Application Protocol (from Android APK decompilation)

The community repo `deadboy18/Ocrustar-USB-IR` documents the protocol (derived from the
Android app). We also decompiled the current Android APK ourselves with `jadx`
(`com.payne.okux.apk`), reading `com.esmart.ir.IROTG`, `com.esmart.ir.otg.UsbHostManager`,
and `com.esmart.ir.otg.f` (the encoder). Key facts:

### 4.1 Command markers (host → device, single bulk write of 4 repeated bytes)
| Command | Bytes |
|---|---|
| Auth (identify) | `FC FC FC FC` |
| Auth ack | `FA FA FA FA` |
| Serial number request | `FB FB FB FB` |
| Start learn | `FE FE FE FE` |
| Stop learn | `FD FD FD FD` |
| Transmit | `FF FF FF FF` + header + payload (chunked) |

### 4.2 PID → device-type table (from `HomeActivityKotlin.getCheckInterface()`)
Our PID `0x0132` is **explicitly whitelisted**, internal tag "306". (Others incl.
`0x02AA`="old"/d571, `0x0134`="5s", etc.) Transmit-encoding branch is chosen by
`getDeviceIdentify()` which is one of `d571` (Huffman), `d552`/`d32X035`/`d552_old`
(raw WAVZip), or `unkown`.

### 4.3 Auth / identity (Android `UsbHostManager`)
- On connect the Android app immediately writes `FC FC FC FC` and starts a **continuous
  background read thread** (`CommunicationRunnable.run`, ~10 Hz `bulkTransfer` reads).
- The read thread parses replies by leading bytes:
  - `FC FC FC FC` + `[02 AA]` or `[70 01]` → sets `deviceIdentify` (d571/d552…).
  - `FA FA FA FA` + version bytes → identity/version.
  - `FB FB FB FB …` → serial number.
  - `FE FE FE FE [len_hi][len_lo] …` → learned IR data.
- **Transmit is gated:** `sendIRDataToExternalDevice()` returns early unless
  `getDeviceIdentify()` ∈ {d571, d552, d32X035, d552_old}. If identity is `unkown`,
  the app does not transmit.

### 4.4 Learn data format
`FE FE FE FE [len_hi][len_lo] [data...]`. Data decodes to timings via run-length:
```
for each byte b:
    if b < 255:  emit timing = b*16 + carry;  carry = 0
    if b == 255: carry += 4080  (continuation; no emit)
```
Timings are little-endian 32-bit µs values.

### 4.5 Transmit encoding pipeline (raw / d552 path — our device)
1. **WAVZip** compression of the mark/space timing list (`com.esmart.ir.otg.f.a()`):
   - Group into (mark, space) pairs; count frequencies (LinkedHashMap, first-seen order).
   - If ≥2 unique pairs: take the **two most frequent** (`dVar2`=most, `dVar3`=second).
     A tie/normalization swap compares `(mark+space)` sums (unsigned) and may swap them.
   - Substitute in the stream: `dVar2 → 0`, `dVar3 → 1`, all other pairs → raw
     `mark, space` values.
   - **Value encoders (two variants):**
     - *Stream encoder:* `0/1` literal; `2..2032` → `round(v/16.0 + 0.5)` single byte;
       `>2032` → LEB128-like (7 data bits/byte, MSB=continuation).
     - *Pair-definition encoder (`f.a(int)` static):* same, **but** if an output byte
       equals `0xFF` it is replaced with `0xFE`.
   - Output assembly: `[enc(pair1.mark)] [enc(pair1.space)] [enc(pair0.mark)]
     [enc(pair0.space)] FF FF FF [stream...]`, where pair0=dVar2 (value 0),
     pair1=dVar3 (value 1). The 4 pair-def bytes use the pair-definition encoder.
2. **(d571 only)** Huffman on top — NOT used for our device.
3. **Header prepend** (`IROTG`): after `FF FF FF FF`, five bytes are
   `~reverseBits(freq_b1) ~reverseBits(freq_b2) ~reverseBits(freq_b0)
   ~reverseBits(len_hi) ~reverseBits(len_lo)`, where `freq_adj = frequency + 0x7FFFF`
   (default frequency 38000). `reverseBits` = bit-reverse a byte; then bitwise NOT.
4. **Chunking:** split full frame into 62-byte chunks. A full 62B chunk gets a trailing
   checksum byte (→63B): `sum = Σ chunk bytes; combined = (sum & 0xF0) | ((sum>>8) & 0x0F);
   checksum = ~reverseBits(combined)`. Final partial chunk gets **no** checksum.
5. **Delivery (Android):** each chunk sent via `bulkTransfer` on a 2 ms timer. NOTE: the
   actual USB write in `write2` sends `this.l.u` (the pending byte list) in one
   `bulkTransfer` per chunk.

---

## 5. Custom iOS App — what it implements

- `EASession` open on `com.OCRUSTAR.protocol`; input/output stream delegate.
- Buttons: Auth (`FC×4`), Auth2 (`FA×4`), Start Learn (`FE×4`), Stop (`FD×4`),
  Transmit (WAVZip path), (earlier also a Huffman button, now redundant).
- Learn decode implemented per §4.4 — **verified correct** (see §6).
- Transmit encoder implemented per §4.5. After finding bugs (see §6) it was rewritten as
  a faithful port of `com.esmart.ir.otg.f.a()`, including the two distinct value
  encoders and the `0xFF→0xFE` rule on pair-definition bytes only.
- Writes: 4-byte commands sent as single atomic stream writes; transmit chunked with a
  configurable inter-chunk gap (tested 2 ms and ~30 ms).
- Added: auto-auth on connect + a continuous 20 Hz read-poll (mimicking the Android read
  thread) to try to catch the auth reply that event-driven stream callbacks might miss.

---

## 6. Experiments & Results (chronological)

### E1 — Transport identification ✅
Determined the device is an iAP2 accessory (subclass 0xF0, detect `FF 55 02 00 EE 10`,
link SYN over pyusb). iOS ExternalAccessory is the correct/only practical path.

### E2 — EASession connect ✅
Custom app opens the session; must beat the vendor app to the session (iOS routes the
"would like to communicate" prompt to whichever app grabs it; killing the vendor app +
foregrounding ours yields the session). Green "Connected", firmware `ET219i2606R8` read.

### E3 — Learn ✅ (the solved half)
- Sequence: Start Learn (`FE×4`) → device replies `FF FF FF FF` (ack) → press physical
  remote at dongle window → device streams `FE FE FE FE [len][len] [data…]`.
- Example capture (turntable remote): decoded to
  `9072, 4464, 608, 512, 608, 512, …` — a **clean NEC frame** (9ms/4.5ms leader, 560µs
  bit timings). Decode confirmed correct.
- Note: early "garbage" captures (`1056,0,96,0,16,0,…`) were **noise** (remote not
  aimed at the window); real presses give proper NEC timings. Always verify the first
  numbers look like ~9000/4500 before trusting a capture.

### E4 — Transmit attempts ❌ (the open problem)
Multiple encodings tried; **in every case the dongle's IR LED does not fire**:
- **Raw replay** (resend the device's own learn payload wrapped in a TX header): fails.
  Later proven categorically wrong — learn bytes (RLE timing bytes) ≠ transmit payload
  (WAVZip). Different encodings; can't round-trip directly.
- **WAVZip (first implementation):** fails. Later found buggy (pair selection by
  duration instead of frequency; wrong `0xFF→0xFE` handling).
- **Huffman path:** fails (also, not applicable — our device is the raw/d552 tag "306").
- **WAVZip (faithful port of `f.a()`):** produces a pair-definition header
  (`26 67 26 20 …`) that **byte-matches the device's own learn-capture output** for the
  same code. Encoding now provably correct. **Still no LED.**
- Chunk gap varied (2 ms vs 30 ms): no change.

### E5 — Emission verification (the decisive negative) ❗
- **Camera test:** vendor app transmit → visible purple flash on the Studio Display
  camera. Our transmit → no flash.
- **KY-022 receiver test** (more sensitive, reports activity):
  - Physical remote → KY-022 activity LED fires. ✅ (baseline works)
  - **Vendor app** transmit via dongle → KY-022 activity LED fires. ✅ (dongle can be
    driven; receiver hears it)
  - **Our app** transmit (WAVZip and Huffman) → KY-022 **dark**. ❌
- **Conclusion:** our transmit frames are **rejected at the firmware** — the LED is
  never driven. This is NOT an aim/distance/frequency/encoding-content issue at the
  emission stage; the device simply doesn't emit for our command.

### E6 — Auth / identity handshake ❌ (leading hypothesis for the block)
- We send `FC FC FC FC`; **we never observe any reply** (`<-`), across many attempts,
  including with a continuous 20 Hz read-poll running.
- Sometimes ~20-24 s after activity the EA session disconnects on its own.
- Android gates transmit on `deviceIdentify` being set, and identity is set **only** by
  parsing the `FC`/`FA` auth reply in its continuous read loop (§4.3).
- **Hypothesis:** the iOS/iAP2 firmware does not answer the vendor `FC FC FC FC` auth
  (that handshake may be Android-USB-only; on iOS, identity/authorization is established
  by Apple's iAP2/MFi layer). If the firmware still internally requires a "known device"
  state to transmit and that state is never reached on our session, transmit stays gated
  regardless of payload correctness.

---

### E7 — Contiguous ExternalAccessory transmit ✅ (solution)

The iOS writer was changed to a lossless queue that retains unwritten bytes, honors
partial writes, waits for `.hasSpaceAvailable`, and advances only by the count returned
from `OutputStream.write()`.

The verified WAVZip payload and header were then sent as one contiguous 93-byte EA
application frame, without Android's 62-byte fragmentation or checksum bytes:

```
FF FF FF FF [mangled frequency ×3] [mangled length ×2] [WAVZip payload]
```

The stream accepted `93/93` bytes, the dongle returned `FF FF FF FF`, the KY-022
detected IR, and the target appliance responded. This proves that the encoder and
header were correct; Android raw-USB transfer framing had been incorrectly inserted
inside the iAP2 application stream.

A second diagnostic bug was also found: echoing `FA×4` in response to every
`FA FA FA FA [version...]` reply creates an ACK loop. PID 306's reply should be logged,
not answered with another `FA`.

---

## 7. Final Protocol Model

There is no demonstrated firmware authorization gate. Android's `deviceIdentify` check
is an SDK-side early return used to choose the encoder, not evidence of firmware access
control.

| Transport | Application-frame delivery |
|---|---|
| Android raw USB | Split into 62-byte blocks; checksum each full block |
| iOS iAP2 / `EASession` | Queue the complete frame contiguously; no USB block checksums |

`EASession` is a stream. Output code must handle partial writes and input code must not
assume that read callbacks correspond to USB or application packet boundaries.

---

## 8. Result

No Android phone, jailbreak, protocol analyzer, or vendor-app traffic capture was
required. The custom app learns codes, tests them, stores named commands persistently,
replays them with the contiguous EA path, and deletes them. Diagnostics remain available
behind a disclosure panel, and deterministic protocol golden-vector checks run at startup.

---

## 9. Reference: Verified Byte-Level Facts

- Device learn-capture payload (example) contained pair-definition bytes and stream
  matching our re-encoder output `26 67 26 20 FF FF FF …` (NEC one/zero pairs
  (608,1648)=`26 67`, (608,512)=`26 20`).
- Header for 38 kHz: `freq_adj = 38000 + 524287 = 562287 = 0x089457`;
  `freq_b0=0x57, b1=0x94, b2=0x08`; emitted (per §4.5 step 3) as
  `~reverseBits(0x94) ~reverseBits(0x08) ~reverseBits(0x57) ~reverseBits(len_hi)
  ~reverseBits(len_lo)`. Observed TX chunk header bytes: `FF FF FF FF D6 EF 09 FF …`
  (consistent with this scheme).
- iAP2 link SYN from device (macOS pyusb):
  `FF 5A 00 1A 80 50 00 00 BD 01 05 04 00 07 D0 01 F4 0A 03 11 00 01 20 02 01 E8`.
- Detect sequence emitted by device on connect: `FF 55 02 00 EE 10`.

---

*Prepared for expert consultation. The learn path is complete and verified; the transmit
path is blocked at firmware-level acceptance despite a byte-faithful encoder, with the
leading suspects being an iOS-side identity/authorization gate and/or an iOS-specific
transmit framing not visible without capturing the vendor iOS app's EA session traffic.*
