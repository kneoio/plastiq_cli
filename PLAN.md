# Plastiq CLI (Zig) — Player Implementation Plan

Goal: a cross-platform terminal **player** (Linux first, then macOS and Windows) that plays local files and the user's Mixpla songs, with the app's server mixing between songs. It replaces the Android app for testing playback and mixing. The core is a library so a GUI can reuse it later.

Out of scope: radio stations, live streams, chat, upload, rating, equalizer, VU meter, skins, recording.

Source of truth: `kneoio/plastiq` (Flutter app). File paths below are in that repo. `kneoio/plastiq_cli` is empty today.

Scope decisions confirmed by the user (2026-12-10): local files play without sign-in; other formats via ffmpeg when installed; local songs are mixed via excerpts; library filter included; shuffle, repeat and mix chance included; export of a mixed playlist to WAV included.

---

## 1. Toolchain and dependencies

- Zig **0.16.0** (latest confirmed stable, 2026-04-13). Check https://ziglang.org/download/ first and use a newer stable release if there is one. Pin it in `build.zig.zon` (`.minimum_zig_version`) and CI.
- 0.16 has the new `std.Io` interface: write all I/O against it and pass `io` explicitly. Do not copy 0.14/0.15 examples unported.
- Dependencies via `zig fetch --save`, pinned by hash. All C code is compiled by `zig build`; no system packages.

| Need | Choice |
|---|---|
| HTTPS, multipart, JSON | `std.http.Client`, own multipart writer, `std.json` |
| Audio output | miniaudio (single header, playback device API only). ALSA/Pulse/PipeWire loaded at runtime on Linux, CoreAudio on macOS, WASAPI on Windows |
| Decode WAV / MP3 / FLAC | miniaudio's built-in decoders (dr_wav, dr_mp3, dr_flac) |
| Decode Ogg Opus | libopus + libopusfile + libogg (libopus via `allyourcodebase/opus`; libogg/libopusfile from xiph release tarballs, compiled in `build.zig`) |
| Encode Ogg Opus (excerpts, 2.6) | libopus encoder + libopusenc (xiph tarball, compiled in `build.zig`) |
| Other formats (m4a/aac, …) | Decode with `ffmpeg` if it is on PATH, using the app's exact command (2.4); otherwise report the file as unsupported and skip it |
| Resample to 44.1 kHz | miniaudio's resampler (`ma_resampler`) for natively decoded files |

## 2. Behaviour to port

### 2.1 Hosts (`lib/constants.dart.example`)

| Name | Value |
|---|---|
| Datanest | `https://mixpla.io/datanest` |
| Keycloak | `https://auth.semantyca.com/realms/mixpla/protocol/openid-connect` |
| Auth client id | `mixdeck_otp` |

Every request sends `User-Agent: Plastiq/1.0.0`.

### 2.2 Auth (`lib/services/auth_client.dart`, `lib/providers/session_provider.dart`)

Required for the Mixpla library and for mixing. Local files play without sign-in.

- Request code: `POST {datanest}/auth/otp/request` JSON `{"email": ...}`.
- Exchange: `POST {keycloak}/token` form `client_id=mixdeck_otp&grant_type=password&username={email}&otp={code}&scope=openid email profile`. 400/401 = rejected.
- Refresh: same endpoint, `grant_type=refresh_token&refresh_token=...`. 400/401 → clear session.
- Response: `access_token`, `refresh_token`, `expires_in` (s).
- After sign-in: `GET {datanest}/public/brands?page=1&size=1` with Bearer token (creates the account; ignore errors).
- Logout: `POST {keycloak}/logout` form `client_id`, `refresh_token`; clear locally even if it fails.
- Renew the access token when it expires within 30 s. Only the refresh token and username are persisted.

### 2.3 Mixpla library (`lib/services/cloud_api.dart`, `lib/services/cloud_store.dart`, `lib/models/cloud_tag.dart`, `lib/models/song_info.dart`)

All with `Authorization: Bearer {access}`.

