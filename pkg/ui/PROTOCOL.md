# UI ↔ host message-port protocol

The web UI (`Moonlight5.ui`, `pkg/ui/mlbridge.js`) talks to the .NET host
(`org.moonlight.host.app`, `pkg/dotnet-host/Program.cs`, a no-display UI app) over Tizen
message ports. The host calls the engine (`libmlengine.so`, `mlclient/mlengine.h`).

| Direction | App id | Port | Trusted |
|-----------|--------|------|---------|
| UI → host (commands) | `org.moonlight.host.app` | `moonlight` | no |
| host → UI (replies, events) | `Moonlight5.ui` | `moonlightui` | no |
| UI → host (debug console relay, debug builds only) | `org.moonlight.host.app` | `mllog` | no |

When the `moonlight` port is missing, the UI starts the host with
`tizen.application.launch` and retries with backoff; it starts it again every 8 missed
connects (`mlDiag('launch')` also tries `launchAppControl`). Commands sent before the port exists are queued. A command's timeout starts
when it is sent, not when it is queued.

## Message shape

Every message is a list of `{key, value}` (a Bundle on the host side). All values
are strings, except the binary `data` of an `openUrl` reply and of an `mlaudio` event (bytes).

- Command: `cmd`, `id` (decimal string, unique per UI session), plus the fields below.
- Reply: `id`, plus either the result fields or `error` (string). One reply per command.
- Event: `event` (string, no `id`; an event sent as parts has an `ev<n>` or `au<n>` id, see below). The UI passes it to `handleMessage(event)` of
  moonlight-tizen's `messages.js`, which expects the same strings as the WASM build,
  for example `streamTerminated: 0` or `Connection Established`.

### Large messages (parts)

A Tizen message port rejects a message over about 4 KB. A message whose fields
together exceed 1536 bytes is sent as ordered parts, in both directions:

- each part: `id` (and `cmd`, UI → host), `seq` (0-based), `total`, `field` (the field
  name), `chunk` (up to 512 characters of a string, or up to 1536 bytes of binary data);
- the receiver collects the parts of an `id` (duplicates are ignored), joins the
  chunks of each field in `seq` order, and then handles the joined message as usual;
- small messages stay one message, without `seq`/`total`.

This covers `openUrl` replies (serverinfo, applist, box art) and `httpInit` (cert + key).

The host runs `openUrl`, `pair`, `makeCert` and `httpInit` one at a time (libgamestream
uses one global cancel flag). `cancelRequest` does not wait for that queue.

## Commands

