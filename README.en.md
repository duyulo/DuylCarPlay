# DuylCarPlay

**English** · [简体中文](README.md) · [Project & protocol notes](DUYLCARPLAY.md) · [Build from source](SOURCE-BUILD.md) · [Changelog](CHANGELOG.md)

DuylCarPlay is Duyl's personal iPhone-direct CarPlay app: no dongle, no relay box. The iPhone itself acts as both the wireless-CarPlay head unit and the Baidu CarLife phone side, sending the CarPlay picture over wired USB into a factory head unit that only supports wired Baidu CarLife.

Target head unit: 11th-generation Honda Civic (Alpine head unit `01.000.330`), wired Baidu CarLife only, data port = left front USB. Current version **1.7.2 (build 62)**, bundle ID `com.duyl.carplay`.

> Personal experimental project, not a general-purpose CarPlay adapter; other cars/head units are not supported. Based on [xmz28/CarWithin](https://github.com/xmz28/CarWithin) (AGPL-3.0-only); the wired CarLife session layer is ported/calibrated against three implementations proven in the real car: Baidu CarLife, OpenXPlay, and Crelay.

## How it works

```
iPhone joins a Wi-Fi network (a dashcam hotspot is fine; no internet needed,
mobile data keeps working)
        │  wireless CarPlay session starts on-device (Wi-Fi only convinces
        │  iOS to start wireless CarPlay)
        ▼
DuylCarPlay receives the CarPlay video / touch
        │  wired USB to the head unit, ExternalAccessory protocol
        │  com.baidu.CarLifeVehicleProtocol, self-implemented MFiSAP / iAP2
        │  accessory authentication, then wired Baidu CarLife protocol
        ▼
Civic head unit opens Baidu CarLife → shows CarPlay, touch goes back
```

Key points:

- **Data goes over USB; the head unit never joins Wi-Fi.** Wi-Fi only makes the phone-side wireless CarPlay session possible; video and touch ride the wired CarLife channel.
- **Audio**: CarLife carries no audio; sound stays on the iPhone and reaches the car over Bluetooth (Bluetooth/PCM audio is experimental).
- **MFi identity**: accessory authentication needs an MFi identity set (`certificate.p7b` + `leaf.cer` + `private.x963`). Identity files are never committed: CI injects them from GitHub Actions secrets into `App/BundledIdentity/`, or they can be imported into the keychain via file sharing (`Documents/IdentityImport`). Without a valid identity, real-car sessions cannot start.

## Current state

- **Inner-header type field solved**: the second field of the CarLife inner header is a type, not a timestamp — reply frames (MATCH etc.) use `type=2`, proactive frames `type=3` (exceptions: metadata `0`, FEATURE_CONFIG `1`, AUTHEN_RESULT `2`). It was previously always `0`, so the head unit only repeated its version frame (98305) and never advanced the handshake; with the correct types the handshake proceeds. See [DUYLCARPLAY.md](DUYLCARPLAY.md).
- **Three session layers**: Baidu CarLife / OpenXPlay / Crelay session-layer implementations are built in. Switch manually for comparison (Settings → session layer; switching turns the auto-matrix off, takes effect after restart), or let the auto-matrix walk the combinations and stop on a hit. Auto-matrix and debug mode default on; the first three matrix entries are the three session layers, followed by Baidu control entries and the legacy 91-combination matrix (99 total).
- 1.7.1 added the 98307/98343 fallback (FG+MODULE once per handshake round); 1.7.2 added the statistic chain and the DATA_SUBSCRIBE (0x18043) reply.
- Every release is self-verified first with a simulated head-unit full handshake plus IPA checks (bundle ID / version / identity set); only then does it go to the real car. A simulation pass is not a real-car pass — the head-unit log decides.

## Usage

1. **Install**: sideload-sign the IPA (CI produces an unsigned build; see [SOURCE-BUILD.md](SOURCE-BUILD.md)). Keep the same bundle ID on updates to preserve Wi-Fi presets and settings.
2. **Join Wi-Fi**: join the dashcam (or any) Wi-Fi hotspot; mobile data stays usable. Save that Wi-Fi as a preset in the app ("Wi-Fi & network"); the home screen shows preset consistency.
3. **Plug in USB**: use the **left** front USB port of the Civic (the data port; the right one is charge-only).
4. **Pick the output**: Settings → current output → **CarLife wired (USB)** (first menu item, the default).
5. **Start**: tap "Start CarPlay", then open Baidu CarLife on the head unit. Once the handshake advances, the head unit shows CarPlay with touch.
6. **Logs**: debug mode is on by default and the home screen shows matrix progress; export the diagnostic log when something stalls — it records each combination's parameters, head-unit command IDs, and the hit marker.

Common stalls:

- Head unit repeats the version frame, no picture: session-layer/type issue — check the auto-matrix is running or switch session layers manually. Don't touch Wi-Fi; the data is not on Wi-Fi.
- Nothing on plug-in: confirm the left data port and a data-capable cable before changing settings.
- CarPlay won't start: confirm the iPhone joined Wi-Fi and the preset matches; without the wireless CarPlay session there is no picture to send.

## Build

GitHub Actions (`xcode-27` runner) builds the unsigned IPA, injecting the identity set from secrets. Local builds and identity import: [SOURCE-BUILD.md](SOURCE-BUILD.md).

## License

AGPL-3.0-only; see [LICENSE](LICENSE). Third-party components and origins: [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt), `LICENSES/`, `ThirdParty/`, and the `*-LICENSE.txt` files in `App/`. Private self-testing; external distribution or network service requires corresponding source under the AGPL.