- List: `GET {datanest}/public/soundfragments/available-soundfragments?page=N&size=100`. Payload at `payload.viewData` (or top-level `viewData`); pages up to `maxPage`. Skip entries with `source == "STREAM"` or empty `slugName`. Fields: `slugName`, `title`, `artist`, `genres`/`labels` (objects with `identifier`, `color`, `fontColor`), `addInfo` (analysis). De-duplicate by slug.
- Details: `GET {datanest}/public/soundfragments/{slug}` → `payload.docData`. `uploadedFiles[]` with `id`, `type`; prefer `type == "opus"`, else the first. Error if none.
- Download: `GET {datanest}/public/soundfragments/files/{slug}/{fileId}`, streamed to `{path}.{n}.part`, renamed when complete. Fail if 0 bytes or fewer than `Content-Length`.
- Cache: `{cache}/cloud/{trackId}`, plus `{path}.json` `{"durationUs": ...}`. LRU by mtime, limit 1 GiB; delete leftover `.part` files at start. Touch mtime when a cached song is used.
- SongInfo from analysis (`SongInfo.fromAnalysis`): `bpm`, `key`, `scale`, Camelot from key/scale (port `_camelot`), genre/style from `top_genres[0].genre` split on `---`, mood = highest of `moods` with score ≥ 0.5.
- Track ids: local `trackIdOf(path)`, Mixpla `"c" + trackIdOf(slug)`. `trackIdOf` is FNV-1a 32-bit over **UTF-16 code units** + `_` + length in code units (`lib/models/track.dart`). Port exactly.

### 2.4 Decoding to PCM (`lib/player/pcm.dart`, `lib/services/pcm_store.dart`)

- Everything plays as **44.1 kHz, stereo, s16le** raw PCM; frame = 4 bytes. Same format is used for excerpts and stitching, so server times map to exact samples (`samplesOf`/`durationOf` rounding as in `pcm.dart`).
- Decoded songs are cached as `{cache}/pcm/{trackId}.pcm` (keep a byte limit; LRU).
- ffmpeg fallback command (from `pcm_store.dart`): `ffmpeg -y -i IN -vn -map 0:a:0 -af aresample=44100:filter_size=64:cutoff=0.97 -ac 2 -c:a pcm_s16le -f s16le OUT`.
- Playback may start as soon as the first part is decoded; mixing waits for the whole song.

### 2.5 Mix request (`lib/services/mix_client.dart`, `lib/player/mix_transition.dart`)

- `POST {datanest}/public/mix/transition`, multipart, headers `Authorization: Bearer`, `X-Request-Id: {8 hex}`. Timeouts: connect 15 s, send/receive 5 min.
- Two Mixpla songs (by reference): fields `song_a`, `song_c` (slugs), `transition_only=true`, `format=wav`, `analyze_songs`.
- Otherwise (excerpts): `file_a`, `file_c` (files), `transition_only=true`, `format=wav`, `a_offset_sec`, `c_offset_sec` (3 decimals), `analyze_songs`.
- `analyze_songs` = `"a"` and/or `"c"` for songs whose SongInfo is not known yet, else empty.
- If by-reference answers 400 or 404, fall back to excerpts.
- Response body = clip audio. Header `x-mix-transition` JSON: `a_start_sec`, `duration_sec`, `c_resume_sec`, `strategy_name`, `decision.{by, heard, without_ai, reasons[]}`. Header `x-mix-analysis` JSON: `a`, `c` SongInfo. Missing header or empty body = failure.

### 2.6 Excerpts (`lib/services/excerpt_cutter.dart`)

- 40 s each, cut from the decoded PCM at whole seconds: tail starts at `max(0, ceil(samples/44100 - 40))`, head at 0.
- Encoded as Ogg Opus 192 kbit/s (`{id}_tail.ogg`, `{id}_head.ogg`), deleted after the request.

### 2.7 Stitching (`lib/player/stitch.dart`, `lib/services/clip_stitcher.dart`)

Decode the clip to PCM, then port `stitch()` exactly: `kMaxLag = 128`, `kEdge = 882`, match window 4096, `kMinMatch = 0.7`, the quiet rule, correlation search, cosine blend at both edges. Output `{key}.clip.wav`; new `aStart`, `duration`, `cResume` from the result. Run on a worker thread.

### 2.8 Transition manager (`lib/player/transition_manager.dart`)

- One worker, FIFO queue. Pair key `{aId}__{cId}`. Status pending/ready/failed; failed pairs retry after 30 s.
- Cache in `{cache}/mixes/`: `{key}.json` (MixTransition.toJson with `aStartUs`, `durationUs`, `cResumeUs`, `clipPath`, strategy, decision fields, infoA/infoC) and the clip WAV; reuse if the clip file exists.
- `keepOnly(pairs)` drops queued pairs that are no longer needed and cancels the running one.
- Learned SongInfo is remembered per track id (persist in `{state}/infos.json`).

### 2.9 Mix chance (`lib/player/mix_chance.dart`)

