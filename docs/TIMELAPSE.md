# Timelapse

`[timelapse]` enables built-in Forge-X timelapse (no Python; requires matching Forge-X Klipper macros). phobos fetches HTTP camera frames and writes ZIP frame archives natively; video encoding requires an installed H.264-capable `ffmpeg` (not downloaded or installed by phobos).

Defaults:

```ini
[timelapse]
frame_path: /tmp/timelapse
output_path: ~/timelapse
ffmpeg_binary_path: ffmpeg
render_timeout: 3600
```

- `frame_path`: current-print frames (move off RAM-backed `/tmp` if frames risk exhausting RAM).
- `output_path`: rendered videos (must differ from `frame_path`).
- `ffmpeg_binary_path`: bare `ffmpeg` searches `PATH` plus `/usr/sbin` and `/sbin`; auto-render requires it in `/usr/local/bin`, `/bin`, `/usr/bin`, `/usr/sbin`, or `/sbin` (otherwise set an absolute path).

Relative paths resolve from `<data_path>`; `~/` resolves to startup `$HOME`. Exposed in file manager as writable `timelapse` and read-only `timelapse_frames`.

## During a print

Startup discovers existing `frameNNNNNN.jpg` files; selecting a file keeps existing frames until printing begins. On print completion, waits for any in-flight capture, then optionally takes the final frame, archives frames as ZIP, and renders the video named after the completed print (even if another file was selected). Canceled work cannot publish results.

## API and macros

| Request | RPC | Result |
| --- | --- | --- |
| GET `/machine/timelapse/settings` | `machine.timelapse.get_settings` | Settings and `blockedsettings`. |
| POST `/machine/timelapse/settings` | `machine.timelapse.post_settings` | Validated, persisted settings. |
| GET `/machine/timelapse/lastframeinfo` | `machine.timelapse.lastframeinfo` | `framecount`, `lastframefile`, `rendering`, `busy`. |
| POST `/machine/timelapse/saveframes` | `machine.timelapse.saveframes` | Action/status + `zipfile` on completion. |
| POST `/machine/timelapse/render` | `machine.timelapse.render` | Action/status, then `filename` and `printfile` on success. |

`notify_timelapse_event` emits a 1-element result array (render start emits `started` with frame count and encoder settings). Terminal statuses: `success` (`finished` for archive), `running` (busy), `skipped` (no frames / declined / canceled), or `error` (with message; FFmpeg failures include bounded command/output). Never overwrites existing files (appends numeric suffix); fsyncs finished video/preview before publishing; cleans up temps/failures.

Klipper remote methods: `timelapse_newframe`, `timelapse_saveFrames`, `timelapse_render`, `timelapse_cancel_render`:
- Captures accept `parked`, `hyperlapse` (bool/string), and legacy `macropark`.
- Only parked captures release `TIMELAPSE_TAKE_FRAME.takingframe` (released immediately if declined; canceled captures cannot release a later one).
- Renders with `byrendermacro=true` always release `TIMELAPSE_RENDER.render`.
- Helper G-code scripts are excluded from command history.

## Settings

GET returns `Settings` fields ([`timelapse.zig`](../src/components/timelapse.zig)). Defaults: layer-macro capture with 0.05 s stream-delay compensation; no head park; 30 s hyperlapse interval; auto-render at CRF 23, 30 FPS, `yuv420p`; 5× last-frame repeat; preview JPEG enabled; frame ZIP off. Variable FPS divides frame count by `targetlength` clamped to min/max. Rotation/flips apply to both video and preview.

Persisted in DB (`timelapse.config`). Options set in `[timelapse]` override DB values, appear in `blockedsettings`, and reject POST edits (`snapshoturl` is config-only). Camera comes from configured webcam or first webcam (config `snapshoturl`/rotation/flips override; relative URLs resolve on `localhost`; fallback `http://localhost:8080/?action=snapshot`).

`extraoutputparams` parses quoted FFmpeg args with bounded count and no shell — treat as admin-only. Missing `ffmpeg` disables auto-render and errors on manual render.

## Limits and testing

- <=1,000 frames per video including last-frame repeats (repeats trimmed to fit).
- <=8 MiB snapshot; capture requires >=128 MiB + max snapshot free disk space.
- ZIP32 archives check frame sizes and free space beforehand; renders check space for repeated frames.
- 3 s snapshot timeout after stream-delay compensation.
- Single-threaded FFmpeg; `render_timeout` capped at 24 h; canceled FFmpeg is killed and reaped; shutdown drains all queued work.

Tests use temp dirs, loopback HTTP, and Klippy/encoder mocks, plus one real `ffmpeg` MP4 + rotated JPEG preview test (skipped locally if `ffmpeg` absent from standard paths; runs in CI). Real camera, parking, Forge-X macros/UI, and on-printer encoding remain unverified on hardware.