| `cmd` | Fields | Reply on success | Engine call |
|-------|--------|------------------|-------------|
| `makeCert` | – | `cert`, `key` (PEM) | `ml_engine_make_cert` |
| `httpInit` | `cert`, `key`, `uniqueId` | – | `ml_engine_http_init` |
| `openUrl` | `url`, `ppk` (server cert PEM, may be absent), `binary` (`true`/`false`) | `data` (string, or bytes when `binary=true`) | `ml_engine_open_url` |
| `pair` | `major`, `addr`, `port`, `pin` | `serverCert` (PEM) | `ml_engine_pair` |
| `cancelRequest` | – | – | `ml_engine_cancel_request` |
| `startStream` | `host`, `w`, `h`, `fps`, `bitrate`, `rikey` (hex), `rikeyid`, `appVer`, `gfeVer`, `rtspUrl`, `codecMode`, `videoCodec` (`H264`/`HEVC`/`AV1`), `hdr` (`true`/`false`), `audioConfig` (`Stereo`/`51Surround`/`71Surround`/`51Ac3`, audio layout and output path), `fullRange` (`true`/`false`, optional, default `false`), `gameMode` (`true`/`false`, optional, default `false`: ask the TV for its game picture/low-latency mode while the stream runs; restored at stop. Ignored when the engine lacks `ml_engine_set_gamemode`) | – | `ml_engine_start_session_v2` when the engine has it, else `ml_engine_start_session` (keeps the encoder's default color negotiation; `fullRange` is ignored) |
| `stopStream` | – | – | `ml_engine_stop` |
| `sendKeyboardEvent` | `key`, `action`, `mods` | – | `ml_engine_send_key` |
| `gamepadArrival` | `index` (0..15), `mask` (active pad bits), `type` (0 unknown, 1 Xbox, 2 PS, 3 Nintendo), `buttons` (supported button flags), `caps` (1 = analog triggers); all decimal | none: no reply, handled in order on the port thread | `ml_engine_gamepad_arrival` |
| `gamepadState` | `index`, `mask`, `buttons`, `lt`, `rt` (0..255), `lsx`, `lsy`, `rsx`, `rsy` (-32768..32767); all decimal. All zero values with a mask without the bit of `index` = pad removed | none: no reply, handled in order on the port thread (not in a task, so states keep their order) | `ml_engine_gamepad_state` |
| `statsOsd` | `on` (`true`/`false`) | `rc` (`0` = stored, `-1` = the TV lacks the window stacking calls), `win` (`0` no stream window yet, `1` lowered, `2` raised, `-1` symbols missing; absent with an older engine). `error` = `not supported` with an older engine | `ml_engine_set_stats_osd` / `ml_engine_get_stats_osd` (used by `mlStatsOsd()`) |
| `targetDepth` | `ms` (decimal; a non-number gives `bad args`) | `rc` (the applied value, clamped to 20..500; `-1` = a negative `ms`, nothing changed), `ms` (the target now in use). `error` = `not supported` with an older engine | `ml_engine_set_target_depth_ms` / `ml_engine_get_target_depth_ms` (used by `mlTargetDepth()`) |
| `toggleStats` | `on` (`true`/`false`: the wanted state; absent = flip) | `osd` (the engine rc of `ml_engine_set_stats_osd`: `0` = stored, `-1` = the TV lacks the window stacking calls), `osdWin` (`ml_engine_get_stats_osd`); both absent with an older engine. `error` = `not supported` with an engine that lacks `ml_engine_get_stats` | `ml_engine_get_stats`; while on and a stream runs, the host polls it every 500 ms and sends `mlstats` events. It also calls `ml_engine_set_stats_osd` (stats over video, see "Video window") |
| `stun` | – | `result` = `""` | none (not supported yet) |
| `wakeOnLan` | `mac` | `error` = `not supported` | none (not supported yet) |
| `setLog` | `on` (`true`/`false`) | – | `ml_engine_set_log_cb` (works also when the engine did not load) |
| `tvGameMode` | `on` (`true`/`false`), `saveType` (decimal, optional, default `1`: the value the session uses) | `rc` (the TV's return code; `-1` = TV library missing). `error` = `not supported` with an older engine | `ml_engine_tv_game_mode` (immediate call, used by `mlGameMode()` to switch the TV game mode off after the app was closed) |
| `diag` | `rerun` (`true`: run the checks again now) | `report` (the lines of the last run, `\n`-separated) | none; works also when the engine did not load (see below) |

The UI sends `stopStream` when the page is closed (`pagehide`/`unload`) during a stream.

`51Surround` and `51Ac3` both request six Opus channels from the streaming host.
`51Surround` uses the PCM output paths. `51Ac3` selects client-side Dolby Digital encoding
and playback through esplusplayer when the engine supports it.

An engine error becomes `error` = the engine return code as a decimal string (the
same values the WASM build rejects with, for example `-1` = GS_FAILED).

## Log lines (on demand)

After `setLog on=true` the host sends log lines to the UI port: `log` (the line, at
most 1000 characters) and `tag` (`MLHOST` or `MLENGINE`), no `id`. It first sends its
last 100 `MLHOST` lines (debug builds: 1000, so the start-up diagnostics fit), then new
ones as they are written. Engine lines exist only in
debug builds. `mlbridge.js` prints them with `console.log('[<tag>] <line>')`. The UI
sends `setLog` from `mlDebug(true|false)` and at start-up when it is on: remembered
on, or not set and this is a debug package (`ML_TRACE`). The dlog output (`MLHOST`, `MLENGINE`, `MLUI`) does not change.

## Events

| `event` | When |
|---------|------|
| `Connection Established` | `startStream` succeeded (`LiStartConnection` returned 0) |
| `streamTerminated: <code>` | a started session ended (`ml_engine_running()` went 1 → 0). `<code>` is the engine's termination code from `ml_engine_last_error()`: `0` after `stopStream` or a graceful end, for example `-101` (no video frame) when the engine failed; `-1` when `startStream` failed. Optional field `diag`: the `ML-ERROR` line (see below). The UI writes it to the console with `console.error('[ML-ERROR] ...')`; the host writes it to dlog. |
| `mlstats` | live statistics, every 500 ms while `toggleStats` is on (see below) |
| `mlaudio` | one decoded audio frame for the UI to play (see below); about 200 per second while a stream runs; not sent while the engine plays audio natively |
| `mlaroute` | which audio path this session uses. `route` = `native` (audio-io or AC-3 through esplusplayer, with no `mlaudio` events), `webaudio` (the callback path) or `none` (no audio output). Sent after Connection Established, on a mid-session change and when the route becomes known |

### `ML-ERROR` line (`diag`)

One line, sections separated by ` | `. It is built when a session fails (also in release builds).
An event with `diag` can be larger than one message, so the host sends it like a large reply:
as ordered parts with its own id (`ev<n>`, never a command id); the UI joins them first.

`ML-ERROR code=<n> name=<NAME> stage=<stage|-> t=<ms> | cfg ... | video ... | player ... | prep-t ... | aout ... | ctl ... | pad ... | cc ... | cc-first: ... | cc-last: ...`

- `code`, `name`: the termination code (`-100` NO_VIDEO_TRAFFIC, `-101` NO_VIDEO_FRAME, `-102` UNEXPECTED_EARLY_TERMINATION, `-103` PROTECTED_CONTENT, `-104` FRAME_CONVERSION, `-110` PLAYER_NOT_STARTED, `-111` PLAYER_STALLED, other: OTHER). `stage`: the failed connection stage, `settings` when `startStream` had bad settings (code `-3`, GS_INVALID; `cfg` then holds only the requested size, fps and bitrate), or `-`. `t`: ms since session start.
- `cfg`: the requested stream (size, fps, bitrate, packet size, formats, color, audio, server codec support, requested encryption (`enc`), the negotiated encryption features `encf=<host supported>/<host requested>/<enabled>` (bits: 0x1 control stream v2, 0x2 video, 0x4 audio), `rtsp=<rtsp|rtspenc|->` (the RTSP transport the host gave: `rtspenc` = encrypted RTSP; the encryption features are read from this response), `launch=<launch|resume|->`, `rikey=<ok|DIFF|bad|->`, `rikeyid=<ok|DIFF|->` (the key and id of the session compared with the ones in the `/launch` or `/resume` URL that started it: `DIFF` = the server got another key than the client uses, `bad` = the URL key was not 32 hex chars, `-` = unknown), server versions, host feature flags, RTT/variance). No address, key or PIN.
- `video`: sink setup result, decode units (`du`), IDR frames (`idr`), ms to the first decode unit, ms to the first video packet, `idr_retry` = IDR requests repeated at the start because no video packet had reached the player yet (the first request can be lost before the host pipeline is up; at most 10). `sps=` = the last H.264 SPS of the session: `sps=<added|kept|off>/p<profile>/l<level>/ref<refs>/poc<type>/vui<0|1>/br<reorder>:<dec_buf>` (`br-` when the host sent no `bitstream_restriction`). `added` = the host sent no restriction and the engine added one (no frame reordering); `kept` = the host's own values, shown after `br`; `off` = the patch is off (`MLENGINE_SPS_PATCH=0`), the SPS went through unchanged; `err` = the SPS could not be parsed and went through unchanged; `-` = no H.264 SPS, for example HEVC.
- `player` gives the results of `open`, window (`win`), `prepare_async` (`prep`), the prepare-done callback (`pdone`) and `start` (`-99` = not reached). `state` is the raw player state at a `-110`/`-111` stop, else `-99`.
  `rebuilds` counts rebuilds this session (see `MLENGINE_PLAYER_REBUILD_MAX`). `rb=<open>/<addv>/<disp>/<prep>` records the last rebuild's open, video stream registration, display and prepare results (`-99` = not reached). `rb_adda` records AC-3 stream registration (`0` = failure, nonzero = success, `-99` = skipped or not reached).
  `vsub` and `asub` count video and audio submit attempts. `asub` stays zero on the PCM paths. `subfail=<count>/<last status>` counts failures (status `0` = NOT_PREPARED). `vfail` and `afail` report them by stream type, with last status `0` when none failed.
  `adec` counts decoded audio packets, `adec_fail=<count>/<last opus error>` records Opus decode failures, and `err=<count>/<last>` records player errors.
  `catchup=<count>/<depth before ms>/<seek result>` records the one-time catch-up seek when the video queue is too deep (see `MLENGINE_CATCHUP_MS`, `0/-/-` = none).
  `osd=<want>/<result>` shows the last `ml_engine_set_stats_osd` value and its effect (`-` = unapplied, `lowered`, `raised` or `nosym` = missing stacking calls). The requested value persists across sessions.
  `target=<ms>` is the last `ml_engine_set_target_depth_ms` value, which persists across sessions and also enables `nudge`. Otherwise it comes from `MLENGINE_TARGET_DEPTH_MS` (default 100). `-` means the engine has no getter.
  `nudge=<correction ms>/<baseline lead ms>` reports video timestamp pacing, the default at 60 fps when `MLENGINE_LATENCY_MODE` is unset. A positive baseline means it is active, `0/0` means it is off or still measuring the baseline, and `-` means the engine has no accessor.
- `prep-t` shows times in ms after `prepare_async` (`-` = not reached). `pdone` is the prepare-done callback, `err` the first player error, `v1`/`a1` the first accepted video/audio packet, and `vpts1`/`apts1` their PTS in ms. The audio fields are populated when the player accepts AC-3 packets.
- `aout` identifies the playback path. The engine decodes Opus to PCM on every path. `51Ac3` requests six channels and encodes them as AC-3 for esplusplayer. PCM can use audio-io for mono/stereo or Web Audio via `mlaudio`.
  - `aout ac3 frames=<n> underruns=<n> drops=<n> buf_ms=<n>` reports AC-3 frames accepted by the player, same-timeline resyncs when audio falls behind, frames lost during encoding, queue overflow, resync or submission, and the encoder queue fill at the last report.
  - `aout native frames=<n> underruns=<n> overruns=<n> drops=<n> buf_ms=<n>` reports PCM frames written to the audio-io ring, ring underruns, cap overruns, an approximate count of PCM frames dropped to limit latency, and ring fill at the last report.
  - `aout webaudio fallback=native reason=<token> frames=<n> bytes=<n> sent=<n> drops=<n> sendfail=<n>` reports fallback from audio-io. `reason` can be `no-library`, `no-symbols`, `channels-<n>`, `create-<rc>`, `prepare-<rc>`, `write-<rc>`, `oom`, or `no-thread`. `frames` and `bytes` count PCM handed to the host. `sent`, `drops`, and `sendfail` count events sent, dropped in the host queue, or refused by the message port. The engine re-reads these counters when the host reads the line. Older engines omit `fallback`.
  - `aout none reason=<no-callback|->` indicates no audio output.
  - `ac3_fallback=encoder-init` or `ac3_fallback=player-stream` appears after the active output's counters when AC-3 setup failed. It identifies the AC-3 encoder setup or the player's AC-3 stream registration, respectively.
- `ctl`: control-stream encryption: `enc` = AES-GCM messages encrypted, `fail` = encrypt calls that failed, `iv` = IV length of the last one (12 = V2, 16 = V1), `verify=<ok>/<fail>/<not verified>`: each message is decrypted again with OpenSSL and compared with the plaintext. How to read it: `verify=N/0/0` while the server logs decrypt errors means the key or the IV convention differs (check `rikey`, `rikeyid`, `iv`); `verify` with fails means the client crypto is wrong on this device.
- `pad`: gamepad calls of this session: `arr` = arrival calls, `st` = state calls, `fail=<count>/<last rc>` = calls that returned non-zero (`-1` = bad index or no running stream). `arr=0 st=0` with a pad connected: the UI sent no pad data (check the port).
- `cc`: counters of moonlight-common-c log messages (lost frames, IDR requests, FEC recoveries, and so on).
- `cc-first`, `cc-last`: the first 4 and the last 8 moonlight-common-c log lines. The session host in them is shown as `<host>`.

### `mlaudio`

One decoded audio frame. Fields: `rate` (Hz), `ch` (channels), `samples` (per channel); all
decimal strings. `data` = binary PCM, signed 16-bit little endian, interleaved
(`samples * ch * 2` bytes). A frame is usually 240 samples (5 ms at 48 kHz stereo, 960 bytes),
so about 200 events per second. A frame over 1536 bytes (for example 5.1: 2880 bytes) is sent
as parts with an `au<n>` id (not `ev<n>`), like a large reply (see "Large messages"); the UI joins them first.
The UI keeps at most 8 unfinished `au` frames and clears them when the stream ends.
`mlbridge.js` never passes `mlaudio` to `window.handleMessage` and writes no console line per event.

UI audio scheduler (`mlaudio.js`, a port of the audio scheduler of moonlight-tizen): a Web Audio
context (48 kHz, `interactive`) is created by `mlAudioStart()` in the `startStream` path
(a user gesture, for the autoplay policy) and closed by `mlAudioStop()` on `stopStream` and
`streamTerminated`. Frames are scheduled against `currentTime` with a jitter buffer of 100 ms
(`window._mlAudioTargetMs` changes it); after an underrun the schedule is primed to the full
buffer again, and a frame is dropped when the schedule is over twice the buffer ahead. The
stream is resampled when the context does not run at the stream rate. Statistics go to the console
every 5 s (`[mlaudio, statistics]`: received, scheduled, dropped, resync, underrun, headroom).
With the stats overlay on, the overlay also shows the counters of the scheduler (`mlAudioStats()`);
the host does not know them. Comparing the host `asent` (`mlstats`) with the UI `rx` shows frames lost
on the message port; `adrop` = host queue overflow; `afail` = refused sends. Without Web Audio the UI logs `audio output unavailable (Web Audio)`
once and drops the frames.

### `mlstats`

Fields (all decimal strings; the message is well under 4 KB, so it is never split into parts):

| Key | Meaning |
|-----|---------|
| `depth` | video queue depth in ms: last submitted video PTS minus the player playing time |
| `fps` | video packets accepted in the last second |
| `drop` | frames skipped by the late-frame cap |
| `full` | frames lost because the player queue stayed full |
| `uo` | `<underruns>/<overruns>` |
| `err` | player errors |
| `rec` | recoveries |
| `play` | playing time in ms |
| `asent` | host audio frames sent to the UI (session total; absent with an older host) |
| `adrop` | host audio frames dropped by the 500 ms queue (session total) |
| `afail` | host audio sends refused by the message port (session total) |
| `aroute` | `native` when the engine plays audio itself (then the next fields are present; without it the UI shows its own Web Audio scheduler counters) |
| `aframes` | PCM frames written to the audio-io ring or AC-3 frames accepted by the player |
| `auo` | audio-io ring `<underruns>/<overruns>` or AC-3 `<same-timeline resyncs>/0` |
| `adrops` | approximate PCM frames dropped to limit ring latency or discarded AC-3 frames |
| `abuf` | audio-io ring or AC-3 encoder queue fill in ms at the last report |

The UI shows these in an overlay and does not pass the event to `window.handleMessage`.
The host stops the polling and the UI hides the overlay on `streamTerminated`.
The overlay also starts at stream start (`Connection Established`) when the UI's performance statistics
setting is on (`startRequest` a[29]).
`toggleStats` also asks the engine to lower its video window under the UI window (`osd`, `osdWin` in the reply), so the overlay shows over the picture.

## Timeouts (UI side)

Each command rejects after 15 s with `timeout`. `openUrl` uses its own timeout
argument when it has one, and then also sends `cancelRequest`. `pair` waits up to
120 s, because the user types the PIN on the PC.

## Video window (known limit)

Stats over video: the video window normally stacks above the UI window and hides the HTML overlay.
While the overlay is on, the engine calls `ecore_wl2_window_lower` on it (the UI body is transparent
during a stream); with the overlay off it calls `ecore_wl2_window_raise`. The wish (`want`) is kept for
the life of the engine and applies at each new window and at once when a window exists; a player rebuild
does not change the stacking. `ml_engine_set_stats_osd` returns `0` (stored) or `-1` (the TV's
`libecore_wl2` lacks the calls: the window stays on top and the overlay shows only after the stream).
`ml_engine_get_stats_osd` returns `0` not applied yet, `1` lowered, `2` raised, `-1` symbols missing.
The `ML-ERROR` line shows it as `osd=`.

The engine creates its own Wayland window (`ecore_wl2`) for the esplusplayer overlay,
on the host's ecore main loop. The host is a UI app with no window (nodisplay); if the TV gives it
no display access, `ecore_wl2_display_connect` or `ecore_wl2_window_new` fails. The
engine then fails video setup cleanly: `startStream` replies `error` and the UI gets
`streamTerminated: -1` (MLENGINE shows `esplus_set_window -> -1 (no window ...)`).

If that happens on the TV, the alternative is a small UI app in the same `.tpk` that
owns the overlay window only while a stream runs (the stream takes the screen anyway);
the host keeps the engine and the message ports.

## Engine start-up diagnostics

`pkg/dotnet-host/Diag.cs` logs how the host was started (decoded launch arguments), its
process context (ids, capabilities, security label, cgroup, parent), where the engine
file lies (size, sha256, mount, extended attributes), and then tries each way of loading
`libmlengine.so` on its own: mmap probe + `dlopen` of the packaged file and of its
resolved path, the memfd route, a copy in the data folder (diagnostic only), and each
engine dependency. Every line is `diag#<run> <step>: ...` with the branch taken
(`branch=ok|failed|...`), errno and `dlerror` text; the last line is `summary`.

Debug builds run it at start-up, before the real load. The lines reach the UI console
with the log forward above, and `<data>/mlhost-diag.log`. In the UI console:
`mlDiag()` sends `diag` with `rerun=true` and prints the report as `[MLDIAG]` lines;
`mlDiag('launch')` starts the host in each way the UI can (`launch`, then
`launchAppControl`) while it does not run and prints `[mldiag]` lines after each.
