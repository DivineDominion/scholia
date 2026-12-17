;;; scholia-status.el --- Status dashboard  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Maintainer: Sören Nikolaus <soeren@code17.io>
;; URL: https://github.com/srnnkls/scholia
;; Keywords: convenience, tools

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Shows annotations across sessions in a collapsible section buffer.

;;; Code:

(require 'cl-lib)
(require 'eieio)
(require 'magit-section)
(require 'parse-time)
(require 'seq)
(require 'transient)
(require 'scholia-color)
(require 'scholia-db)
(require 'scholia-export)
(require 'scholia-filter)
(require 'scholia-locate)
(require 'scholia-search)
(require 'scholia-session)
(require 'scholia-thread)

(declare-function scholia-herdr--send "scholia-herdr")
(declare-function scholia-herdr-render "scholia-herdr" (scope entries &optional session))

(defsubst scholia-status--section-value (section)
  "Return SECTION's value."
  (oref section value))

(defsubst scholia-status--section-parent (section)
  "Return SECTION's parent."
  (oref section parent))

(defsubst scholia-status--section-type (section)
  "Return SECTION's type."
  (oref section type))

(defconst scholia-status-buffer-name "*scholia-status*"
  "Name of the scholia status buffer.")

(defcustom scholia-status-display-action
  '((display-buffer-reuse-window display-buffer-same-window))
  "Action showing the dashboard, the way `magit-status' is shown."
  :type 'sexp
  :group 'scholia)

(defvar scholia-status--marked-sessions nil
  "Sessions selected for a combined export.")

(defvar-local scholia-status--marked-hunks nil
  "Annotation keys selected for a combined send.")

(defvar-local scholia-status--query nil
  "Filter query represented by the current status buffer.")

(defvar-local scholia-status--directory nil
  "Directory the dashboard was opened from.
The session annotated into there is the one the dashboard calls the
target, since a project can name a session of its own.")

(defvar-local scholia-status--shown 0
  "How many annotations the dashboard lists.")


;;;; Faces

(defface scholia-status-label
  '((t :inherit font-lock-function-name-face))
  "Face of a session's name."
  :group 'scholia)

(defface scholia-status-path
  '((t :inherit font-lock-comment-face))
  "Face of an annotated file."
  :group 'scholia)

(defface scholia-status-meta
  '((t :inherit shadow))
  "Face of counts, locations, times and separators."
  :group 'scholia)

(defface scholia-status-mark
  '((t :inherit font-lock-keyword-face))
  "Face of the mark in front of a selected row."
  :group 'scholia)

(defface scholia-status-active-filter
  '((t :inherit font-lock-keyword-face))
  "Face of the query the list is narrowed by."
  :group 'scholia)

(defface scholia-status-unsent
  '((t :inherit warning))
  "Face of the glyph of an annotation not sent yet."
  :group 'scholia)

(defface scholia-status-sent
  '((t :inherit success))
  "Face of the glyph of an annotation sent at least once."
  :group 'scholia)

(defface scholia-status-quote
  '((t :inherit (italic shadow)))
  "Face of the source line an annotation covers."
  :group 'scholia)


;;;; Sections

(defun scholia-status--entry (section)
  "Return the dashboard entry represented by hunk SECTION."
  (let* ((annotation (scholia-status--section-value section))
         (file-section (scholia-status--section-parent section))
         (file (scholia-status--section-value file-section))
         (session (scholia-status--section-value (scholia-status--section-parent file-section))))
    (scholia-db-make-entry
     session file (scholia-db-record (scholia-session-file session) file)
     annotation)))

(defun scholia-status--entry-key (entry)
  "Return the stable key identifying ENTRY."
  (list (scholia-db-entry-session entry)
        (scholia-db-entry-file entry)
        (scholia-db-annotation-id (scholia-db-entry-annotation entry))))

(defun scholia-status--marked-entries ()
  "Return the current entries selected by marked hunk keys."
  (when scholia-status--marked-hunks
    (let ((entries (scholia-search-annotations)))
      (delq nil
            (mapcar (lambda (key)
                      (seq-find
                       (lambda (entry)
                         (equal key (scholia-status--entry-key entry)))
                       entries))
                    scholia-status--marked-hunks)))))

(defun scholia-status--section-of-type (type)
  "Return the section of TYPE point is in, if any."
  (let ((section (magit-current-section)))
    (while (and section (not (eq (scholia-status--section-type section) type)))
      (setq section (scholia-status--section-parent section)))
    section))

(defun scholia-status--hunk-at-point ()
  "Return the hunk section at point, if any."
  (scholia-status--section-of-type 'hunk))

(defun scholia-status--session-at-point ()
  "Return the session section at point, if any."
  (scholia-status--section-of-type 'session))

(defun scholia-status--session-or-read (prompt)
  "Return the session point is in, or read one showing PROMPT."
  (if-let* ((section (scholia-status--session-at-point)))
      (scholia-status--section-value section)
    (scholia-session--read-name prompt)))

(defun scholia-status--hunks ()
  "Return the selected hunk sections, or the hunk at point."
  (or (magit-region-sections 'hunk t)
      (when-let* ((section (scholia-status--hunk-at-point))) (list section))))

(defun scholia-status--selected-entries ()
  "Return marked entries, or entries represented by the current hunks."
  (or (scholia-status--marked-entries)
      (mapcar #'scholia-status--entry (scholia-status--hunks))))

(defun scholia-status--groups (entries)
  "Return ENTRIES grouped by session and file in their original order."
  (let (sessions)
    (dolist (entry entries)
      (let* ((session (scholia-db-entry-session entry))
             (file (scholia-db-entry-file entry))
             (session-group (assoc-string session sessions))
             (files (cdr session-group))
             (file-group (assoc-string file files)))
        (unless session-group
          (setq session-group (list session))
          (setq sessions (append sessions (list session-group)))
          (setq files (cdr session-group)))
        (unless file-group
          (setq file-group (list file))
          (setcdr session-group (append files (list file-group))))
        (setcdr file-group (append (cdr file-group) (list entry)))))
    sessions))


;;;; Drawing

(defconst scholia-status--text-indent 6
  "Column a row's text starts at: the mark gutter, two blanks, the glyph.")

(defun scholia-status--meta (format &rest arguments)
  "Return FORMAT applied to ARGUMENTS in `scholia-status-meta'."
  (propertize (apply #'format format arguments)
              'font-lock-face 'scholia-status-meta))

(defun scholia-status--count (count noun)
  "Return COUNT followed by NOUN, made plural unless COUNT is one."
  (format "%d %s%s" count noun (if (= count 1) "" "s")))

(defun scholia-status--pad (string width)
  "Return STRING cut with an ellipsis or padded with blanks to WIDTH columns."
  (let ((cut (truncate-string-to-width string width nil nil "…")))
    (concat cut (make-string (max 0 (- width (string-width cut))) ?\s))))

(defun scholia-status--gutter (marked)
  "Return the two-column mark gutter, drawing a mark when MARKED."
  (if marked
      (propertize "* " 'font-lock-face 'scholia-status-mark)
    "  "))

(defun scholia-status--session-face (session)
  "Return a face drawing in SESSION's colour."
  (list :foreground
        (scholia-color-on-theme
         (scholia-color-for-index (scholia-session-color-index session)))))

(defun scholia-status--time (stamp)
  "Return STAMP as the dashboard shows a moment.
That is its time of day for today and its day before, and STAMP as it
stands when it cannot be read."
  (condition-case nil
      (let ((time (parse-iso8601-time-string stamp)))
        (format-time-string
         (if (equal (format-time-string "%F" time) (format-time-string "%F"))
             "%H:%M"
           "%b %e")
         time))
    (error stamp)))

(defun scholia-status--unsent (entries)
  "Return how many threads among ENTRIES were never sent.
A thread is sent with its first note, as `scholia-db-annotation-sent-p'
tells, so a reply counts for nothing."
  (seq-count (lambda (entry)
               (let ((annotation (scholia-db-entry-annotation entry)))
                 (not (or (scholia-db-annotation-reply-p annotation)
                          (scholia-db-annotation-sent-p annotation)))))
             entries))

(defconst scholia-status--review-states '(queued unconfirmed unanswered)
  "The review states the dashboard counts, in the order it names them.")

(defun scholia-status--bound-p (session)
  "Return non-nil when SESSION is bound to an agent for review."
  (and (scholia-db-session-review-agent (scholia-session-file session)) t))

(defun scholia-status--review-counts (entries)
  "Return how many of ENTRIES are in each of `scholia-status--review-states'.
The value is an alist of each state and its count.  A turn counts as
queued or unconfirmed by the status `scholia-thread-status-function'
gives it, and a thread as unanswered when its last turn is delivered,
the agent working or not, with no agent turn after it (FR-18).  Only
sessions bound to an agent are asked, so an unbound one, its legacy
sends included, counts for nothing, and so does every session while the
function is nil.  Of a bound session only a turn holding a send review
made is asked, so one whose sends are all legacy counts for nothing as
well (AD-17)."
  (let ((counts (mapcar (lambda (state) (cons state 0)) scholia-status--review-states)))
    (when scholia-thread-status-function
      (pcase-dolist (`((,session . ,_file) . ,group)
                     (seq-group-by (lambda (entry)
                                     (cons (scholia-db-entry-session entry)
                                           (scholia-db-entry-file entry)))
                                   entries))
        (when (scholia-status--bound-p session)
          (dolist (thread (scholia-thread-threads
                           (mapcar #'scholia-db-entry-annotation group)))
            (let ((statuses (mapcar (lambda (turn)
                                      (and (seq-some #'scholia-db-send-review-p
                                                     (scholia-db-annotation-sends turn))
                                           (funcall scholia-thread-status-function
                                                    session turn)))
                                    thread)))
              (dolist (status statuses)
                (when (memq status '(queued unconfirmed))
                  (cl-incf (alist-get status counts))))
              (when (memq (car (last statuses)) '(delivered working))
                (cl-incf (alist-get 'unanswered counts))))))))
    counts))

(defun scholia-status--review-meta (entries)
  "Return the review counts of ENTRIES as the dashboard heads them.
Each state with a count is named, and nothing is where none has one."
  (mapconcat (pcase-lambda (`(,state . ,count))
               (and (> count 0) (scholia-status--meta " · %d %s" count state)))
             (scholia-status--review-counts entries)
             ""))

(defun scholia-status--first-line (annotation)
  "Return the first line of ANNOTATION's text, marking that more follow."
  (let ((lines (split-string (or (scholia-db-annotation-text annotation) "")
                             "\n")))
    (concat (car lines) (and (cdr lines) " …"))))

(defun scholia-status--text-width (entries)
  "Return the columns the text of a row of ENTRIES is given."
  (let ((widest (seq-reduce
                 (lambda (widest entry)
                   (max widest (string-width (scholia-status--first-line
                                              (scholia-db-entry-annotation
                                               entry)))))
                 entries 0))
        (window (get-buffer-window (current-buffer) t)))
    (max 12 (min (+ widest 4)
                 (max 24 (- (if window (window-body-width window) (frame-width))
                            scholia-status--text-indent 30))))))

(defun scholia-status--target ()
  "Return the session annotated into where the dashboard was opened."
  (let ((directory (or scholia-status--directory default-directory)))
    (with-temp-buffer
      (setq default-directory directory)
      (scholia-session-name))))

(defun scholia-status--sessions (entries)
  "Return the sessions the dashboard lists for ENTRIES.
Unfiltered, every session is listed, an empty one too, so a session just
made shows as the target before anything is annotated into it."
  (delete-dups (append (unless scholia-status--query (scholia-session-list))
                       (mapcar #'scholia-db-entry-session entries))))

(defun scholia-status--heading (entries total sessions)
  "Return the heading over SESSIONS listing ENTRIES of TOTAL."
  (let ((unsent (scholia-status--unsent entries)))
    (concat
     (propertize (format "Sessions %d" (length sessions))
                 'font-lock-face 'magit-section-heading)
     (scholia-status--meta "  · %s"
                           (scholia-status--count (length entries) "annotation"))
     (and scholia-status--query
          (scholia-status--meta " of %d" total))
     (and (> unsent 0) (scholia-status--meta " · %d unsent" unsent))
     (scholia-status--review-meta entries)
     (and scholia-status--query
          (concat "  " (propertize scholia-status--query
                                   'font-lock-face
                                   'scholia-status-active-filter))))))

(defun scholia-status--row (session file annotation depth width)
  "Return the line drawing ANNOTATION of SESSION's FILE at DEPTH.
Its text takes WIDTH columns, so the fields after it line up."
  (let* ((sends (scholia-db-annotation-sends annotation))
         (line (scholia-db-annotation-line annotation))
         (revision (scholia-locate-revision annotation))
         (last-send (car (last sends))))
    (string-trim-right
     (concat
      (scholia-status--gutter
       (member (list session file (scholia-db-annotation-id annotation))
               scholia-status--marked-hunks))
      "  "
      (cond ((scholia-db-annotation-sent-p annotation)
             (propertize "✓" 'font-lock-face 'scholia-status-sent))
            ((> depth 0) " ")
            (t (propertize "●" 'font-lock-face 'scholia-status-unsent)))
      " "
      (scholia-status--pad
       (concat (make-string (* 2 (max 0 (1- depth))) ?\s)
               (and (> depth 0) (scholia-status--meta "↳ "))
               (scholia-status--first-line annotation))
       width)
      "  "
      (scholia-status--meta "%-6s" (if line (format "L%d" line) ""))
      "  "
      (scholia-status--meta "%-6s" (if last-send
                                       (scholia-status--time
                                        (scholia-db-send-at last-send))
                                     ""))
      (and revision (concat "  " (scholia-status--meta "%s" revision)))))))

(defun scholia-status--insert-body (session annotation)
  "Insert what ANNOTATION of SESSION says beyond its row.
That is the rest of its text, the source line it covers and where it
was sent, each behind a rule in SESSION's colour."
  (let ((rule (concat (make-string (- scholia-status--text-indent 2) ?\s)
                      (propertize "┃ " 'font-lock-face
                                  (scholia-status--session-face session))))
        (source (scholia-db-annotation-line-text annotation)))
    (dolist (line (cdr (split-string (or (scholia-db-annotation-text annotation) "")
                                     "\n")))
      (insert rule line "\n"))
    (when (and source (not (string-blank-p source)))
      (insert rule (propertize (string-trim source)
                               'font-lock-face 'scholia-status-quote)
              "\n"))
    (dolist (send (scholia-db-annotation-sends annotation))
      (insert rule
              (scholia-status--meta "sent %s to %s"
                                    (scholia-status--time (scholia-db-send-at send))
                                    (or (scholia-db-send-label send)
                                        (scholia-db-send-target send)
                                        "?"))
              "\n"))))

(defun scholia-status--insert-file (session file entries width)
  "Insert SESSION's FILE with the threads of ENTRIES as rows WIDTH wide."
  (magit-insert-section (file file)
    (magit-insert-heading
      (make-string (- scholia-status--text-indent 2) ?\s)
      (propertize (abbreviate-file-name file) 'font-lock-face 'scholia-status-path)
      (scholia-status--meta "  · %d" (length entries)))
    (scholia-thread-walk
     (mapcar #'scholia-db-entry-annotation entries)
     (lambda (annotation depth)
       (magit-insert-section (hunk annotation t)
         (magit-insert-heading
           (scholia-status--row session file annotation depth width))
         (magit-insert-section-body
           (scholia-status--insert-body session annotation)))))))

(defun scholia-status--insert-session (session files target width)
  "Insert SESSION with FILES, an alist of file and entries.
TARGET is the session annotated into, and WIDTH the columns of row text.
A session drawn in buffers starts open and a hidden one closed."
  (let* ((entries (apply #'append (mapcar #'cdr files)))
         (shown (or (equal session target) (scholia-session-shown-p session)))
         (unsent (scholia-status--unsent entries)))
    (magit-insert-section (session session (not shown))
      (magit-insert-heading
        (scholia-status--gutter (member session scholia-status--marked-sessions))
        (propertize (if shown "●" "○")
                    'font-lock-face (scholia-status--session-face session))
        " "
        (propertize session 'font-lock-face 'scholia-status-label)
        (scholia-status--meta "  · %s"
                              (scholia-status--count (length entries) "annotation"))
        (and (> unsent 0) (scholia-status--meta " · %d unsent" unsent))
        (scholia-status--review-meta entries)
        (cond ((equal session target) (scholia-status--meta "  · target"))
              ((not shown) (scholia-status--meta "  · hidden"))))
      (pcase-dolist (`(,file . ,entries) files)
        (scholia-status--insert-file session file entries width)))))

(defun scholia-status--insert (entries total target)
  "Insert the sessions holding ENTRIES of TOTAL, calling TARGET the target."
  (let ((sessions (scholia-status--sessions entries))
        (groups (scholia-status--groups entries))
        (width (scholia-status--text-width entries)))
    (insert ?\n)
    (magit-insert-section (sessions nil)
      (magit-insert-heading (scholia-status--heading entries total sessions))
      (if sessions
          (dolist (session sessions)
            (scholia-status--insert-session
             session (cdr (assoc-string session groups)) target width))
        (insert "  " (if scholia-status--query
                         "No annotation matches."
                       "No session yet.")
                "\n"))
      (insert ?\n))))

(defun scholia-status--redraw ()
  "Draw the dashboard again, keeping point on the section it was on."
  (let* ((inhibit-read-only t)
         (section (magit-current-section))
         (position (and section (magit-section-get-relative-position section)))
         (all (scholia-search-annotations))
         (entries (if scholia-status--query
                      (scholia-filter-apply
                       (scholia-filter-parse scholia-status--query) all)
                    all))
         (target (scholia-status--target)))
    (erase-buffer)
    (setq scholia-status--shown (length entries))
    (setq header-line-format
          (concat " Scholia · target " target
                  (unless scholia-display " · annotations hidden")))
    (magit-insert-section (status nil)
      (scholia-status--insert entries (length all) target))
    (unless (and section
                 (apply #'magit-section-goto-successor section position))
      (goto-char (point-min)))))

(defun scholia-status--render (query)
  "Render QUERY in the status buffer, show it and return it."
  (let ((origin (unless (derived-mode-p 'scholia-status-mode) default-directory))
        (buffer (get-buffer-create scholia-status-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'scholia-status-mode)
        (scholia-status-mode))
      (when origin
        (setq scholia-status--directory origin))
      (setq scholia-status--query query)
      (scholia-status--redraw))
    (let ((display-buffer-overriding-action scholia-status-display-action))
      (pop-to-buffer buffer))
    buffer))

(defun scholia-status--refresh ()
  "Draw the dashboard again when the current buffer is it."
  (when (derived-mode-p 'scholia-status-mode)
    (scholia-status--redraw)))


;;;; Commands

(defun scholia-status ()
  "Show annotations across all sessions."
  (interactive)
  (scholia-status--render nil))

(defun scholia-status-refresh ()
  "Draw the dashboard again from what the sessions hold now."
  (interactive)
  (scholia-status--refresh))

(defun scholia-status-quit ()
  "Leave the dashboard."
  (interactive)
  (quit-window))

(defun scholia-status-filter (query)
  "Show annotations matching QUERY, or every one for an empty QUERY."
  (interactive (list (read-string "Filter: " scholia-status--query)))
  (scholia-status--render (and query (not (string-empty-p query)) query)))

(defun scholia-status-visit ()
  "Visit what point is on.
An annotation opens where it stands, a file is visited, and a session
becomes the one annotated into."
  (interactive)
  (let ((section (magit-current-section)))
    (pcase (and section (scholia-status--section-type section))
      ('hunk (scholia-status-jump (scholia-status--entry section)))
      ('file (let ((file (scholia-status--section-value section)))
               (unless (file-exists-p file)
                 (user-error "%s is no file on disk" file))
               (find-file file)))
      ('session (scholia-status-switch-session
                 (scholia-status--section-value section)))
      (_ (user-error "Nothing to visit at point")))))

(defun scholia-status-visit-other-window ()
  "Visit what point is on in another window."
  (interactive)
  (let ((switch-to-buffer-obey-display-actions t)
        (display-buffer-overriding-action
         '(display-buffer-use-some-window (inhibit-same-window . t))))
    (scholia-status-visit)))

(defun scholia-status-switch-session (session)
  "Annotate into SESSION from now on."
  (interactive (list (scholia-status--session-or-read "Switch to session: ")))
  (scholia-session-switch session)
  (scholia-status--refresh))

(defun scholia-status-new-session (name)
  "Make an empty session called NAME and annotate into it."
  (interactive (list (read-string "New session: ")))
  (scholia-session-create name)
  (scholia-status--refresh))

(defun scholia-status-toggle-session (session)
  "Draw SESSION in buffers when it is hidden and hide it when it is drawn."
  (interactive (list (scholia-status--session-or-read "Show or hide session: ")))
  (scholia-session-toggle session)
  (scholia-status--refresh))

(defun scholia-status-toggle-display ()
  "Turn drawing annotations in buffers on or off."
  (interactive)
  (scholia-toggle-display)
  (scholia-status--refresh))

(defun scholia-status-clear-session (session &optional all)
  "Take the sent annotations out of SESSION, or with ALL every one."
  (interactive
   (let* ((all current-prefix-arg)
          (session (scholia-status--session-or-read "Clear session: ")))
     (unless (yes-or-no-p (format "Clear %s annotations of %s? "
                                  (if all "every one of the" "the sent")
                                  session))
       (user-error "Nothing cleared"))
     (list session all)))
  (scholia-session-clear session all)
  (scholia-status--refresh))

(defun scholia-status-clear-session-all (session)
  "Take every annotation out of SESSION."
  (interactive
   (let ((session (scholia-status--session-or-read "Clear session: ")))
     (unless (yes-or-no-p (format "Clear every annotation of %s? " session))
       (user-error "Nothing cleared"))
     (list session)))
  (scholia-status-clear-session session t))

(defun scholia-status-delete-session (session &optional force)
  "Delete SESSION, with FORCE even while buffers annotate into it."
  (interactive
   (let ((session (scholia-status--session-or-read "Delete session: ")))
     (unless (yes-or-no-p (format "Delete session %s? " session))
       (user-error "Nothing deleted"))
     (list session current-prefix-arg)))
  (scholia-session-delete session force)
  (setq scholia-status--marked-sessions
        (delete session scholia-status--marked-sessions))
  (scholia-status--refresh))

(defun scholia-status-rename-session (old new)
  "Rename OLD session to NEW."
  (interactive
   (let ((old (scholia-status--session-or-read "Rename session: ")))
     (list old (read-string (format "Rename %s to: " old)))))
  (scholia-session-rename old new)
  (setq scholia-status--marked-sessions
        (mapcar (lambda (session) (if (equal session old) new session))
                scholia-status--marked-sessions))
  (when (derived-mode-p 'scholia-status-mode)
    (setq-local scholia-status--marked-hunks
                (mapcar (lambda (key)
                          (if (equal (car key) old)
                              (cons new (cdr key))
                            key))
                        scholia-status--marked-hunks)))
  (scholia-status--refresh))

(defun scholia-status-mark-hunk (entry)
  "Toggle ENTRY in the annotations selected for sending."
  (interactive (list (scholia-status--entry
                      (or (scholia-status--hunk-at-point)
                          (user-error "No annotation at point")))))
  (let ((key (scholia-status--entry-key entry)))
    (if (member key scholia-status--marked-hunks)
        (setq-local scholia-status--marked-hunks
                    (delete key scholia-status--marked-hunks))
      (setq-local scholia-status--marked-hunks
                  (append scholia-status--marked-hunks (list key))))))

(defun scholia-status-mark-session (session)
  "Toggle SESSION in the sessions selected for export."
  (interactive (list (scholia-status--session-or-read "Mark session: ")))
  (if (member session scholia-status--marked-sessions)
      (setq scholia-status--marked-sessions
            (delete session scholia-status--marked-sessions))
    (setq scholia-status--marked-sessions
          (append scholia-status--marked-sessions (list session)))))

(defun scholia-status-mark ()
  "Mark or unmark the annotations in the region or at point.
On a session row the session is marked for a combined export instead."
  (interactive)
  (let ((hunks (scholia-status--hunks))
        (session (scholia-status--session-at-point)))
    (cond (hunks
           (dolist (hunk hunks)
             (scholia-status-mark-hunk (scholia-status--entry hunk))))
          (session
           (scholia-status-mark-session (scholia-status--section-value session)))
          (t (user-error "Nothing to mark at point"))))
  (deactivate-mark)
  (scholia-status--refresh))

(defun scholia-status-unmark-all ()
  "Unmark every annotation and session."
  (interactive)
  (setq-local scholia-status--marked-hunks nil)
  (setq scholia-status--marked-sessions nil)
  (scholia-status--refresh))

(defun scholia-status-export-marked-sessions ()
  "Export marked sessions as one document."
  (interactive)
  (unless scholia-status--marked-sessions
    (user-error "No sessions marked"))
  (scholia-export-session scholia-status--marked-sessions 'buffer))

(defun scholia-status-jump (entry)
  "Jump to the source location of ENTRY."
  (interactive (list (scholia-status--entry
                      (or (scholia-status--hunk-at-point)
                          (user-error "No annotation at point")))))
  (scholia-search--jump entry))

(defun scholia-status-show-send-history (_entry)
  "Show send history for an annotation."
  (interactive (list (scholia-status--entry
                      (or (scholia-status--hunk-at-point)
                          (user-error "No annotation at point")))))
  (scholia-search-sends))

(defun scholia-status--turns-under (entries)
  "Return the annotations of ENTRIES and every stored reply under one.
Each is taken as its entry holds it and as its session stores it now,
however deep a reply stands."
  (seq-mapcat
   (lambda (entry)
     (let* ((annotation (scholia-db-entry-annotation entry))
            (record (scholia-db-entry-record entry))
            (file (or (scholia-db-entry-file entry)
                      (and record (scholia-db-record-file record))))
            (stored (and file
                         (scholia-db-record
                          (scholia-session-file (scholia-db-entry-session entry))
                          file)))
            (known (append (scholia-db-record-annotations stored)
                           (scholia-db-record-annotations record)))
            (ids (cons (scholia-db-annotation-id annotation)
                       (mapcar (lambda (reply) (scholia-db-annotation-id (cdr reply)))
                               (scholia-thread-descendants annotation known)))))
       (cons annotation
             (seq-filter (lambda (turn) (member (scholia-db-annotation-id turn) ids))
                         known))))
   entries))

(defun scholia-status-delete (entries)
  "Delete ENTRIES from their sessions.
Buffers drawing one of them store what they hold first and are drawn
again after, so a deleted annotation does not come back with their next
save.  Interactively, the marked annotations, those in the region or the
one at point are deleted once confirmed.  A turn typed to an agent
among them, or a stored reply under one, refuses the deletion (AD-11)."
  (interactive
   (let ((entries (or (scholia-status--selected-entries)
                      (user-error "No annotation at point"))))
     (scholia-thread-refuse-read-only (scholia-status--turns-under entries))
     (unless (yes-or-no-p (format "Delete %s? "
                                  (scholia-status--count (length entries)
                                                         "annotation")))
       (user-error "Nothing deleted"))
     (list entries)))
  (scholia-thread-refuse-read-only (scholia-status--turns-under entries))
  (dolist (entry entries)
    (let* ((record (scholia-db-entry-record entry))
           (file (or (scholia-db-entry-file entry)
                     (and record (scholia-db-record-file record))))
           (id (scholia-db-annotation-id (scholia-db-entry-annotation entry))))
      (when file
        (scholia-session-rewrite
         (scholia-db-entry-session entry)
         (lambda (session-file)
           (scholia-db-remove-annotation session-file file id))))
      (when (derived-mode-p 'scholia-status-mode)
        (setq-local scholia-status--marked-hunks
                    (delete (scholia-status--entry-key entry)
                            scholia-status--marked-hunks)))))
  (deactivate-mark)
  (scholia-status--refresh))

(defun scholia-status--persist-sent (entries _sent send)
  "Persist SEND for the annotations carried by ENTRIES."
  (dolist (session-group
           (scholia-status--groups entries))
    (let ((session (car session-group))
          (ids (mapcar (lambda (file-group)
                         (mapcar (lambda (entry)
                                   (scholia-db-annotation-id
                                    (scholia-db-entry-annotation entry)))
                                 (cdr file-group)))
                       (cdr session-group))))
      (scholia-db-add-send-batch
       (scholia-session-file session) (apply #'append ids) send))))

(defun scholia-status--file-groups (entries)
  "Return ENTRIES grouped by source file and root source view."
  (let (groups)
    (dolist (entry entries)
      (let* ((file (scholia-db-entry-file entry))
             (annotation (scholia-db-entry-annotation entry))
             (record (scholia-db-entry-record entry))
             (revision (scholia-db--source-view
                        annotation (scholia-db-record-annotations record)))
             (key (list file revision))
             (group (assoc key groups)))
        (unless group
          (setq group (list key))
          (setq groups (append groups (list group))))
        (setcdr group (append (cdr group) (list entry)))))
    groups))

(defun scholia-status--insert-source (file annotations)
  "Insert source FILE using ANNOTATIONS for fallback access."
  (let* ((root (seq-find (lambda (annotation)
                           (not (scholia-db-annotation-reply-p annotation)))
                         annotations))
         (access (scholia-locate-annotation-access root file))
         (retrieved (scholia-locate-source 'retrieve access annotations)))
    (insert (scholia-locate-retrieved-text retrieved))))

(defun scholia-status--render-file (entries format)
  "Render ENTRIES against their root source view using FORMAT."
  (let* ((file (scholia-db-entry-file (car entries)))
         (annotations (mapcar (lambda (entry)
                                (scholia-db-entry-annotation entry))
                              entries)))
    (with-temp-buffer
      (let ((buffer-file-name file))
        (scholia-status--insert-source file annotations)
        (delay-mode-hooks (set-auto-mode))
        (scholia-export-render annotations format file)))))

(defun scholia-status--payload (entries format)
  "Render ENTRIES grouped by their source files using FORMAT.
The `compact' and `yaml' formats render as every send renders them,
under one heading naming the sessions ENTRIES come from; the others
render each file against its source."
  (let ((groups (scholia-status--file-groups entries)))
    (if (memq format '(compact yaml))
        (scholia-herdr-render
         'status
         (mapcar (lambda (group)
                   (cons (scholia-db-entry-file (cadr group))
                         (mapcar #'scholia-db-entry-annotation (cdr group))))
                 groups)
         (string-join (delete-dups (mapcar #'scholia-db-entry-session entries))
                      ", "))
      (string-join
       (mapcar (lambda (group)
                 (scholia-status--render-file (cdr group) format))
               groups)
       "\n\n"))))

(defun scholia-status--split-send (entries)
  "Return ENTRIES split by where a send of them goes.
Each session's entries are selected by `scholia-thread-select-send'.
The value is a cons: its car the sessions whose selection goes to
`scholia-review-send-function', each consed onto the files and turns
selected, and its cdr the entries selected of every other session, in
the order ENTRIES holds them, which go to herdr."
  (let (review kept)
    (pcase-dolist (`(,session . ,files) (scholia-status--groups entries))
      (let* ((session-file (scholia-session-file session))
             (selected (scholia-thread-select-send
                        session-file
                        (mapcar (lambda (group)
                                  (cons (car group)
                                        (mapcar #'scholia-db-entry-annotation
                                                (cdr group))))
                                files))))
        (if (and selected (scholia-thread-review-p session-file))
            (push (cons session selected) review)
          (setq kept (append (apply #'append (mapcar #'cdr selected)) kept)))))
    (cons (nreverse review)
          (seq-filter (lambda (entry)
                        (memq (scholia-db-entry-annotation entry) kept))
                      entries))))

(defun scholia-status-send (entries)
  "Send ENTRIES to one herdr target.
Interactively, the marked annotations, those in the region or the one
at point are sent, and the marks go once they are.  Each session sends
what `scholia-thread-select-send' selects of its entries, and a session
`scholia-thread-review-p' holds for hands its selection to
`scholia-review-send-function'."
  (interactive (list (scholia-status--selected-entries)))
  (unless entries
    (user-error "No annotations selected"))
  (pcase-let ((`(,review . ,sent) (scholia-status--split-send entries)))
    (unless (or review sent)
      (user-error "No annotations to send"))
    (when sent
      (unless (fboundp 'scholia-herdr--send)
        (require 'scholia-herdr nil t))
      (unless (fboundp 'scholia-herdr--send)
        (user-error "Scholia-herdr is unavailable")))
    (pcase-dolist (`(,session . ,selected) review)
      (funcall scholia-review-send-function session selected))
    (when sent
      (let* ((annotations (mapcar #'scholia-db-entry-annotation sent))
             (format (or scholia-herdr-send-format scholia-export-format))
             (payload (scholia-status--payload sent format)))
        (scholia-herdr--send
         annotations payload format 'status
         (lambda (sent-annotations send)
           (scholia-status--persist-sent sent sent-annotations send))))))
  (when (derived-mode-p 'scholia-status-mode)
    (setq-local scholia-status--marked-hunks
                (seq-difference scholia-status--marked-hunks
                                (mapcar #'scholia-status--entry-key entries)))
    (deactivate-mark)
    (scholia-status--refresh)))


;;;; Keys

(defvar-keymap scholia-status-mode-map
  :doc "Keymap for `scholia-status-mode'."
  :parent magit-section-mode-map
  "?" #'scholia-status-dispatch
  "RET" #'scholia-status-visit
  "o" #'scholia-status-visit-other-window
  "s" #'scholia-status-send
  "x" #'scholia-status-delete
  "m" #'scholia-status-mark
  "M" #'scholia-status-unmark-all
  "l" #'scholia-status-show-send-history
  "n" #'scholia-status-new-session
  "R" #'scholia-status-rename-session
  "h" #'scholia-status-toggle-session
  "X" #'scholia-status-clear-session
  "M-X" #'scholia-status-clear-session-all
  "K" #'scholia-status-delete-session
  "E" #'scholia-status-export-marked-sessions
  "f" #'scholia-status-filter
  "t" #'scholia-status-toggle-display
  "g" #'scholia-status-refresh
  "q" #'scholia-status-quit)

(transient-define-prefix scholia-status-dispatch ()
  "Show the dashboard's own keys.
Every suffix here is bound in `scholia-status-mode-map' as well, and an
action `scholia-dispatch' offers too is on the same key there."
  [:description
   (lambda () (format "scholia dashboard  ·  %s"
                      (scholia-status--count scholia-status--shown "annotation")))
   ["Visit"
    ("RET" "visit" scholia-status-visit)
    ("o" "other window" scholia-status-visit-other-window)]
   ["Annotation"
    ("s" "send" scholia-status-send)
    ("x" "delete" scholia-status-delete)
    ("m" "mark or unmark" scholia-status-mark)
    ("M" "unmark all" scholia-status-unmark-all)
    ("l" "send history" scholia-status-show-send-history)]
   ["Session"
    ("n" "new, annotating into it" scholia-status-new-session)
    ("R" "rename" scholia-status-rename-session)
    ("h" "show or hide" scholia-status-toggle-session)
    ("X" "clear sent" scholia-status-clear-session)
    ("M-X" "clear all" scholia-status-clear-session-all)
    ("K" "delete" scholia-status-delete-session)
    ("E" "export marked" scholia-status-export-marked-sessions)]
   ["List"
    ("f" "filter" scholia-status-filter)
    ("t" scholia-status-toggle-display
     :description (lambda () (format "display (%s)" (if scholia-display "on" "off"))))
    ("g" "refresh" scholia-status-refresh)]]
  [:class transient-row
          ("?" "close" transient-quit-one)
          ("q" "quit dashboard" scholia-status-quit)])

(defun scholia-status--refresh-when-shown (_window)
  "Draw the dashboard again as it comes back into a window.
What it lists changes while it is out of sight, as annotations are made
and sent elsewhere."
  (scholia-status--refresh))

(define-derived-mode scholia-status-mode magit-section-mode "Scholia"
  "Major mode for the scholia annotation dashboard.

\\{scholia-status-mode-map}"
  (setq-local revert-buffer-function
              (lambda (&rest _) (scholia-status--redraw)))
  (add-hook 'window-buffer-change-functions
            #'scholia-status--refresh-when-shown nil t)
  (when (featurep 'evil)
    (scholia-status-evil-setup)))

(easy-menu-define scholia-status-mode-menu scholia-status-mode-map
  "Menu for `scholia-status-mode'."
  (append
   '("Scholia Status"
     ["Visit" scholia-status-visit]
     ["Send" scholia-status-send]
     ["Delete" scholia-status-delete]
     ["Mark" scholia-status-mark]
     ["Unmark all" scholia-status-unmark-all]
     ["Send history" scholia-status-show-send-history]
     "---"
     ["New session" scholia-status-new-session]
     ["Rename session" scholia-status-rename-session]
     ["Show or hide session" scholia-status-toggle-session]
     ["Clear sent" scholia-status-clear-session]
     ["Clear all" scholia-status-clear-session-all]
     ["Delete session" scholia-status-delete-session]
     ["Export marked sessions" scholia-status-export-marked-sessions]
     "---"
     ["Filter" scholia-status-filter]
     ["Toggle display" scholia-status-toggle-display]
     ["Refresh" scholia-status-refresh])
   (when (fboundp 'scholia-org-remark-export)
     '(["Export org-remark" scholia-org-remark-export]))))

;;;; Evil

(declare-function evil-define-key* "ext:evil-core" (state keymap key def &rest bindings))
(declare-function evil-make-overriding-map "ext:evil-core" (keymap &optional state copy))
(defvar evil-normal-state-map)
(defvar evil-motion-state-map)

(defconst scholia-status-evil-renames '(("g" . "gr") ("h" . "H") ("l" . "L"))
  "Dashboard keys that evil's normal state keeps for itself.
Each pair is a key in `scholia-status-mode-map' and the key its command
moves to, leaving evil its `g' prefix and its `h' and `l' motions, the
way the herdr dashboard moves its own.")

(defvar scholia-status--evil-set-up nil
  "Whether the dashboard's keys were put ahead of evil's yet.")

(defun scholia-status--evil-own (key)
  "Return evil's normal-state binding of KEY, a fresh prefix where it is one.
The fresh prefix inherits evil's, so binding into it leaves evil's alone."
  (let ((own (delq nil (list (keymap-lookup evil-normal-state-map key)
                             (keymap-lookup evil-motion-state-map key)))))
    (if (keymapp (car own))
        (let ((prefix (make-sparse-keymap)))
          (set-keymap-parent prefix (make-composed-keymap (seq-filter #'keymapp own)))
          prefix)
      (car own))))

(defun scholia-status-evil-setup ()
  "Put the dashboard's keys ahead of evil's normal state, once.
Keys other packages add to `scholia-status-mode-map' later take effect
too, since evil consults the keymap itself.  A key moved for evil moves
in `scholia-status-dispatch' as well."
  (unless scholia-status--evil-set-up
    (setq scholia-status--evil-set-up t)
    (evil-make-overriding-map scholia-status-mode-map 'normal)
    (pcase-dolist (`(,key . ,_) scholia-status-evil-renames)
      (let ((own (scholia-status--evil-own key)))
        (evil-define-key* 'normal scholia-status-mode-map (kbd key) own)))
    (pcase-dolist (`(,key . ,moved) scholia-status-evil-renames)
      (let ((command (keymap-lookup scholia-status-mode-map key)))
        (evil-define-key* 'normal scholia-status-mode-map (kbd moved) command)
        (transient-suffix-put 'scholia-status-dispatch key :key moved)))))

(provide 'scholia-status)
;;; scholia-status.el ends here
