# IR Remote JSON Export Format

Exports use schema `com.productninja.ir-remote-export`, version `1`. A single JSON file
contains all remotes and is independent of the app's local storage.

Each remote contains:

- `name` and optional `deviceDescription`
- at most one JPEG photo as standard base64 in `photoJPEGBase64`
- a `buttons` array

Each button contains a human-readable `name`, `frequency` in hertz, and `timings` in
microseconds. Timings alternate IR mark, space, mark, space, beginning with a mark.
This is a common raw-IR representation and is sufficient to replay the signal using a
transmitter that accepts pulse timings. For this Ocrustar PID 0x0132 accessory, pass the
timings through the documented WAVZip encoder and send the resulting application frame
contiguously over `EASession`.

The Gemini API key is stored separately in the iOS Keychain and is never exported.
