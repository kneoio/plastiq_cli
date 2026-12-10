# plastiq

A command line player for your Mixpla songs and local music, with mixed transitions.

## Download

Get the file for your system from the [latest release](../../releases/latest):

| System | File |
|---|---|
| Windows | `plastiq-windows-x86_64.msi` (installer, adds plastiq to PATH), `plastiq-windows-x86_64.exe`, `.zip` |
| Ubuntu / Debian | `plastiq_<version>_amd64.deb`, `plastiq_<version>_arm64.deb` (`sudo apt install ./file.deb`) |
| Linux | `plastiq-linux-x86_64.tar.gz`, `plastiq-linux-aarch64.tar.gz` |
| macOS | `plastiq-macos-arm64.tar.gz`, `plastiq-macos-x86_64.tar.gz` |

Then run `plastiq` in a terminal.

- Windows: the files are not signed. If SmartScreen warns, click "More info", then "Run anyway".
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

On macOS, build it this way; the binary is `zig-out/bin/plastiq`.
