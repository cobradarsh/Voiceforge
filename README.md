# VoiceForge

Open-source live voice changer for iPhone calls (jailbroken, roothide or rootless, iOS 15+).
Written from scratch; it shares no code with VoiceChanger XS.

## Voices

| Voice | Pitch | Formant | Notes |
|---|---|---|---|
| Normal (Off) | 1.00 | 1.00 | pass-through |
| Female | 1.85 | 1.10 | feminine: softened 1.8 kHz band, added air and light breathiness |
| Young Female | 2.05 | 1.14 | light, bright young woman |
| Mature Female | 1.65 | 1.06 | fuller middle-aged woman |
| Senior Female | 1.45 | 1.03 | older woman: lower, breathier, with a slow vocal tremor |
| Deep Narrator | 0.82 | 0.90 | ~3.5 semitones down, +5 dB warmth at 180 Hz |
| Dark Lord | 0.62 | 0.75 | monster voice |
| Tenor | 0.80 | 0.80 | classic pitch-down |
| Smurf | 1.60 | 1.60 | classic pitch-up |
| Chipmunk | 2.20 | 2.20 | classic pitch-up |
| Custom | slider | slider | 0.5 – 2.5 each |

*Pitch* is the note you speak at. *Formant* is the resonance of the vocal tract, which is
what makes a voice sound like a different-sized person. The engine moves them independently,
so Female sounds like a woman's voice rather than a sped-up man's.

Listen to every preset applied to a sample voice in [`samples/`](samples/).

## Build

There's no Mac needed. Push this folder to a GitHub repository, and the **Build** workflow
(Actions tab) produces two packages as downloadable artifacts:

- `VoiceForge-roothide` — install this one on roothide (Dopamine roothide).
- `VoiceForge-rootless` — for rootless jailbreaks, or convert it with RootHide Patcher if the roothide build fails.

With Theos installed locally: `make package FINALPACKAGE=1` (roothide by default,
`THEOS_PACKAGE_SCHEME=rootless` for rootless).

## Install & use

1. **Uninstall VoiceChanger XS first** (both hook the call audio; the package conflicts with it).
2. Install the `.deb` in Sileo/Zebra, then respring. Installing restarts `audiomxd` automatically.
3. Settings → VoiceForge → pick a **Voice**. It applies to your microphone while a call is active
   and can be changed mid-call.

### Unknown numbers

With **Auto voice for unknown numbers** on (default), a call with a number that is not in your
Contacts starts with the **Default voice for unknown numbers** (Settings, default Female), and the voice
is switched off again when that call ends; a call with a saved contact starts with the voice off. Either can be changed during the call from the
button. The caller is identified through the system's call centre; if it cannot be identified at
the moment the call starts, the current voice is left unchanged.

### In-call button

During **any** call, cellular or VoIP (WhatsApp, FaceTime, etc.), a purple **VoiceForge** pill
floats on the screen showing the current voice. It is drawn by a system overlay, so it appears
over the app you are calling in. Drag it anywhere. Tap it for the voice menu: Off, Female,
Narrator, Dark Lord, Tenor, Smurf, Chipmunk and Custom. **Custom** opens the pitch grid
(0.7 - 2.0) for fine-tuning; formants follow the pitch automatically. Turn the button off with
Settings -> VoiceForge -> In-call button.

If [CallHider](https://github.com/cobradarsh/CallHider) is installed, the pill is not shown for a
call from a caller CallHider hides. An incoming call's pill appears once the system has named the
caller (normally a fraction of a second, at most two seconds), so a hidden caller never flashes it.

## Finding the call audio path (first-time setup)

**On iOS 15-18 the call mic audio runs through a chain of audio-effect units in `mediaserverd`**, not
through a voice-processing I/O unit. VoiceForge's auto target is the `egt3` stage in that uplink chain (confirmed on an iPhone 14 Pro Max,
iOS 16.5). If your voice still doesn't change, open the diagnostics file, find a mono
`float32` unit while `audio-inCall=1`, and set **Target** to it, e.g. `multi:egt3:0`, `process:vlc2:0`, `process:nnet:0`, or `process:firf:0`. The Target field applies live, with no reinstall.

VoiceForge writes `/var/mobile/Documents/VoiceForge-diagnostics.txt` (open it in Filza). It always
records whether the audio server loaded the tweak and could read the settings, what SpringBoard
published, and when processing starts. With **Discovery logging** on, it also lists every audio unit
the audio server uses **during calls** (refreshed when the call or its route changes). Turn Discovery
logging on, make a short call while talking, then share that file to find the right target.

Outside calls the hooks do nothing at all, so the camera, music and recording apps are never touched.

Apple doesn't document which audio unit carries the uplink (your voice) during a cellular call,
and it differs between iOS versions. VoiceForge hooks the public AudioToolbox entry points and
defaults to the microphone side of the voice-processing I/O unit (`render:vpio:1`). If the voice
doesn't change on a call:

1. Settings → VoiceForge → turn on **Discovery logging**, pick any voice other than Normal.
2. Stream the device log while making a short call and saying a few words:
   - Windows/macOS/Linux with [libimobiledevice](https://libimobiledevice.org): `idevicesyslog -m VoiceForge`
   - on the device (Sileo package `oslog`): `oslog | grep VoiceForge`
3. You'll see lines like
   `VoiceForge: seen fn=process unit=0x… comp=aufx/vp4 /appl bus=0 frames=480 fmt=lpcm 24000Hz ch=1 … inCall=1`.
   Lines with `inCall=1` and a mono 8–48 kHz format are the candidates.
4. Put the candidate into **Target** as `fn:subtype:bus`, e.g. `process:vp4 :0` (the subtype is
   always 4 characters; keep trailing spaces), and test again. `MATCH` in the log shows what is being processed.

The **Process outside calls** switch applies the voice without a call, for quick tests. Leave it off
normally: while it is on, the hooks also run for the camera and recording apps.

## Layout

- `VFDSP.c/.h` — portable C engine: streaming TD-PSOLA pitch shifter (YIN pitch tracking,
  pitch-synchronous grains) with formant control by grain resampling, low-shelf and soft limiter.
  Keeps the voice periodic and natural; ~43 ms latency, ~2% of a core at 24 kHz. No allocation
  while processing.
- `Tweak.x` — SpringBoard side (settings + CallKit call state → `notify(3)` state word) and
  audio-server side (AudioToolbox hooks, format conversion, per-unit engines).
- `layout/Library/PreferenceLoader/Preferences/VoiceForge.plist` — the Settings pane.
- `test/vftest.c` — desktop test: `cc -O2 -o vftest VFDSP.c test/vftest.c -lm && ./vftest in.wav outdir`.
