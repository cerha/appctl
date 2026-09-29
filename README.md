# appctl

A small developer utility to start or reload local and remote backend
applications (WSGI/ASGI apps, API backends, systemd services), plus an Emacs
front-end.

The primary purpose is the Emacs integration: run the app — local or remote —
from an editor keystroke and get **all of its output in a single Emacs buffer**,
with **tracebacks navigable via `next-error`** (jump straight from an error line
to the offending source).  The standalone script just makes that possible by
running the app in the foreground and streaming its logs to stdout.

## `appctl.py` (script)

    appctl path/to/app.ini

Detects whether the app is already running: if so it is reloaded, otherwise it
is started in the foreground (streaming logs).  Works locally and over SSH; the
backend (`gunicorn`, `uwsgi` or `systemd`) is orthogonal to the location.  See
the docstring at the top of the script for the full `app.ini` format.

If the local port is held by an untracked process (e.g. a server orphaned by
an editor crash), it says which process holds it instead of leaving the new
one failing to bind.

For a remote deployment (an `app.ini` with a `[remote]` section) it first
rsyncs the configured source trees to the host — only the git-tracked files of
each source — and then starts or reloads the app there, so the code you are
editing is always in sync before it runs.

Install by symlinking onto your `PATH`, e.g.:

    ln -s "$PWD/appctl.py" ~/bin/appctl

## `appctl.el` (Emacs)

Runs an app in a buffer while following its logs, with `next-error` traceback
navigation and cached sudo passwords for remote hosts.  For remote apps the
traceback paths are remapped back to the local sources being developed, so
jumping to an error opens the right local file.  Paths under the rsync
destination are remapped by prefix (a `~` there is resolved via the host's
`$HOME`, cached); files imported through the remote virtualenv are located by
matching the package path against the local source trees (third-party library
files, absent locally, are left untouched).

    (require 'appctl)
    (setq appctl-apps '("~/work/foo/app.ini" "~/work/bar/tce1.ini"))
    (global-set-key (kbd "M-r") #'appctl-restart)   ; last used app
    (global-set-key (kbd "M-R") #'appctl-choose)    ; pick an app
    (add-hook 'comint-mode-hook (lambda () (local-unset-key (kbd "M-r"))))

On start the app's URL is copied to the clipboard and shown; on reload it is
shown again, to tell several running apps apart.  For a local process backend
it is derived from the port; set `url` in `[app]` to override it or to have
one for a remote or systemd app.

Install by symlinking onto your `load-path`, e.g.:

    ln -s "$PWD/appctl.el" ~/.emacs.d/local/appctl.el

## License

Copyright (c) 2026 Tomáš Cerha.  GNU General Public License v2.0 or later; see
[COPYING](COPYING).

## Seeing `print` output

Python block-buffers stdout when it is not a terminal, so `print()` from the
app may not reach the logs until the buffer fills (tracebacks still show up —
they are logged to stderr, which is flushed per record).  appctl runs local
`gunicorn`/`uwsgi` with `PYTHONUNBUFFERED=1` so their output appears at once.

For a `systemd` service the environment is controlled by the unit, not by
appctl, so add `PYTHONUNBUFFERED=1` to its environment.  Using `logging`
instead of `print` avoids the issue too, as handlers flush on each record.

