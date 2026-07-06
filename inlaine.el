;;; inlaine.el --- Dispatch coding agents from in-buffer TODO markers  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Peter Mertz

;; Author: Peter Mertz <pete@zedcard.co>
;; Maintainer: Peter Mertz <pete@zedcard.co>
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: convenience, tools
;; URL: https://github.com/zedcard/inlaine

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or (at
;; your option) any later version.
;;
;; This program is distributed in the hope that it will be useful, but
;; WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
;; General Public License for more details.

;;; Commentary:

;; Inlaine watches saved buffers for marker comments of the form
;;
;;     TODO(@inlaine): <some instruction>
;;     QUESTION(@inlaine): <some question>
;;
;; and, when a saved file has any new markers, dispatches a single
;; asynchronous coding-agent job that carries out all of that file's
;; markers together (batched per file, so the agent coordinates related
;; changes and cannot race itself editing the same file).  It may edit
;; code anywhere in the surrounding git repository.  Today the only
;; backend is Claude Code (`claude -p'), driven headlessly with streaming
;; JSON output.  Progress is reported in a docked side panel
;; (`M-x inlaine-panel-toggle').
;;
;; A `TODO(@inlaine):' marker asks the agent to change code; a
;; `QUESTION(@inlaine):' marker asks it to investigate and answer a
;; question without editing code.
;;
;; The agent returns a structured per-marker report (via `--json-schema').
;; Each marker it reports as completed is resolved in place so it does not
;; fire again: a completed `TODO(@inlaine):' is rewritten to
;; `DONE(@inlaine):', and an answered `QUESTION(@inlaine): <question>' is
;; rewritten to `ANSWER(@trezm): <answer>'.  Markers it skipped are left
;; unchanged and retried on the next save.
;;
;; Enable the global minor mode to install the save watcher:
;;
;;     (require 'inlaine)
;;     (inlaine-mode 1)
;;
;; The job runs `claude' with `--permission-mode acceptEdits', so file
;; edits are applied to the working tree without confirmation.  Review
;; them with your normal VCS tools.  Customise `inlaine-permission-mode',
;; `inlaine-model', and `inlaine-extra-args' to taste.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'format-spec)

;;;; Customization

(defgroup inlaine nil
  "Dispatch coding-agent jobs from in-buffer TODO markers."
  :group 'tools
  :prefix "inlaine-")

(defcustom inlaine-backend 'claude
  "Coding-agent backend used to run jobs.
Only `claude' (Claude Code) is implemented; the choice exists so
further backends can be added without breaking configuration."
  :type '(choice (const :tag "Claude Code" claude))
  :group 'inlaine)

(defcustom inlaine-claude-executable "claude"
  "Name or absolute path of the Claude Code executable.
If the bare name is not found on the executable search path (common
for GUI Emacs on macOS, which does not inherit the login shell PATH),
inlaine also tries \"~/.local/bin/claude\" before giving up."
  :type 'string
  :group 'inlaine)

(defcustom inlaine-model nil
  "Model passed to Claude via `--model', or nil to use its default.
Accepts an alias (e.g. \"opus\", \"sonnet\", \"fable\") or a full
model name."
  :type '(choice (const :tag "Claude Code default" nil)
                 (string :tag "Model alias or name"))
  :group 'inlaine)

(defcustom inlaine-permission-mode "acceptEdits"
  "Value passed to Claude's `--permission-mode'.
`acceptEdits' applies file edits without confirmation.  `plan'
performs a read-only dry run that proposes changes but edits
nothing."
  :type '(choice (const :tag "Apply edits (acceptEdits)" "acceptEdits")
                 (const :tag "Plan only / dry run (plan)" "plan")
                 (const :tag "Default prompts (default)" "default")
                 (const :tag "Skip all checks (bypassPermissions)"
                        "bypassPermissions")
                 (string :tag "Other"))
  :group 'inlaine)

(defcustom inlaine-extra-args '("--strict-mcp-config")
  "Extra command-line arguments passed to every `claude' invocation.
The default `--strict-mcp-config' (with no `--mcp-config') skips
loading MCP servers, which keeps jobs fast.  Add entries such as
\"--allowedTools\" \"Bash(cargo *)\" to widen what jobs may do."
  :type '(repeat string)
  :group 'inlaine)

(defcustom inlaine-idle-delay 0.6
  "Seconds of idle time to wait after a save before scanning."
  :type 'number
  :safe #'numberp
  :group 'inlaine)

(defcustom inlaine-mark-done t
  "When non-nil, resolve a marker in place after success.
A completed `TODO(@inlaine):' becomes `DONE(@inlaine):', and an answered
`QUESTION(@inlaine):' becomes `ANSWER(@trezm):'."
  :type 'boolean
  :group 'inlaine)

(defcustom inlaine-prompt-template
  "In the file `%f' of this git repository there are %n marker(s):

%t

Each marker is tagged as either [TASK] or [QUESTION].

For a [TASK], carry it out by editing the code in this repository.  Make
the smallest change that fully addresses it, and prefer matching the
style of the surrounding code.

For a [QUESTION], do NOT edit code: investigate the repository and answer
the question.  Give the answer as a single concise line in the `answer'
field.

Do NOT edit or remove the marker comment lines themselves; they are
tracked separately.

When you are finished, report every marker by its number: its `index', a
`status' of \"done\" (task completed / question answered) or \"skipped\"
(you did not), a one-line `summary' of what you changed or why you
skipped it, and, for a [QUESTION], the `answer'."
  "Template for the prompt sent to the backend.
`%f' expands to the file (relative to the repository root), `%n' to the
number of markers, and `%t' to the numbered list of marker texts, each
tagged with its kind."
  :type 'string
  :group 'inlaine)

(defcustom inlaine-panel-side 'right
  "Side of the frame on which to dock the inlaine progress panel."
  :type '(choice (const left) (const right))
  :group 'inlaine)

(defcustom inlaine-panel-width 52
  "Width, in columns, of the inlaine progress panel."
  :type 'integer
  :group 'inlaine)

(defcustom inlaine-max-activity-lines 6
  "Number of recent activity lines to show per job in the panel."
  :type 'integer
  :group 'inlaine)

;;;; Faces

(defface inlaine-header-face '((t :inherit bold :height 1.1))
  "Face for the inlaine panel header."
  :group 'inlaine)

(defface inlaine-file-face '((t :inherit font-lock-keyword-face))
  "Face for a job's file name in the panel."
  :group 'inlaine)

(defface inlaine-running-face '((t :inherit warning))
  "Face for a running job."
  :group 'inlaine)

(defface inlaine-done-face '((t :inherit success))
  "Face for a successfully completed job."
  :group 'inlaine)

(defface inlaine-error-face '((t :inherit error))
  "Face for a failed job."
  :group 'inlaine)

(defface inlaine-activity-face '((t :inherit shadow))
  "Face for job activity and metadata lines."
  :group 'inlaine)

;;;; Constants and variables

(defconst inlaine--marker-regexp
  (rx (group (or "TODO" "QUESTION")) "(@inlaine):" (* space) (group (+ nonl)))
  "Regexp matching inlaine markers.
Group 1 is the keyword (\"TODO\" or \"QUESTION\") and group 2 is the
marker text.")

(defconst inlaine--result-schema
  (concat "{\"type\":\"object\",\"additionalProperties\":false,"
          "\"properties\":{\"tasks\":{\"type\":\"array\",\"items\":"
          "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{"
          "\"index\":{\"type\":\"integer\"},"
          "\"status\":{\"type\":\"string\",\"enum\":[\"done\",\"skipped\"]},"
          "\"summary\":{\"type\":\"string\"},"
          "\"answer\":{\"type\":\"string\"}},"
          "\"required\":[\"index\",\"status\",\"summary\"]}}},"
          "\"required\":[\"tasks\"]}")
  "JSON Schema passed to `claude --json-schema' for the per-marker report.
The agent fills `structured_output' on its final result event with a
`tasks' array of objects, each having `index', `status' and `summary'.
For a QUESTION marker it also fills `answer' with the reply text.")

(defconst inlaine--buffer-name "*inlaine*"
  "Name of the inlaine progress-panel buffer.")

(defconst inlaine--spinner-frames ["◐" "◓" "◑" "◒"]
  "Glyphs cycled to animate a running job.")

(defvar inlaine--inhibit nil
  "When non-nil, `inlaine--after-save' is a no-op.
Bound around buffer writes that inlaine performs itself, to avoid a
save -> scan -> save feedback loop.")

(defvar inlaine--job-counter 0
  "Monotonic counter used to assign job ids.")

(defvar inlaine--jobs nil
  "List of all `inlaine-job' structs, oldest first.")

(defvar inlaine--proc->job (make-hash-table :test 'eq)
  "Hash table mapping live process objects to their `inlaine-job'.")

(defvar inlaine--spinner-index 0
  "Current frame index into `inlaine--spinner-frames'.")

(defvar inlaine--spinner-timer nil
  "Repeating timer animating the panel while jobs run, or nil.")

(defvar-local inlaine--timer nil
  "Pending per-buffer debounce timer, or nil.")

(cl-defstruct (inlaine-job (:constructor inlaine--job-create))
  "State for a single dispatched coding-agent job (one per file)."
  id proc stderr buffer file markers root
  state start end model session-id api-key-source
  activity result-text report cost turns error-subtype
  (result-seen nil) (is-error nil))

;;;; Small helpers

(defun inlaine--first-line (string)
  "Return the first non-empty line of STRING, trimmed."
  (car (split-string (string-trim (or string "")) "\n" t)))

(defun inlaine--truncate (string width)
  "Truncate STRING to WIDTH columns, adding an ellipsis if shortened."
  (let ((string (or string "")))
    (if (> (length string) width)
        (concat (substring string 0 (max 0 (1- width))) "…")
      string)))

(defun inlaine--short-model (model)
  "Return a compact display form of MODEL."
  (if (stringp model)
      (replace-regexp-in-string
       "\\[.*\\]\\'" ""
       (string-remove-prefix "claude-" model))
    ""))

(defun inlaine--cost-prefix (job)
  "Return the cost-display prefix for JOB.
\"$\" when an API key is billed for the run, otherwise \"~$\" because
the reported cost is the CLI's estimate of the equivalent API price and
is not actually charged (e.g. on a Claude subscription)."
  (let ((source (inlaine-job-api-key-source job)))
    (if (and source (not (equal source "none"))) "$" "~$")))

(defun inlaine--elapsed-string (job)
  "Return JOB's elapsed run time formatted as MM:SS."
  (let* ((end (or (inlaine-job-end job) (float-time)))
         (sec (max 0 (floor (- end (inlaine-job-start job))))))
    (format "%02d:%02d" (/ sec 60) (% sec 60))))

(defun inlaine--any-running-p ()
  "Return non-nil if any job is currently running."
  (seq-some (lambda (job) (eq (inlaine-job-state job) 'running))
            inlaine--jobs))

;;;; Event description

(defun inlaine--describe-tool (name input)
  "Return a short label for a tool_use of tool NAME with INPUT alist."
  (let ((detail
         (cond
          ((member name '("Edit" "Write" "Read" "MultiEdit" "NotebookEdit"))
           (alist-get 'file_path input))
          ((equal name "Bash") (alist-get 'command input))
          ((member name '("Grep" "Glob")) (alist-get 'pattern input))
          (t nil))))
    (if detail
        (format "%s %s" name (inlaine--first-line (format "%s" detail)))
      (or name "tool"))))

(defun inlaine--describe-block (block)
  "Return an activity string for assistant content BLOCK, or nil."
  (pcase (alist-get 'type block)
    ("text"
     (let ((text (inlaine--first-line (alist-get 'text block))))
       (and text (not (string-empty-p text)) (concat "· " text))))
    ("tool_use"
     (concat "» " (inlaine--describe-tool (alist-get 'name block)
                                          (alist-get 'input block))))
    (_ nil)))

(defun inlaine--push-activity (job desc)
  "Record activity line DESC on JOB, keeping only recent entries."
  (setf (inlaine-job-activity job)
        (seq-take (cons desc (inlaine-job-activity job)) 100)))

;;;; Panel rendering

(defun inlaine--state-glyph (state)
  "Return the status glyph for job STATE."
  (pcase state
    ('running (aref inlaine--spinner-frames inlaine--spinner-index))
    ('done "✓")
    ('error "✗")
    (_ "•")))

(defun inlaine--state-face (state)
  "Return the face for job STATE."
  (pcase state
    ('running 'inlaine-running-face)
    ('done 'inlaine-done-face)
    ('error 'inlaine-error-face)
    (_ 'inlaine-activity-face)))

(defun inlaine--insert-header ()
  "Insert the panel header."
  (insert (propertize " inlaine\n" 'face 'inlaine-header-face))
  (insert (propertize
           (format " %d job%s · %s\n"
                   (length inlaine--jobs)
                   (if (= (length inlaine--jobs) 1) "" "s")
                   (if (inlaine--any-running-p) "running" "idle"))
           'face 'inlaine-activity-face))
  (insert (propertize (make-string (max 1 (1- inlaine-panel-width)) ?─)
                      'face 'inlaine-activity-face))
  (insert "\n"))

(defun inlaine--task-glyph-and-face (status)
  "Return a cons of (GLYPH . FACE) for a per-task STATUS string."
  (cond ((equal status "done") (cons "✓" 'inlaine-done-face))
        ((equal status "skipped") (cons "–" 'inlaine-error-face))
        (t (cons "·" 'inlaine-activity-face))))

(defun inlaine--insert-job (job)
  "Insert a single JOB entry (a file and its tasks) into the panel."
  (let* ((state (inlaine-job-state job))
         (markers (inlaine-job-markers job))
         (count (length markers))
         (start (point)))
    ;; Header: status glyph, file, task count.
    (insert (propertize (format "%s " (inlaine--state-glyph state))
                        'face (inlaine--state-face state)))
    (insert (propertize (inlaine-job-file job) 'face 'inlaine-file-face))
    (insert (propertize (format " — %d task%s\n" count (if (= count 1) "" "s"))
                        'face (inlaine--state-face state)))
    ;; Meta: elapsed, model, and cost/turns once finished.
    (insert (propertize
             (format "    %s%s%s\n"
                     (inlaine--elapsed-string job)
                     (if (inlaine-job-model job)
                         (concat "  " (inlaine--short-model
                                       (inlaine-job-model job)))
                       "")
                     (if (and (memq state '(done error)) (inlaine-job-cost job))
                         (format "  %s%.3f · %s turns"
                                 (inlaine--cost-prefix job)
                                 (inlaine-job-cost job)
                                 (or (inlaine-job-turns job) "?"))
                       ""))
             'face 'inlaine-activity-face))
    ;; One line per task, with per-task status once the agent reports it.
    (let ((index 0))
      (dolist (marker markers)
        (setq index (1+ index))
        (let* ((task (inlaine--report-task job index))
               (status (and task (alist-get 'status task)))
               (glyph-face (inlaine--task-glyph-and-face status))
               (label (or (and task (alist-get 'summary task))
                          (string-trim (cdr marker)))))
          (insert (propertize
                   (format "    %s %d. %s\n"
                           (car glyph-face) index (inlaine--truncate label 42))
                   'face (cdr glyph-face))))))
    ;; A couple of recent activity lines, only while the job runs.
    (when (eq state 'running)
      (dolist (line (reverse (seq-take (inlaine-job-activity job)
                                       (min 2 inlaine-max-activity-lines))))
        (insert (propertize (format "    %s\n" (inlaine--truncate line 46))
                            'face 'inlaine-activity-face))))
    ;; Overall failure reason.
    (when (eq state 'error)
      (insert (propertize (format "    ✗ %s\n"
                                  (or (inlaine-job-error-subtype job) "failed"))
                          'face 'inlaine-error-face)))
    (insert "\n")
    (put-text-property start (point) 'inlaine-job-id (inlaine-job-id job))
    (put-text-property start (point) 'inlaine-job job)))

(defun inlaine--goto-job (id)
  "Move point to the entry for job ID, if present."
  (goto-char (point-min))
  (let (found)
    (while (and (not found) (not (eobp)))
      (if (eql (get-text-property (point) 'inlaine-job-id) id)
          (setq found t)
        (goto-char (or (next-single-property-change (point) 'inlaine-job-id)
                       (point-max)))))
    found))

(defun inlaine--render ()
  "Redraw the inlaine panel from `inlaine--jobs', newest job first.
Idempotent and preserves point and per-window scroll position."
  (let ((buf (get-buffer inlaine--buffer-name)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let* ((saved-id (get-text-property (point) 'inlaine-job-id))
               (windows (get-buffer-window-list buf nil t))
               ;; Track windows parked at the very top so the newest job
               ;; (rendered first) stays visible, without yanking a user who
               ;; has scrolled down to read an older job.
               (at-top (mapcar (lambda (w)
                                 (cons w (<= (window-start w) (point-min))))
                               windows))
               (inhibit-read-only t))
          (erase-buffer)
          (inlaine--insert-header)
          (if (null inlaine--jobs)
              (insert (propertize "\n  No jobs yet.\n"
                                  'face 'inlaine-activity-face))
            (dolist (job (reverse inlaine--jobs))
              (inlaine--insert-job job)))
          (set-buffer-modified-p nil)
          (when saved-id (inlaine--goto-job saved-id))
          (dolist (cell at-top)
            (when (and (cdr cell) (window-live-p (car cell)))
              (set-window-start (car cell) (point-min)))))))))

;;;; Spinner

(defun inlaine--spinner-tick ()
  "Advance the spinner and redraw, or stop when nothing is running."
  (setq inlaine--spinner-index
        (% (1+ inlaine--spinner-index) (length inlaine--spinner-frames)))
  (if (inlaine--any-running-p)
      (inlaine--render)
    (inlaine--stop-spinner)))

(defun inlaine--start-spinner ()
  "Start the panel spinner timer if it is not already running."
  (unless inlaine--spinner-timer
    (setq inlaine--spinner-timer
          (run-at-time 0 0.15 #'inlaine--spinner-tick))))

(defun inlaine--stop-spinner ()
  "Stop the panel spinner timer."
  (when inlaine--spinner-timer
    (cancel-timer inlaine--spinner-timer)
    (setq inlaine--spinner-timer nil)))

(defun inlaine--maybe-stop-spinner ()
  "Stop the spinner if no job is running."
  (unless (inlaine--any-running-p)
    (inlaine--stop-spinner)))

;;;; Repository and executable resolution

(defun inlaine--repo-root (buffer)
  "Return the git root for BUFFER, or its directory if none."
  (with-current-buffer buffer
    (let ((dir (or (and buffer-file-name
                        (file-name-directory buffer-file-name))
                   default-directory)))
      (or (locate-dominating-file dir ".git") dir))))

(defun inlaine--executable ()
  "Return the path to the Claude Code executable, or signal an error."
  (or (executable-find inlaine-claude-executable)
      (let ((fallback (expand-file-name "~/.local/bin/claude")))
        (and (file-executable-p fallback) fallback))
      (user-error
       "Inlaine: cannot find `%s' (set `inlaine-claude-executable' or fix exec-path)"
       inlaine-claude-executable)))

;;;; Command construction

(defun inlaine--build-prompt (file markers)
  "Build the agent prompt for the MARKERS in FILE.
Each marker is a (KIND . TEXT) cons where KIND is `todo' or `question'."
  (let* ((index 0)
         (tasks (mapconcat
                 (lambda (marker)
                   (setq index (1+ index))
                   (format "%d. [%s] %s"
                           index
                           (if (eq (car marker) 'question) "QUESTION" "TASK")
                           (string-trim (cdr marker))))
                 markers "\n")))
    (format-spec inlaine-prompt-template
                 `((?f . ,file)
                   (?n . ,(number-to-string (length markers)))
                   (?t . ,tasks)))))

(defun inlaine--build-command (executable prompt)
  "Return the `claude' command list for EXECUTABLE running PROMPT."
  (append
   (list executable "-p"
         "--output-format" "stream-json"
         "--verbose"
         "--permission-mode" inlaine-permission-mode
         "--json-schema" inlaine--result-schema)
   (when inlaine-model (list "--model" inlaine-model))
   inlaine-extra-args
   (list prompt)))

;;;; Marker scanning

(defun inlaine--keyword-kind (keyword)
  "Return the marker kind symbol for a matched KEYWORD string."
  (if (equal keyword "QUESTION") 'question 'todo))

(defun inlaine--scan-buffer ()
  "Return the markers found in the current buffer.
Each element is a (KIND . TEXT) cons where KIND is `todo' or `question'."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (let (hits)
        (while (re-search-forward inlaine--marker-regexp nil t)
          (push (cons (inlaine--keyword-kind (match-string-no-properties 1))
                      (match-string-no-properties 2))
                hits))
        (nreverse hits)))))

(defun inlaine--buffer-has-marker-p ()
  "Return non-nil if an inlaine marker is present in the current buffer."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (re-search-forward inlaine--marker-regexp nil t))))

(defun inlaine--file-job-active-p (buffer)
  "Return non-nil if a job is already running for BUFFER."
  (seq-some (lambda (job)
              (and (eq (inlaine-job-buffer job) buffer)
                   (eq (inlaine-job-state job) 'running)))
            inlaine--jobs))

;;;; Marker rewrite on success

(defun inlaine--one-line (string)
  "Collapse STRING to a single trimmed line, joining wrapped lines."
  (string-trim
   (replace-regexp-in-string "[ \t]*\n[ \t]*" " " (or string ""))))

(defun inlaine--rewrite-marker (marker answer)
  "Resolve the first occurrence of MARKER in the current buffer.
MARKER is a (KIND . TEXT) cons.  A `todo' marker's keyword is rewritten
from TODO to DONE.  A `question' marker is rewritten to
`ANSWER(@trezm): ANSWER', replacing the question text; it is left
unchanged when ANSWER is empty.  Return non-nil if a marker was
rewritten."
  (let ((kind (car marker))
        (text (cdr marker))
        (answer (inlaine--one-line answer)))
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (let (found rewritten)
          (while (and (not found)
                      (re-search-forward inlaine--marker-regexp nil t))
            (when (and (equal (match-string-no-properties 2) text)
                       (eq (inlaine--keyword-kind
                            (match-string-no-properties 1))
                           kind))
              (setq found t)
              (pcase kind
                ('question
                 (unless (string-empty-p answer)
                   (replace-match (concat "ANSWER(@trezm): " answer) t t)
                   (setq rewritten t)))
                (_
                 (replace-match "DONE" t t nil 1)
                 (setq rewritten t)))))
          rewritten)))))

(defun inlaine--report-task (job index)
  "Return the report entry for 1-based task INDEX of JOB, or nil."
  (when-let* ((report (inlaine-job-report job))
              (tasks (alist-get 'tasks report)))
    (seq-find (lambda (task) (eql (alist-get 'index task) index)) tasks)))

(defun inlaine--task-done-p (job index ok)
  "Return non-nil if task INDEX of JOB should be marked done.
A task counts as done when the agent reported it `done'.  When the run
succeeded (OK) but produced no structured report, fall back to marking
every task done."
  (let ((task (inlaine--report-task job index)))
    (cond (task (equal (alist-get 'status task) "done"))
          ((null (inlaine-job-report job)) ok)
          (t nil))))

(defun inlaine--apply-report (job ok)
  "Resolve completed markers of JOB in place and save once.
Completed TODO markers become DONE and answered QUESTION markers become
ANSWER.  OK is non-nil when the run succeeded overall.  Refreshes the
buffer from disk first so the agent's edits are kept, and does nothing if
the buffer has unsaved changes."
  (let ((buffer (inlaine-job-buffer job)))
    (when (and inlaine-mark-done (buffer-live-p buffer))
      (with-current-buffer buffer
        (if (buffer-modified-p)
            (message "Inlaine: %s has unsaved changes; markers left unresolved"
                     (buffer-name))
          (let ((inlaine--inhibit t)
                (index 0)
                (changed nil))
            (when (and buffer-file-name
                       (file-exists-p buffer-file-name)
                       (not (verify-visited-file-modtime buffer)))
              (revert-buffer :ignore-auto :noconfirm :preserve-modes))
            (dolist (marker (inlaine-job-markers job))
              (setq index (1+ index))
              (when (inlaine--task-done-p job index ok)
                (let ((answer (alist-get 'answer
                                         (inlaine--report-task job index))))
                  (when (inlaine--rewrite-marker marker answer)
                    (setq changed t)))))
            (when changed
              ;; A failing `before-save-hook' (e.g. a formatter with no LSP
              ;; server) must not lose the rewrites or abort the sentinel.
              (condition-case save-err
                  (save-buffer)
                (error
                 (message "Inlaine: marked done but could not save %s: %s"
                          (buffer-name)
                          (error-message-string save-err)))))))))))

;;;; Process filter and sentinel

(defun inlaine--handle-event (job obj)
  "Update JOB from a parsed stream-json event OBJ."
  (pcase (alist-get 'type obj)
    ("system"
     (when (equal (alist-get 'subtype obj) "init")
       (setf (inlaine-job-session-id job) (alist-get 'session_id obj))
       (setf (inlaine-job-model job) (alist-get 'model obj))
       (setf (inlaine-job-api-key-source job) (alist-get 'apiKeySource obj))))
    ("assistant"
     (let ((content (alist-get 'content (alist-get 'message obj))))
       (seq-do (lambda (block)
                 (when-let* ((desc (inlaine--describe-block block)))
                   (inlaine--push-activity job desc)))
               content)))
    ("result"
     (setf (inlaine-job-result-text job) (alist-get 'result obj))
     (setf (inlaine-job-report job) (alist-get 'structured_output obj))
     (setf (inlaine-job-cost job) (alist-get 'total_cost_usd obj))
     (setf (inlaine-job-turns job) (alist-get 'num_turns obj))
     (setf (inlaine-job-error-subtype job) (alist-get 'subtype obj))
     (setf (inlaine-job-is-error job) (alist-get 'is_error obj))
     (setf (inlaine-job-result-seen job) t))
    (_ nil)))

(defun inlaine--handle-line (proc line)
  "Parse one stream-json LINE from PROC and update its job."
  (when-let* ((job (gethash proc inlaine--proc->job))
              (obj (condition-case nil
                       (json-parse-string line :object-type 'alist
                                          :null-object nil :false-object nil)
                     (error nil))))
    (inlaine--handle-event job obj)
    (inlaine--render)))

(defun inlaine--filter (proc chunk)
  "Process filter for PROC: split CHUNK into complete NDJSON lines."
  (let* ((pending (concat (process-get proc 'inlaine-pending) chunk))
         (lines (split-string pending "\n")))
    (process-put proc 'inlaine-pending (car (last lines)))
    (dolist (line (butlast lines))
      (unless (string-empty-p line)
        (inlaine--handle-line proc line)))))

(defun inlaine--sentinel (proc _event)
  "Process sentinel for PROC: finalize its job once the process ends."
  (when (memq (process-status proc) '(exit signal))
    (when-let* ((job (gethash proc inlaine--proc->job)))
      (let ((leftover (process-get proc 'inlaine-pending)))
        (when (and leftover (not (string-empty-p leftover)))
          (ignore-errors
            (inlaine--handle-event
             job (json-parse-string leftover :object-type 'alist
                                    :null-object nil :false-object nil)))))
      (setf (inlaine-job-end job) (float-time))
      (let ((ok (and (inlaine-job-result-seen job)
                     (not (inlaine-job-is-error job))
                     (eq (process-status proc) 'exit)
                     (zerop (process-exit-status proc)))))
        (setf (inlaine-job-state job) (if ok 'done 'error))
        (when (and (not ok) (not (inlaine-job-result-seen job)))
          (setf (inlaine-job-error-subtype job)
                (format "process %s (code %d)"
                        (process-status proc) (process-exit-status proc))))
        ;; Mark completed markers done whenever we have a per-task report
        ;; (even on overall error, so finished work is not retried), and on
        ;; success fall back to marking all if no report was produced.
        (when (or ok (inlaine-job-report job))
          (inlaine--apply-report job ok)))
      (let ((stderr (inlaine-job-stderr job)))
        (when (process-live-p stderr) (delete-process stderr))
        (when (buffer-live-p (process-buffer stderr))
          (kill-buffer (process-buffer stderr))))
      (remhash proc inlaine--proc->job)
      (inlaine--maybe-stop-spinner)
      (inlaine--render))))

;;;; Dispatch

(defun inlaine--dispatch (buffer file markers)
  "Spawn one job for all MARKERS in FILE belonging to BUFFER."
  (let* ((executable (inlaine--executable))
         (root (inlaine--repo-root buffer))
         (default-directory root)
         (prompt (inlaine--build-prompt file markers))
         (command (inlaine--build-command executable prompt))
         (stderr (make-pipe-process
                  :name "inlaine-stderr"
                  :buffer (generate-new-buffer " *inlaine-stderr*")
                  :noquery t))
         (proc (make-process
                :name "inlaine"
                :command command
                :connection-type 'pipe
                :coding 'utf-8-unix
                :noquery t
                :filter #'inlaine--filter
                :sentinel #'inlaine--sentinel
                :stderr stderr))
         (job (inlaine--job-create
               :id (cl-incf inlaine--job-counter)
               :proc proc :stderr stderr :buffer buffer :file file
               :markers markers :root root :state 'running
               :start (float-time))))
    (process-put proc 'inlaine-pending "")
    (puthash proc job inlaine--proc->job)
    (setq inlaine--jobs (append inlaine--jobs (list job)))
    (inlaine--start-spinner)
    (inlaine--panel-show)
    (inlaine--render)
    job))

(defun inlaine--process-buffer (buffer)
  "Scan BUFFER and dispatch one batched job for all its markers.
Does nothing if a job is already running for BUFFER; markers added
during a run are picked up on the next save after it finishes."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq inlaine--timer nil)
      (condition-case err
          (let ((markers (inlaine--scan-buffer)))
            (when (and markers (not (inlaine--file-job-active-p buffer)))
              (let ((file (if buffer-file-name
                              (file-relative-name buffer-file-name
                                                  (inlaine--repo-root buffer))
                            (buffer-name))))
                (inlaine--dispatch buffer file markers))))
        (error (message "Inlaine: %s" (error-message-string err)))))))

;;;; Panel display and mode

(defun inlaine--panel-buffer ()
  "Return the panel buffer, creating and initializing it if needed."
  (or (get-buffer inlaine--buffer-name)
      (with-current-buffer (get-buffer-create inlaine--buffer-name)
        (inlaine-panel-mode)
        (current-buffer))))

(defun inlaine--panel-show ()
  "Display the panel in a dedicated side window if not already shown."
  (let ((buf (inlaine--panel-buffer)))
    (unless (get-buffer-window buf)
      (display-buffer
       buf
       `(display-buffer-in-side-window
         (side . ,inlaine-panel-side)
         (slot . 0)
         (window-width . ,inlaine-panel-width)
         (preserve-size . (t . nil))
         (window-parameters . ((no-other-window . t)
                               (no-delete-other-windows . t))))))))

(defvar inlaine-panel-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "g") #'inlaine-panel-refresh)
    (define-key map (kbd "k") #'inlaine-kill-job-at-point)
    (define-key map (kbd "RET") #'inlaine-visit-at-point)
    (define-key map (kbd "c") #'inlaine-clear-finished)
    map)
  "Keymap for `inlaine-panel-mode'.")

(define-derived-mode inlaine-panel-mode special-mode "Inlaine"
  "Major mode for the inlaine progress panel.

\\{inlaine-panel-mode-map}"
  :group 'inlaine
  (setq-local revert-buffer-function (lambda (&rest _) (inlaine--render)))
  (setq-local truncate-lines t))

;;;; Interactive commands

;;;###autoload
(defun inlaine-panel-toggle ()
  "Toggle the inlaine progress panel."
  (interactive)
  (let* ((buf (inlaine--panel-buffer))
         (win (get-buffer-window buf)))
    (if win
        (quit-window nil win)
      (inlaine--render)
      (inlaine--panel-show))))

(defun inlaine-panel-refresh ()
  "Redraw the inlaine panel."
  (interactive)
  (inlaine--render))

(defun inlaine-visit-at-point ()
  "Open the file for the job at point in another window."
  (interactive)
  (let ((job (get-text-property (point) 'inlaine-job)))
    (unless job (user-error "No inlaine job at point"))
    (let ((file (expand-file-name (inlaine-job-file job)
                                  (inlaine-job-root job))))
      (if (file-exists-p file)
          (pop-to-buffer (find-file-noselect file)
                         '(display-buffer-use-some-window
                           (inhibit-same-window . t)))
        (user-error "File no longer exists: %s" file)))))

(defun inlaine-kill-job-at-point ()
  "Kill the running job at point."
  (interactive)
  (let ((job (get-text-property (point) 'inlaine-job)))
    (unless job (user-error "No inlaine job at point"))
    (unless (eq (inlaine-job-state job) 'running)
      (user-error "Job is not running"))
    (let ((proc (inlaine-job-proc job)))
      (when (process-live-p proc) (delete-process proc)))
    (message "Inlaine: killed job")))

(defun inlaine-clear-finished ()
  "Remove finished (done or errored) jobs from the panel."
  (interactive)
  (setq inlaine--jobs
        (seq-filter (lambda (job) (eq (inlaine-job-state job) 'running))
                    inlaine--jobs))
  (inlaine--render))

;;;###autoload
(defun inlaine-kill-all-jobs ()
  "Kill every running inlaine job."
  (interactive)
  (dolist (job inlaine--jobs)
    (when (eq (inlaine-job-state job) 'running)
      (let ((proc (inlaine-job-proc job)))
        (when (process-live-p proc) (delete-process proc)))))
  (message "Inlaine: killed all running jobs"))

;;;###autoload
(defun inlaine-scan-buffer ()
  "Scan the current buffer now and dispatch jobs for any markers."
  (interactive)
  (unless (inlaine--buffer-has-marker-p)
    (user-error "No inlaine markers in %s" (buffer-name)))
  (inlaine--process-buffer (current-buffer)))

;;;; Save watcher and global mode

(defun inlaine--after-save ()
  "Debounced `after-save-hook' entry point.
Does only a cheap marker scan inline; defers dispatch to an idle
timer in the saved buffer."
  (unless inlaine--inhibit
    (when (timerp inlaine--timer)
      (cancel-timer inlaine--timer))
    (when (and buffer-file-name (inlaine--buffer-has-marker-p))
      (setq inlaine--timer
            (run-with-idle-timer inlaine-idle-delay nil
                                 #'inlaine--process-buffer
                                 (current-buffer))))))

;;;###autoload
(define-minor-mode inlaine-mode
  "Toggle inlaine marker watching in all file buffers.
When enabled, saving a file scans it for `TODO(@inlaine): <text>' and
`QUESTION(@inlaine): <text>' markers and dispatches an asynchronous
coding-agent job for each new one, reporting progress in a docked side
panel."
  :global t
  :lighter " Inl"
  :group 'inlaine
  (if inlaine-mode
      (add-hook 'after-save-hook #'inlaine--after-save)
    (remove-hook 'after-save-hook #'inlaine--after-save)))

(provide 'inlaine)

;;; inlaine.el ends here
