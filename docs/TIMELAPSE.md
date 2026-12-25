# Timelapse

`[timelapse]` enables the native Forge-X timelapse component (requires Forge-X Klipper macros; no Python loaded). Uses native HTTP capture, native ZIP export, and installed FFmpeg (H.264).

Defaults:
```ini
[timelapse]
frame_path: /tmp/timelapse
output_path: ~/timelapse
ffmpeg_binary_path: ffmpeg
render_timeout: 3600
```

Bare `ffmpeg` searches `PATH`, `/usr/sbin`, `/sbin` (auto-render checks `/usr/local/bin`, `/bin`, `/usr/bin`, `/usr/sbin`, `/sbin`; set absolute path otherwise). Relative paths resolve under datadir; `~/` uses startup `HOME`. Avoid RAM-backed `/tmp` for large captures. Output and frame dirs must differ. Exposes `timelapse` (write) and `timelapse_frames` (read) file roots.

Restores existing `frameNNNNNN.jpg` on startup; preserves old frames on file select until print starts. Print completion waits for active capture, optionally grabs final frame, exports ZIP, and renders video per settings (keeps completed print's filename if another file is selected). Cancellation invalidates generation before waking workers so canceled work cannot publish.

## API and macros

| Request | RPC | Result |
| --- | --- | --- |
| GET `/machine/timelapse/settings` | `machine.timelapse.get_settings` | Settings and `blockedsettings` |
| POST `/machine/timelapse/settings` | `machine.timelapse.post_settings` | Validated, persisted settings |
| GET `/machine/timelapse/lastframeinfo` | `machine.timelapse.lastframeinfo` | `framecount`, `lastframefile`, `rendering`, `busy` |
| POST `/machine/timelapse/saveframes` | `machine.timelapse.saveframes` | Action/status + `zipfile` on completion |
| POST `/machine/timelapse/render` | `machine.timelapse.render` | Action/status + `filename`/`printfile` on success |

`notify_timelapse_event` emits one result object per params array. Render emits `started` (frame count + encoder settings), then terminal status (`running` if busy, `skipped` if no frames, `error` with bounded command/output details on failure). Existing destinations are preserved via numbered names; finished video/preview files sync before publish; temp/failed candidates are removed.

Klippy remote methods: `timelapse_newframe`, `timelapse_saveFrames`, `timelapse_render`, `timelapse_cancel_render`. Capture accepts `parked`/`hyperlapse` (incl. boolean strings) and legacy `macropark`. Only parked captures acknowledge `TIMELAPSE_TAKE_FRAME.takingframe` (declined parked requests release immediately; canceled generations never ack later captures). `byrendermacro=true` releases `TIMELAPSE_RENDER.render` on every exit path. Helper scripts use quiet Klippy requests (no command history).

## Settings

GET returns `Settings` fields from [`timelapse.zig`](../src/components/timelapse.zig). Defaults: layer-macro capture on, 0.05 s stream compensation, no park, 30 s hyperlapse cycle, auto-render on, CRF 23, 30 FPS, `yuv420p`, 5 duplicated final frames, previews on, no frame ZIP. Variable FPS clamps `frame_count / targetlength` to min/max. Rotation and flips apply to video and preview.

Persisted in DB namespace `timelapse`, key `config`. Explicit `[timelapse]` options override stored values and appear in `blockedsettings` (immutable via POST). `snapshoturl` is config-only. Camera defaults to named/first webcam unless URL/rotation/flips are fixed in config (relative URLs resolve against localhost; fallback `http://localhost:8080/?action=snapshot`).

`extraoutputparams` parses into bounded, quote-aware FFmpeg argv (no shell; treat as trusted admin config). Missing FFmpeg disables auto-render; manual render errors stay visible.

## Bounds and verification

- Max 1,000 frames (incl. duplicated final frames), max 8 MiB/snapshot.
- Capture reserves 128 MiB free space + max snapshot size; export/render also check duplicate-frame and ZIP32 limits.
- HTTP capture: 3 s budget post-compensation. FFmpeg: configurable deadline (max 24 h), 1 encoder thread. App owns/joins all workers; cancellation kills and reaps child.
- Tests use temp dirs, HTTP peer, injected Klippy/encoder runners, plus native FFmpeg MP4/JPEG preview test (skips if `ffmpeg` absent; CI installs it). Hardware optics/parking/macros/on-printer encoding remain unverified.