Default 0.7. A random number is drawn once per pair; the pair is mixed if it is below the chance. Forget draws starting from a song when it finishes; clear on a new queue.

### 2.10 Queue and plan (`lib/player/playlist_planner.dart`, `lib/player/local_player.dart`)

- Queue with shuffle (first song stays first, rest shuffled) and repeat off/all/one (`after`, `mixAfter`).
- Mixing is off by default; when on, request transitions for the next `kLookahead = 2` pairs from the current song.
- `planSegments` exactly: song from cursor to `aStart`, then clip, then next song from `cResume`; skip a transition if the cursor is within `kMinHead = 1 s` of `aStart`. `trackPositionOf`: first half of the clip counts as song A, second half as song C.
- A mix that arrives late only replaces segments that are still ahead (see `stitch_test.dart` "a mix that arrives late…").
- Previous restarts the song if position > 3 s. Songs that fail to load are skipped (up to 2 in a row, then pick one that is already local).
- Not needed in Zig: `chunk_planner.dart`, `kSeamGuard`, `kDecodeWait` (they work around just_audio/ExoPlayer). The Zig engine plays segments straight from PCM with sample-accurate joins.

### 2.11 Mix log (`lib/services/mix_log.dart`)

Port the log lines (Queued, Sending, Mix received in …, Decided by …, Stitched: shift …, Loaded …, FAILED …) with `HH:MM:SS` prefix. Keep the last 300 in memory and append to `{state}/mix.log`. Never log tokens or emails.

### 2.12 Song filter (`lib/utils/song_filter.dart`)

Filter the Mixpla list by tempo (slow < 100, medium < 120, fast, by rounded bpm), mood and genre. Within one kind values are alternatives; kinds combine with AND.

### 2.13 Export to WAV (new, not in the app)

- Same queue rules and item syntax as `play`; repeat is ignored (each song once).
- Mixing is always on for export; `--mix-chance` defaults to 1.0 (every pair mixed).
- Before rendering, request and wait for every transition (show progress). A pair whose mix fails is joined without a mix and reported at the end.
- Render with the same `planSegments` from position 0 and the same segment reader as the engine, writing 44.1 kHz stereo s16 WAV. Write `{out}.part` and rename when done. For output over 4 GiB of data, fail with a message (RIFF limit).
- Print a summary: songs, mixes made / failed, total length.

## 3. Config and state

- Dirs: config `$XDG_CONFIG_HOME/plastiq` | `~/Library/Application Support/plastiq` | `%APPDATA%\plastiq`; cache `$XDG_CACHE_HOME/plastiq` | `~/Library/Caches/plastiq` | `%LOCALAPPDATA%\plastiq\cache`.
- `config.json`: `datanest_base`, `keycloak_base`, `auth_client_id`, `user_agent`, `mix_chance`, `cloud_cache_limit`, `pcm_cache_limit`. Precedence: flag > env (`PLASTIQ_DATANEST`, `PLASTIQ_KEYCLOAK`) > file > defaults.
- `session.json` (mode 0600 on POSIX): `refresh_token`, `username`.

## 4. Commands

Global: `--json`, `-v` (HTTP trace to stderr; tokens redacted).

| Command | Behaviour |
|---|---|
| `plastiq login [email]` / `logout` / `whoami` | 2.2 |
| `plastiq library [--tempo ..] [--mood ..] [--genre ..]` | List Mixpla songs: slug, title, artist, bpm, key/Camelot, genres, labels |
| `plastiq library get <slug>` | Download to cache, print path and duration |
| `plastiq play <items>... [--mix] [--mix-chance 0.7] [--shuffle] [--repeat off\|all\|one]` | Items: files, folders (recursive, sorted by path), `mixpla:<slug>`, or `mixpla:all` (with library filter flags). Keys: `space` pause, `n` next, `p` previous, `←/→` seek 10 s, `m` mixing on/off, `+/-` mix chance ±10 %, `s` shuffle, `r` repeat, `l` show last log lines, `q` quit. Status line: song, position/length, next change (mix ready/pending/failed/none, strategy, decided by AI/rules), song info |
| `plastiq mix <a> <c> [--preview] [-o out.wav]` | Make one transition between two items (2.5–2.8), print its JSON. `--preview` plays 10 s of A before the mix, the clip, and 10 s of C. `-o` writes that preview as WAV |
| `plastiq export <items>... -o out.wav [--mix-chance 1.0] [--shuffle]` | Render the queue to one WAV file (2.13), with a progress line. Requires sign-in for mixes and Mixpla songs |
| `plastiq log [-f]` | Print / follow `mix.log` |
| `plastiq config show\|path\|set <k> <v>` | |
| `plastiq cache clear [pcm\|cloud\|mixes]` | |

