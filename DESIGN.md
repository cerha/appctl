# Design notes

Rationale and maintenance gotchas behind [appctl.py](appctl.py) and
[appctl.el](appctl.el).  Usage and configuration are in the [README](README.md).

## Model

Backend (`gunicorn` | `uwsgi` | `systemd`) is orthogonal to location (local, or
remote via a `[remote]` section).  The dispatch table is built from the
`AppCtl` subclasses (each carries a `BACKEND` constant), so a new backend is
just a new subclass.

A single invocation decides start vs. reload: process backends by their PID
file (with a liveness probe; stale files are cleaned), systemd by
`systemctl is-active`.

## systemd

No foreground server exists to keep alive, so start and reload both
`systemctl restart` and then follow `journalctl -u <unit> -f -o cat`.

- `-o cat` drops the syslog prefix so tracebacks stay parsable — the `File`
  lines must start the line for compilation-mode to recognise them.
- Never `shlex.quote` the service name — systemd rejects the quotes.

## Remote sync (rsync)

Only git-tracked files are sent (`git ls-files` per source → `--files-from=-`),
with base `src.parent` and prefix `src.name/`, so `~/work/ecomps` lands at
`<dst>/ecomps/…`.

- Do **not** put a trailing slash on a source — it copies the contents into
  `dst` instead of into a subdirectory.
- `remote.directory` and `remote.dst` are raw strings expanded by the *remote*
  shell; only `remote.src` is expanded locally.  Do not read `.python-version`
  for the remote branch (it is a local file); a remote `venv` must be explicit.

## Emacs integration (appctl.el)

The app runs in a comint buffer (a pty, so remote `sudo` can prompt — answered
from a session-cached password) with `compilation-shell-minor-mode` for
`next-error` traceback navigation.

Remote traceback paths are mapped to the local sources: by the rsync-destination
prefix, and for virtualenv imports (`…/site-packages/…`) by locating the package
file under the local source trees (hidden dirs skipped, shallowest match wins).
A remote `~` is resolved from the host's `$HOME` (cached per session).

### Stopping and orphans

Killing the buffer hangs up the pty → SIGHUP, which gunicorn/uwsgi treat as a
*reload*, not a stop — so a local server would survive orphaned and keep the
port.  Hence a local foreground server is sent SIGINT on `kill-buffer-hook`
(both shut down cleanly and remove their PID file).  systemd (a journal viewer)
and remote servers are not ours to stop this way.

An orphan can still outlive an Emacs crash or `kill -9`.  It has no valid PID
file, so `_start` would otherwise just fail to bind; instead it probes the port
and reports which process holds it.

Local PID files live in `~/.cache/appctl/`, not in `/tmp`: macOS
(`tmp_cleaner`) deletes files there not accessed for 3 days, and the server
writes its PID file only on start and reload.  Remote PID files stay in `/tmp`:
the remote commands quote the path, so `~` would not expand there.

A PID file may still get lost (e.g. one in `/tmp` written by an older appctl).
If the port holder is our own server anyway (its master's command line names
our current or legacy `/tmp` PID file), `_start` recreates the PID file and
reloads the server instead of failing.

## Dev workflow

- `appctl.py` runs as a fresh subprocess each invocation, so its changes take
  effect at once.
- `appctl.el` is loaded into Emacs, so its changes need `M-x load-file` (or
  `eval-buffer` / a restart).

## Layout

`appctl.py` and `appctl.el` live in this repo; `~/bin/appctl` and
`~/.emacs.d/local/appctl.el` are symlinks, and are **not** tracked in those
repositories.
