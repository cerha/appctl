;;; appctl.el --- Start/reload local & remote backend apps via appctl  -*- lexical-binding: t; -*-

;; Copyright (c) 2026 Tomáš Cerha <cerha@truecode.cz>

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation; either version 2 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <http://www.gnu.org/licenses/>.

;;; Commentary:
;; Emacs front-end for the `appctl' script: run a backend application (local or
;; remote) in a buffer while following its logs, and reload it on demand.
;; Tracebacks in the output are navigable with `next-error', and remote sudo
;; password prompts are answered from a session-only cache.
;;
;; Usage:
;;
;;   (require 'appctl)
;;   (setq appctl-apps '("~/work/foo/app.ini" "~/work/bar/tce1.ini"))
;;   (global-set-key (kbd "M-r") #'appctl-restart)
;;   (global-set-key (kbd "M-R") #'appctl-choose)
;;   ;; Let the global M-r binding show through in comint buffers:
;;   (add-hook 'comint-mode-hook (lambda () (local-unset-key (kbd "M-r"))))

;;; Code:

(require 'comint)
(require 'compile)
(require 'seq)

(defgroup appctl nil
  "Front-end for the appctl script."
  :group 'tools)

(defcustom appctl-program "appctl"
  "The appctl executable (looked up on PATH)."
  :type 'string)

(defcustom appctl-apps nil
  "List of application ini files offered by `appctl-choose'."
  :type '(repeat string))

(defvar appctl-current-app nil
  "The app ini most recently (re)started; reused by `appctl-restart'.")

(defvar appctl--sudo-password nil
  "Cached sudo password for remote appctl commands.
Kept only for the current Emacs session (never written to disk) and cleared
on a wrong password or by `appctl-forget-password'.")

(defvar-local appctl--path-remap nil
  "Alist of (REMOTE-PREFIX . LOCAL-PREFIX) rewrites for traceback paths.")

(defvar-local appctl--remap-cache nil
  "Hash table memoizing remote-to-local filename resolutions in this buffer.")

(defvar appctl--remote-home-cache nil
  "Alist mapping ssh host to its remote $HOME, filled on demand.")

(defun appctl-forget-password ()
  "Forget the cached sudo password."
  (interactive)
  (setq appctl--sudo-password nil)
  (message "appctl sudo password forgotten"))

(defun appctl--password-filter (string)
  "Comint output filter: answer sudo password prompts from the cache.
Prompts once (hidden) when no password is cached and re-asks after a
rejected one.  STRING is the latest chunk of process output."
  (let ((case-fold-search t)
        (proc (get-buffer-process (current-buffer))))
    (when (and proc (string-match "try again\\|incorrect password" string))
      (setq appctl--sudo-password nil))
    (when (and proc (string-match comint-password-prompt-regexp string))
      (comint-send-string
       proc (concat (or appctl--sudo-password
                        (setq appctl--sudo-password (read-passwd "Sudo password: ")))
                   "\n")))))

(defun appctl--stop-process ()
  "Stop this buffer's process cleanly (SIGINT), waiting for it to exit.
Run from `kill-buffer-hook' for a local foreground server: closing the buffer
would otherwise just hang up the pty, which gunicorn/uwsgi treat as a reload,
leaving the server orphaned with a stale PID file.  SIGINT makes both shut
down and remove their own PID file, so the next run starts cleanly."
  (let ((proc (get-buffer-process (current-buffer))))
    (when (process-live-p proc)
      (set-process-query-on-exit-flag proc nil)
      (interrupt-process proc)
      (let ((i 0))
        (while (and (process-live-p proc) (< i 30))
          (accept-process-output proc 0.1)
          (setq i (1+ i)))))))

(defun appctl--comint (name command &optional remap stop-on-kill)
  "Run COMMAND in a comint buffer named NAME, answering sudo prompts.
A pty gives ssh -t a terminal, so remote sudo prompts appear as output and are
handled by `appctl--password-filter'.  REMAP, when non-nil, is an alist of
remote-to-local path rewrites for traceback navigation.  With STOP-ON-KILL the
process is stopped when the buffer is killed (see `appctl--stop-process').
Returns the buffer."
  (let* ((buffer (get-buffer-create name))
         (proc (get-buffer-process buffer)))
    (when proc (delete-process proc))
    (with-current-buffer buffer
      (unless (derived-mode-p 'comint-mode)
        (comint-mode))
      ;; Recognise tracebacks in the output so next-error can jump to them,
      ;; while keeping the comint pty for interactive (sudo) prompts.
      (compilation-shell-minor-mode 1)
      (setq appctl--path-remap remap
            appctl--remap-cache (make-hash-table :test 'equal))
      (setq-local compilation-parse-errors-filename-function #'appctl--remap-filename)
      ;; Follow output to the bottom, so a reload's confirmation is visible.
      (setq-local comint-scroll-to-bottom-on-output t)
      (add-hook 'comint-output-filter-functions #'appctl--password-filter nil t)
      (when stop-on-kill
        (add-hook 'kill-buffer-hook #'appctl--stop-process nil t))
      (let ((inhibit-read-only t))
        (erase-buffer))  ; Drop output of the previous run.
      (comint-exec buffer name "sh" nil (list "-c" command)))
    buffer))

(defun appctl--find-local-source (tail roots)
  "Return a local file under ROOTS whose path ends with TAIL, or nil.
Used to locate a package file imported on the remote from a virtualenv
\(under .../site-packages/TAIL) among the synced local source trees, whatever
their internal layout (e.g. a `lib/' package root)."
  (let ((roots (seq-filter #'file-directory-p roots)))
    (when (and tail roots)
      (let ((hits (with-temp-buffer
                    (when (eq 0 (apply #'call-process "find" nil t nil
                                       (append roots
                                               (list "-type" "f"
                                                     "-not" "-path" "*/.*"  ; skip .git, .claude, ...
                                                     "-path" (concat "*/" tail)))))
                      (split-string (buffer-string) "\n" t)))))
        ;; Prefer the shallowest match (the canonical source, not a nested copy).
        (car (sort hits (lambda (a b) (< (length a) (length b)))))))))

(defun appctl--resolve-filename (filename)
  "Map a remote traceback FILENAME to a local source file (or return it as is).
First try the rsync prefix map; then, for a virtualenv path, look the package
file up among the local source trees."
  (or (seq-some (lambda (pair)
                  (when (string-prefix-p (car pair) filename)
                    (concat (cdr pair) (substring filename (length (car pair))))))
                appctl--path-remap)
      (and (string-match "/\\(?:site\\|dist\\)-packages/\\(.+\\)\\'" filename)
           (appctl--find-local-source (match-string 1 filename)
                                      (mapcar #'cdr appctl--path-remap)))
      filename))

(defun appctl--remap-filename (filename)
  "Rewrite a remote FILENAME to its local source path, memoized per buffer.
Used as `compilation-parse-errors-filename-function' so `next-error' opens the
local file being developed instead of the unreachable remote path."
  (if appctl--remap-cache
      (or (gethash filename appctl--remap-cache)
          (puthash filename (appctl--resolve-filename filename) appctl--remap-cache))
    (appctl--resolve-filename filename)))

(defun appctl--ini-value (app key)
  "Return the (single-line) value of KEY in APP's ini, or nil."
  (with-temp-buffer
    (insert-file-contents (expand-file-name app))
    (when (re-search-forward
           (concat "^[ \t]*" (regexp-quote key) "[ \t]*=[ \t]*\\(.+?\\)[ \t]*$") nil t)
      (match-string 1))))

(defun appctl--backend (app)
  "Return the backend configured in APP's ini (\"gunicorn\" if unset)."
  (or (appctl--ini-value app "backend") "gunicorn"))

(defun appctl--remote-home (host)
  "Return the remote HOME directory for ssh HOST, cached per session.
Nil if it cannot be determined without interaction (BatchMode ssh)."
  (or (cdr (assoc host appctl--remote-home-cache))
      (let ((home (with-temp-buffer
                    (when (eq 0 (call-process "ssh" nil t nil
                                              "-o" "BatchMode=yes" host "echo $HOME"))
                      (string-trim (buffer-string))))))
        (when (and home (string-prefix-p "/" home))
          (push (cons host home) appctl--remote-home-cache)
          home))))

(defun appctl--expand-remote-tilde (path host)
  "Expand a leading \"~/\" (or bare \"~\") in PATH using HOST's remote home.
Return PATH unchanged when it needs no expansion, or nil when the remote home
is required but cannot be determined."
  (cond ((string-prefix-p "~/" path)
         (let ((home (appctl--remote-home host)))
           (and home (concat home (substring path 1)))))
        ((string= path "~")
         (appctl--remote-home host))
        (t path)))

(defun appctl--remote-remap (app)
  "Return an alist of (REMOTE-PREFIX . LOCAL-PREFIX) for APP's synced sources.
Nil when APP has no remote deployment.  Maps the rsync destination prefixes to
the local source trees so `next-error' can jump from a remote traceback to the
local file (see also `appctl--resolve-filename' for virtualenv paths).  A
remote \"~\" in the destination is resolved by asking the host for its $HOME
\(cached per session)."
  (let ((host (appctl--ini-value app "host"))
        (dir (appctl--ini-value app "directory"))
        (dst (appctl--ini-value app "dst"))
        (src (appctl--ini-value app "src")))
    (when (and host dir dst src)
      (let ((base (appctl--expand-remote-tilde
                   (if (string-match-p "\\`[/~]" dst) dst (concat dir "/" dst))
                   host)))
        (when base
          (mapcar (lambda (s)
                    (cons (concat base "/" (file-name-nondirectory (directory-file-name s)))
                          (expand-file-name s)))
                  (split-string src)))))))

(defun appctl--url (app)
  "Return APP's URL: its ini \"url\" if set, else the local port's URL.
Nil for a remote or systemd app without an explicit \"url\"."
  (or (appctl--ini-value app "url")
      (let ((port (and (not (appctl--ini-value app "host"))
                       (not (string= (appctl--backend app) "systemd"))
                       (appctl--ini-value app "port"))))
        (and port (format "http://127.0.0.1:%s" port)))))

(defun appctl--run (app)
  "Start APP (streaming logs in its buffer) if not running, else reload it.
For a process backend that is already running in its buffer we SIGHUP-reload
it out of band and keep the live log buffer.  Otherwise (systemd, or a
process backend that is not running) we (re)start in the app buffer; systemd
always restarts the unit and follows its journal there, so there is no
foreground server to preserve."
  (setq appctl-current-app app)
  (save-some-buffers t)
  (let* ((name (concat "appctl: " app))
         (buffer (get-buffer name))
         (systemd (string= (appctl--backend app) "systemd"))
         (remote (and (appctl--ini-value app "host") t)))
    (if (and (not systemd) buffer (process-live-p (get-buffer-process buffer)))
        (progn
          (appctl--comint (concat "appctl reload: " app)
                          (concat appctl-program " " app))
          (display-buffer buffer)
          ;; Show the URL too, to tell apart several running apps.
          (let ((url (appctl--url app)))
            (message "%s reloaded%s" app (if url (concat ": " url) ""))))
      ;; Stop a local foreground server when its buffer is killed, so it does
      ;; not linger orphaned; systemd (a journal viewer) and remote servers are
      ;; not ours to stop this way.
      (let ((local (and (not systemd) (not remote))))
        (display-buffer (appctl--comint name (concat appctl-program " " app)
                                        (appctl--remote-remap app) local))
        ;; Put the app's URL on the clipboard and announce it.
        (let ((url (appctl--url app)))
          (when url
            (kill-new url)
            (message "%s (copied to clipboard)" url)))))))

(defun appctl-restart ()
  "Restart or start the last used backend application."
  (interactive)
  (if appctl-current-app
      (appctl--run appctl-current-app)
    (appctl-choose)))

(defun appctl-choose ()
  "Choose a backend application (default: last used) and restart or start it."
  (interactive)
  (appctl--run (completing-read "Backend application: " appctl-apps nil t nil nil appctl-current-app)))

(provide 'appctl)
;;; appctl.el ends here
