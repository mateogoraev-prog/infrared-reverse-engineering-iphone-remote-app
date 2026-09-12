# ELKSMART USB-C IR Blaster, reverse engineered

A ¥876 USB-C infrared blaster ships with a vendor iOS app and no documentation.
This is the protocol, worked out from scratch, and **IRDongleLab**: a replacement
iOS app that learns a code from a physical remote and transmits it back.

**Status: solved end to end.** Learn and transmit both work from the custom app,
including persistent named commands.

**→ [Read the full write-up](elksmart_ir_reverse_engineering.md)**

<p align="center">
  <img src="docs/images/aliexpress-listing.png" width="860"
       alt="The AliExpress listing for a USB-C smart IR blaster dongle, with the two dongle variants outlined in a blue box.">
  <br>
  <em>The device, boxed in blue.
  <a href="https://www.aliexpress.us/item/3256812241703986.html">Type-C Smart IR Blaster</a>,
  USB `045C:0132`, sold under several names across the Ocrustar family.</em>
</p>

## The finding

The dongle speaks iAP2, not raw USB, and that distinction is the whole problem.

The Android app fragments its payload into 62-byte chunks and appends checksum
bytes, because on Android it is talking to the device over raw USB and has to do
its own transport framing. Reproducing that on iOS **breaks it**. Over an
`EASession` the complete application frame must be written contiguously and iOS
performs the iAP2 packetization itself. Copying the Android framing means
packetizing something that is already packetized.

That one sentence is the difference between a dongle that ignores you and a
dongle that works.

## What is in here

| Path | What it is |
|---|---|
| [`elksmart_ir_reverse_engineering.md`](elksmart_ir_reverse_engineering.md) | The full write-up: USB descriptors, the iAP2 session, frame layout, learn and transmit flows, and the dead ends. |
| [`app/`](app/) | **IRDongleLab**, the replacement iOS app. SwiftUI, ExternalAccessory, no third-party packages. |
| [`app/Core.swift`](app/IRDongleLab/Core.swift) | Session handling, frame construction, Keychain-backed key storage. |
| [`app/REMOTE_EXPORT_FORMAT.md`](app/REMOTE_EXPORT_FORMAT.md) | The on-disk format for a saved remote. |
| [`docs/irdongle_diagnostics.log`](docs/irdongle_diagnostics.log) | A real session capture, kept as evidence for the claims in the write-up. |
| `app/deploy.sh` | Paranoid build, install and launch over the network via `devicectl`. Stops at the first failure and says what broke. |

## How the protocol was worked out

The vendor's Android app was the reference. Its APK
(`Ocrustar remote control 7.2.6`, obtained from APKPure) was decompiled and read
to understand the frame layout and the command set, then every conclusion was
checked against the physical device from the iOS side.

**The APK and the decompiled vendor sources are not in this repository.** They
are not mine to redistribute. What is here is the protocol description written
from the analysis, and original code that implements it. Anyone wanting to repeat
the work can obtain the same APK themselves.

Bench verification used an Apple Studio Display camera (IR shows as faint purple)
and an Arduino with a KY-022 receiver for raw timing dumps, because "did it
actually emit anything" is otherwise unanswerable.

## The part that does not work well

The app has an optional feature that photographs a physical remote and asks
Gemini to find the buttons, so a learned code can be labelled without typing.
Here is what the detector actually returned on a real photo:

<p align="center">
  <img src="docs/images/contact_sheet.jpg" width="440"
       alt="A contact sheet of cropped image regions. Five show real remote-control button glyphs; nine are crops of wood grain from the desk surface.">
  <br>
  <em>Five real buttons. Nine crops of the desk.</em>
</p>

It finds the glyphs, but it also finds buttons in the timber the remote is
sitting on, with no less confidence. Kept in because a contact sheet of the
failure mode says more about where this sits than a hand-picked success case
would, and because the rest of the app does not depend on it.

## Building it

```
cd app
DEVICE_UUID=<your device UUID> ./deploy.sh
```

Set `DEVELOPMENT_TEAM` in `IRDongleLab.xcodeproj/project.pbxproj` to your own
Apple team ID first; it ships as `REPLACEME`. The device UUID likewise ships as a
placeholder. Nothing in this repo will build against my signing identity, by
design.

The optional remote-photo-to-buttons feature calls Gemini and needs an API key,
which the app stores in the Keychain. No key is committed here, and the app runs
fine without one.

## Rights

Original work published for reference: the write-up, IRDongleLab and the scripts.

The device, its firmware, the vendor applications and the Ocrustar and ELKSMART
names belong to their owners. Nothing vendor-supplied is redistributed here. This
was a personal interoperability exercise on hardware I bought, to make it work
with software I control.
