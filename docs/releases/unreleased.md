# phobos, changes since v0.12.0

These changes are on `main` and in no release.

- A client that stops reading no longer delays an emergency stop from a GPIO button or
  PanelDue, or anything else that phobos does, by up to 5 s. Frames that a client does
  not take at once are queued for it.
- A client is disconnected when it takes nothing for 5 s, as before, or when more than
  256 KiB of frames wait for it. A large answer over a slow connection may now take
  longer than 5 s, as long as the client keeps reading.
