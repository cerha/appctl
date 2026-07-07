;;; appctl.el --- Start/reload local & remote backend apps via appctl  -*- lexical-binding: t; -*-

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

(defun appctl--comint (name command)
  "Run COMMAND in a comint buffer named NAME, answering sudo prompts.
A pty gives ssh -t a terminal, so remote sudo prompts appear as output and
are handled by `appctl--password-filter'.  Returns the buffer."
  (let* ((buffer (get-buffer-create name))
         (proc (get-buffer-process buffer)))
    (when proc (delete-process proc))
    (with-current-buffer buffer
      (unless (derived-mode-p 'comint-mode)
        (comint-mode))
      ;; Recognise tracebacks in the output so next-error can jump to them,
      ;; while keeping the comint pty for interactive (sudo) prompts.
      (compilation-shell-minor-mode 1)
      (add-hook 'comint-output-filter-functions #'appctl--password-filter nil t)
      (let ((inhibit-read-only t))
        (erase-buffer))  ; Drop output of the previous run.
      (comint-exec buffer name "sh" nil (list "-c" command)))
    buffer))

(defun appctl--backend (app)
  "Return the backend configured in APP's ini (\"gunicorn\" if unset)."
  (with-temp-buffer
    (insert-file-contents (expand-file-name app))
    (if (re-search-forward "^[ \t]*backend[ \t]*=[ \t]*\\([^ \t\n]+\\)" nil t)
        (match-string 1)
      "gunicorn")))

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
         (buffer (get-buffer name)))
    (if (and (not (string= (appctl--backend app) "systemd"))
             buffer (process-live-p (get-buffer-process buffer)))
        (progn
          (appctl--comint (concat "appctl reload: " app)
                          (concat appctl-program " " app))
          (display-buffer buffer)
          (message "%s reloaded" app))
      (display-buffer (appctl--comint name (concat appctl-program " " app))))))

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
