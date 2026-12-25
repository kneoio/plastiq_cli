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
plastiq                choose your Mixpla songs, a folder or a vibe
plastiq play <folder>  play a folder or file
plastiq help           all commands
```

## Vibe

Pick "Vibe" on the "Choose source" screen (`o` while playing). Describe the mood, the music and the moments; the DJ answers with what to add, or with the vibe it found: who the DJ is, whether it is public or personal, its length, music and fields, which you can change before starting. "DJ calls you" is the name the DJ uses for you. Started vibes are saved and start again with one enter (`ctrl+d` removes one). This needs sign-in.

While the vibe runs the screen shows its status, the song with its genres, and your chat with the DJ: ask for the agenda or for changes there. `ctrl+p` pauses and resumes the vibe on the server, `ctrl+s` stops it for good, `pgup`/`pgdn` scroll the chat, `esc` leaves it running without sound. The sound needs `ffmpeg`; on Windows `ctrl+f` installs it with winget when it is missing.

While playing music: space pause, n/p skip, left/right seek, up/down volume, s shuffle, r repeat, m mixing, q quit.

## Build

Needs [Zig 0.17.1](https://ziglang.org/download/). No other downloads.

```
zig build -Doptimize=ReleaseSafe
```

On macOS, build it this way; the binary is `zig-out/bin/plastiq`.
