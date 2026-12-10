# plastiq

A command line player for your Mixpla songs and local music, with mixed transitions.

## Download

Get the file for your system from the [latest release](../../releases/latest):

| System | File |
|---|---|
| Windows | `plastiq-windows-x86_64.zip` |
| macOS (Apple silicon) | `plastiq-macos-arm64.tar.gz` |
| macOS (Intel) | `plastiq-macos-x86_64.tar.gz` |
| Linux (x86_64) | `plastiq-linux-x86_64.tar.gz` |
| Linux (ARM64) | `plastiq-linux-aarch64.tar.gz` |

Unpack it and run `plastiq` in a terminal.

- macOS: the first run may be blocked because the file is not signed. Run `xattr -d com.apple.quarantine plastiq` once.
- Linux: sound needs ALSA or PulseAudio on the system. Songs in formats it cannot read are decoded with `ffmpeg` if installed.

## Use

```
plastiq login          sign in once
plastiq                play your Mixpla songs, mixed
plastiq play <folder>  play a folder or file
plastiq help           all commands
```

While playing: space pause, n/p skip, left/right seek, up/down volume, s shuffle, r repeat, m mixing, q quit.

## Build

Needs [Zig 0.17.1](https://ziglang.org/download/). No other downloads.

```
zig build -Doptimize=ReleaseSafe
```
