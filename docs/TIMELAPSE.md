# Timelapse

A `[timelapse]` section turns on the built-in timelapse for Forge-X. It needs the matching Klipper
macros of Forge-X and loads no Python. phobos fetches the camera frames over HTTP and writes frame
archives itself. For the video it needs an installed FFmpeg with H.264 support, which phobos neither
downloads nor installs.

These are the defaults:

```ini
[timelapse]
frame_path: /tmp/timelapse
output_path: ~/timelapse
ffmpeg_binary_path: ffmpeg
render_timeout: 3600
```

- `frame_path` holds the frames of the current print. If `/tmp` is kept in RAM on your printer and the
  frames would take too much of it, choose a directory on persistent storage.
- `output_path` holds the videos and must be a different directory.
- `ffmpeg_binary_path` can be the bare name `ffmpeg`. phobos then looks in `PATH`, and in `/usr/sbin`
  or `/sbin` if it is installed only there. Automatic rendering needs it in `/usr/local/bin`, `/bin`,
  `/usr/bin`, `/usr/sbin` or `/sbin`. For any other place, set the absolute path.

Relative paths start at the data directory, and `~/` is the home directory at startup. The file
manager shows the videos as the root `timelapse`, with write access, and the frames as
`timelapse_frames`, read-only.

## During a print

At startup phobos finds the `frameNNNNNN.jpg` files that are already there. Selecting a file keeps the
old frames until that print begins.

When a print is complete, phobos waits for a capture that is still running. Then, depending on the
settings, it takes the final frame, saves the frames as a ZIP and renders the video. The video keeps
the name of the completed print, even if another file has been selected meanwhile. After a
cancellation, work that is still running cannot publish a result.

## API and macros

| Request | RPC | Result |
| --- | --- | --- |
| GET `/machine/timelapse/settings` | `machine.timelapse.get_settings` | Settings and `blockedsettings`. |
| POST `/machine/timelapse/settings` | `machine.timelapse.post_settings` | Validated, persisted settings. |
| GET `/machine/timelapse/lastframeinfo` | `machine.timelapse.lastframeinfo` | `framecount`, `lastframefile`, `rendering`, `busy`. |
| POST `/machine/timelapse/saveframes` | `machine.timelapse.saveframes` | Action/status and `zipfile` on completion. |
| POST `/machine/timelapse/render` | `machine.timelapse.render` | Action/status, then `filename` and `printfile` on success. |

`notify_timelapse_event` has one result object in its params array. When a render starts, it sends
`started` with the number of frames and the encoder settings, and later its result. A capture, a frame
archive and a render end with one of these:

- `success`, or `finished` for a frame archive
- `running` if another capture, archive or render is still in progress
- `skipped` if there are no frames, or if the work was declined or canceled
- `error` with a message if it failed. If FFmpeg failed, the message has a limited part of its command
  and output.

An existing file is never overwritten: the new one gets a number in its name. A finished video or
preview is synced to disk before it appears. Temporary copies and failed results are deleted.

Klipper macros can call `timelapse_newframe`, `timelapse_saveFrames`, `timelapse_render` and
`timelapse_cancel_render`:

- A capture accepts the flags `parked` and `hyperlapse`, also as text, and the older `macropark`.
- Only a parked capture answers through `TIMELAPSE_TAKE_FRAME.takingframe`. If phobos declines a
  parked capture, it releases that variable at once. A canceled capture cannot answer for a later one.
- A render with `byrendermacro=true` always releases `TIMELAPSE_RENDER.render`, whatever its result.
- The scripts that phobos sends for this do not appear in the command history.

## Settings

A GET returns the fields of `Settings` in [`timelapse.zig`](../src/components/timelapse.zig). Unless
you change them:

- the layer macro takes frames, with 0.05 seconds of compensation for the stream delay
- the head does not park, and a hyperlapse takes a frame every 30 seconds
- videos are rendered automatically with CRF 23, 30 FPS and `yuv420p`
- the last frame is repeated five times, and a preview image is made
- the frames are not saved as a ZIP at the end

With a variable frame rate, the number of frames is divided by `targetlength` and kept between the
configured minimum and maximum. Rotation and flips apply to the video and to the preview.

The settings are stored in the database, namespace `timelapse`, key `config`. An option written in the
`[timelapse]` section wins over the stored value. It is listed in `blockedsettings`, and a POST cannot
change it. `snapshoturl` can only be set in the configuration.

phobos uses the camera named in the settings, or else the first webcam. A snapshot URL, a rotation or
a flip written in `[timelapse]` takes precedence. A relative webcam URL starts at localhost. Without
any webcam, the snapshot comes from `http://localhost:8080/?action=snapshot`.

`extraoutputparams` is split into a limited number of FFmpeg arguments. Quotes are respected, and no
shell is involved. Treat the encoder options as administrator settings and take them only from people
you trust. If FFmpeg is missing, automatic rendering is off, and a render started by hand reports the
error.

## Limits and what was tested

- A video has at most 1,000 frames, the repeats of the last one included. A render adds only as many
  repeats as fit.
- A snapshot may have 8 MiB.
- A capture leaves 128 MiB of disk space free, plus room for a snapshot of maximum size.
- An archive is a ZIP32 file. phobos checks the size of the frames and the free space before it
  writes one, and the space for repeated frames before a render.
- A snapshot request gets three seconds after the stream compensation.
- FFmpeg runs with one encoder thread. `render_timeout` is its deadline in seconds, at most 24 hours. A
  canceled FFmpeg is killed, and phobos waits for the process to end. It waits for all its other queued
  work too.

Tests use temporary directories, an HTTP server of their own, and replacements for Klippy and the
encoder. One test runs the real FFmpeg: it encodes and decodes an MP4 and checks a rotated JPEG
preview. It is skipped if no `ffmpeg` is found in `/usr/local/bin`, `/bin`, `/usr/bin`, `/usr/sbin` or
`/sbin`; CI installs it. The camera picture, parking, the behavior of the real macros and web
interface, and encoding on the printer still have to be verified on hardware.