Mixing commands require sign-in and exit 4 with a message when signed out.

## 5. Architecture

```
plastiq_cli/
  build.zig, build.zig.zon
  src/
    core/                 # module "plastiq_core": no stdout/stdin, no exit
      config.zig  paths.zig  http.zig  multipart.zig
      auth.zig  session.zig
      cloud_api.zig  cloud_store.zig  models.zig (Track, CloudSong, CloudTag, SongInfo, MixTransition)
      decode.zig          # native decoders + ffmpeg fallback → PCM file, progressive
      pcm.zig             # constants, samplesOf/durationOf, WAV header, read/cut
      pcm_store.zig       # decoded cache, LRU
      excerpt.zig  opus_enc.zig
      mix_client.zig  stitch.zig  transition_manager.zig  mix_chance.zig
      planner.zig         # planSegments, trackPositionOf
      engine.zig          # segment sequencer → ring buffer → miniaudio device
      player.zig          # queue, shuffle/repeat, lookahead, replanning; emits events
      mix_log.zig  song_filter.zig
    cli/
      main.zig  term.zig (raw keys: termios / Windows console)  cmd_*.zig
  test/fixtures/
```

- Core reports through an event queue (`core.Event` union) and state snapshots; the CLI is one consumer. A C ABI wrapper for a GUI is added later; `core` must not import `cli`.
- Threads: audio callback (miniaudio), engine feeder (reads PCM files into the ring buffer), decoder pool (1–2), transition worker, downloader. Plan changes go to the feeder through a mutex-guarded "next segments" slot, applied only to segments not yet started.

## 6. Milestones

Each ends with `zig build test` green and a manual check on Linux.

1. **Skeleton**: build.zig (module, exe, test step, `-Dtarget`), config/paths, arg parsing, `config`.
2. **Local playback**: decode WAV/MP3/FLAC/Opus → PCM cache, engine, `play` with files/folders, keys, shuffle/repeat, previous/next/seek.
3. **Auth**: `login`, `logout`, `whoami`, token refresh.
4. **Mixpla library**: list, filter, `library get`, cloud cache, `mixpla:` items in `play` with lookahead downloads.
5. **Mixing**: mix client (by reference + excerpts with Opus encoding), stitching, transition manager, mix chance, planner, late-arrival replanning, mix log, `mix`, `log`.
6. **ffmpeg fallback** for other formats, and **export** (2.13).
7. **Cross-platform**: macOS and Windows (keys, paths, CA certs, audio). GitHub Actions matrix ubuntu/macos/windows with `mlugg/setup-zig` at the pinned version: test + ReleaseSafe build + artifacts. Linux cross targets `x86_64-linux-musl`, `aarch64-linux-musl`; macOS built natively.

## 7. Tests

Port the app's tests as Zig unit tests (fixtures copied or regenerated):
- `playlist_planner_test.dart` → planner.
- `stitch_test.dart` → stitch (seamless A+clip+C for shifts, pieces join sample-exact, late mix only changes pieces ahead, sample positions survive Duration round-trip).
- `mix_transition_test.dart`, `mix_strategy_test.dart` → models / header parsing.
- `mix_chance_test.dart` → mix chance (seeded RNG).
- `transition_manager_test.dart` → excerpts with offsets, by-slug for two Mixpla songs, fallback on 400/404, cache reuse, analyze flags (fake mix client).
- `mix_client_test.dart` → multipart fields and headers against a local `std.http.Server`.
- `cloud_store_test.dart`, `cloud_tag_test.dart` → paging, STREAM skip, incomplete download, LRU trim.
- `session_state_test.dart` → refresh window, rejected refresh.
- `song_filter_test.dart` → filter.
- Plus: `trackIdOf` against values computed by the Dart function, decoder output length for fixture files, WAV header, Ogg Opus excerpt decodes back to ~40 s.

Live tests behind `-Dlive=true` (need `PLASTIQ_TEST_REFRESH_TOKEN`): list library, download one song, request one by-reference mix.

## 8. Rules for the implementing session

- Work milestone by milestone, one commit per milestone.
- Port from the Dart files named here; do not invent endpoints, fields or defaults. If the app and this plan differ, the app wins; note it.
- Keep `core/` free of printing.
