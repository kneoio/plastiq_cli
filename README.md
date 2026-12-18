# plastiq

A command line player for your Mixpla songs and local music, with mixed transitions.

## Download

Get the file for your system from the [latest release](../../releases/latest):

| System | File |
|---|---|
| Windows | `plastiq-windows-x86_64.exe` (one file, no installer), or the `.zip` |
| Ubuntu / Debian | `plastiq_<version>_amd64.deb` (`sudo apt install ./file.deb`) |
| macOS | `plastiq-macos-arm64.tar.gz`, `plastiq-macos-x86_64.tar.gz` |

Then run `plastiq` in a terminal.

- Windows: the files are not signed. If SmartScreen warns, click "More info", then "Run anyway".
- Linux: sound needs ALSA or PulseAudio on the system. Songs in formats it cannot read are decoded with `ffmpeg` if installed.

## Use

```
plastiq login          sign in once
plastiq                choose your Mixpla songs, a folder or a party
plastiq play <folder>  play a folder or file
plastiq help           all commands
```

To start a party, pick a file on the "Choose source" screen (`o` while playing):

- A `.txt` file, marked `[script]`, holds what the party should be, in your words. The DJ assesses it first. If it accepts, the party starts with that DJ; if not, the reason is shown.
- A `.json` file, marked `[preset]`, holds the party script's slug and its values: `{"scriptSlug": "birthday-party", "djId": "...", "variables": {"age": "30"}}`. With a `djId` it is sent as it is. Without one, the DJ checks the values first and the party starts with that DJ.

Starting a party ends the one that was running. The party screen shows its status (warming up, running, finished), the party time, the current song and its genres and labels, read from the party playlist, and the stream URL. The party stream plays through `ffmpeg`, which must be installed; space pauses and `s` stops the party on the server. Going back keeps the party running but stops the sound. Both need sign-in. The files in [`presets/`](presets) use the English DJ Veenuo; the `test-*` ones have no `djId` and are meant to be refused.

While playing: space pause, n/p skip, left/right seek, up/down volume, s shuffle, r repeat, m mixing, q quit.

## Build

Needs [Zig 0.17.1](https://ziglang.org/download/). No other downloads.

```
zig build -Doptimize=ReleaseSafe
```

On macOS, build it this way; the binary is `zig-out/bin/plastiq`.
