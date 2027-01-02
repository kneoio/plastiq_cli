# plastiq

A command line player for your Mixpla songs and local music, with mixed transitions.

## Download

Get the file for your system from the [latest release](../../releases/latest):

| System | File |
|---|---|
| Windows | `plastiq-windows-x86_64-setup.exe` (installer); or the bare `.exe` or `.zip` |
| Ubuntu / Debian | `plastiq_<version>_amd64.deb` (`sudo apt install ./file.deb`) |
| macOS | `plastiq-macos-arm64.tar.gz`, `plastiq-macos-x86_64.tar.gz` |

Then run `plastiq` in a terminal.

- Windows: the files are not signed. If SmartScreen warns, click "More info", then "Run anyway".
- Linux: sound needs ALSA or PulseAudio on the system. Songs in formats it cannot read are decoded with `ffmpeg` if installed.

## Use

```
plastiq login          sign in once
plastiq                choose your Mixpla songs, a folder or a vibe
plastiq play <folder>  play a folder or file
plastiq help           all commands
```

## Vibe

Pick "Vibe" on the "Choose source" screen (`o` while playing). Describe the mood, the music and the moments; the DJ answers with what to add, or with the vibe it found: who the DJ is, whether it is public or personal, its length, music and fields, which you can change before starting. "DJ calls you" is the name the DJ uses for you. Started vibes are saved and start again with one enter (`ctrl+d` removes one). This needs sign-in.

While the vibe runs the screen shows its status and the song with its genres. The labels beside the DJ's name are the languages that DJ speaks. Below, it lists what was decided for the vibe: your wish, the vibe detected, its fields and the music. This is kept on this computer, so a vibe started elsewhere does not show it. `space` or `ctrl+p` pauses and resumes the vibe on the server, `ctrl+s` stops it for good, `esc` leaves it running without sound. `up`/`down` set the volume, `e` opens the equalizer (both shared with the player), `o` goes to "Choose source", `l` shows the log and `q` quits. The server ends a vibe two minutes after nobody listens. The "Vibe" bar is how far the whole vibe is and how long it lasts, which the DJ may still change. The "Buffer" bar is the sound downloaded and not yet heard. Music that was playing pauses while the Vibe screen is open. The sound needs `ffmpeg`; on Windows `ctrl+f` installs it with winget when it is missing.

While a vibe runs you can send it a phone's GPS reading, for vibes that use it (a wish such as "I'm traveling from Lisbon to Leiria"): `t` types `lat lon speed`, `g` runs a built-in drive from Lisbon to Leiria, `f` runs it 1, 5 or 10 times faster. The reading is sent every 20 seconds while the running vibe is on the screen. During the drive the "Trip" bar shows how far along the route you are and the nearest town.

While playing music: space pause, n/p skip, left/right seek, up/down volume, s shuffle, r repeat, m mixing, q quit.

## Build

Needs [Zig 0.17.1](https://ziglang.org/download/). No other downloads.

```
zig build -Doptimize=ReleaseSafe
```

On macOS, build it this way; the binary is `zig-out/bin/plastiq`.
