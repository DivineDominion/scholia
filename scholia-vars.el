;;; scholia-vars.el --- Shared scholia definitions  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Maintainer: Sören Nikolaus <soeren@code17.io>
;; URL: https://github.com/srnnkls/scholia
;; Keywords: convenience, tools

;; This file is not part of GNU Emacs.

;;; Commentary:

;; The leaf every other scholia module requires.  It requires no scholia
;; module itself, so the halves above it never require each other.

;;; Code:

(declare-function scholia-color-note-face "scholia-color" (color depth))
(declare-function project-current "project")
(declare-function project-root "project")
(declare-function projectile-project-root "ext:projectile")

(defgroup scholia nil
  "Annotate files without changing them."
  :group 'text
  :prefix "scholia-")


;;;; Sessions

(defcustom scholia-session-directory
  (locate-user-emacs-file "scholia/sessions/")
  "Directory holding the session databases."
  :type 'directory)

(defcustom scholia-session nil
  "Name of the session this buffer annotates into.
Nil means the session resolved from `scholia-project-sessions', or the
global default when no project matches."
  :type '(choice (const :tag "Resolve from project or default" nil)
                 (string :tag "Session name"))
  :local t)

(defcustom scholia-visible-sessions nil
  "Sessions drawn in a buffer besides the one it annotates into.
Visibility and target are separate: this list says what is drawn,
`scholia-session' says where a new annotation goes.  The target is drawn
whether or not it is listed here."
  :type '(repeat string))

(defcustom scholia-project-sessions nil
  "Alist mapping a project root to the session name used inside it."
  :type '(alist :key-type (directory :tag "Project root")
                :value-type (string :tag "Session name")))

(defun scholia--directory-name (directory)
  "Return DIRECTORY expanded and slash-terminated, or nil for a nil DIRECTORY.
Project roots and the keys they are looked up against are compared as
strings, so an assignment only ever matches when both sides are spelled
here."
  (and directory (file-name-as-directory (expand-file-name directory))))

(defun scholia-project-root ()
  "Return the root of the current project, or nil when there is none.
Asks projectile when it is loaded and project.el otherwise.  The root is
returned absolute and slash-terminated, so roots from either backend key
the same entry of `scholia-project-sessions'."
  (scholia--directory-name
   (or (and (fboundp 'projectile-project-root)
            (projectile-project-root))
       (let ((project (and (fboundp 'project-current)
                           (project-current))))
         (and project (project-root project))))))

(defcustom scholia-project-root-function #'scholia-project-root
  "Function returning the root of the current project, or nil.
Its value decides which entry of `scholia-project-sessions' applies."
  :type 'function)

(defcustom scholia-session-state-file
  (locate-user-emacs-file "scholia/project-sessions.eld")
  "File the state that outlives Emacs is kept in.
Holds the assignments made with `scholia-session-assign-project', and the
sessions shown when `scholia-persist-visibility' says so.  Point this at
your setup's durable state directory when `locate-user-emacs-file' lands
in a cache that is wiped.  Assignments written in configuration through
`scholia-project-sessions' need no file, and answer before the stored
ones."
  :type 'file)

(defcustom scholia-persist-visibility nil
  "Whether the sessions being shown outlive Emacs.
Nil makes visibility a matter of the sitting: a restart draws the target
alone and `scholia-session-show' is how the rest come back.  Non-nil
keeps the shown sessions and the global target in
`scholia-session-state-file' and reads them back the first time an
annotated buffer is drawn."
  :type 'boolean)

(defvar scholia--state-cache nil
  "Cons of the state file last read and the state it held.")

(defun scholia--read-state-file ()
  "Return the state stored in `scholia-session-state-file', or nil for none."
  (when (and scholia-session-state-file
             (file-readable-p scholia-session-state-file))
    (with-temp-buffer
      (insert-file-contents scholia-session-state-file)
      (condition-case nil
          (let ((stored (read (current-buffer))))
            (and (listp stored) stored))
        (error nil)))))

(defun scholia--state-normalize (stored)
  "Return STORED as a state plist, whatever shape it was written in.
A file holding a bare alist is one written before scholia kept anything
besides the project assignments in it, and answers as those assignments."
  (if (or (null stored) (keywordp (car stored)))
      stored
    (list :assignments stored)))

(defun scholia-stored-state ()
  "Return the state plist saved in `scholia-session-state-file'.
The file is read again whenever `scholia-session-state-file' names
another one, and the writer hands its result over as it stores it, so
resolving a session name costs no read."
  (unless (equal (car scholia--state-cache) scholia-session-state-file)
    (setq scholia--state-cache
          (cons scholia-session-state-file
                (scholia--state-normalize (scholia--read-state-file)))))
  (cdr scholia--state-cache))

(defun scholia-stored-assignments ()
  "Return the project assignments saved in `scholia-session-state-file'."
  (plist-get (scholia-stored-state) :assignments))

(defcustom scholia-autosave t
  "Whether scholia stores the annotations before it lets go of a buffer.
Turning command `scholia-mode' off reads it, and so does killing an
annotated buffer.  Nil leaves storing them to the caller, which then
owns whatever is on screen when the mode goes down or the buffer dies."
  :type 'boolean)


;;;; Export and sending

(defcustom scholia-export-format 'rustc
  "Format `scholia-export' produces."
  :type '(choice (const :tag "rustc diagnostics" rustc)
                 (const :tag "Unified diff" diff)
                 (const :tag "Annotations integrated into the text" integrate)
                 (const :tag "One line per annotation" compact)
                 (const :tag "Fenced YAML" yaml)))

(defcustom scholia-export-compact-heading "Scholia annotations · session %s · scope %S"
  "Heading a `compact' section opens with.
%s is the session and %S the scope the annotations were taken from."
  :type 'string)

(defcustom scholia-export-compact-entry "- %p — %n"
  "Line an annotation reads as in the `compact' format.
%p is its file and place, %n the first line of its note, %a its author
behind which a colon follows, empty without one, %i its id, and %t the
text it marks in backticks behind a space, empty where that text runs
over several lines.  Further lines of the note follow, set in under the
entry, and the text it marks follows them, quoted."
  :type 'string)

(defcustom scholia-export-compact-quote "> "
  "Prefix each line of the text an annotation marks takes in `compact'.
The marked text follows the note, so the two read apart however many
lines either runs over.  Nil leaves the marked text out."
  :type '(choice (const :tag "Leave it out" nil) string))

(defcustom scholia-export-compact-reply "↳ %a%n"
  "Line a reply reads as in the `compact' format, set in by its depth.
The specs are those of `scholia-export-compact-entry'."
  :type 'string)

(defcustom scholia-herdr-default-target nil
  "Herdr target sends go to without asking.
Nil prompts for a target instead."
  :type '(choice (const :tag "Ask" nil)
                 (string :tag "Target")))

(defcustom scholia-herdr-send-format 'compact
  "Format annotations are rendered in when sent to an agent.
Nil falls back to `scholia-export-format'."
  :type '(choice (const :tag "Follow `scholia-export-format'" nil)
                 (const :tag "rustc diagnostics" rustc)
                 (const :tag "Unified diff" diff)
                 (const :tag "Annotations integrated into the text" integrate)
                 (const :tag "One line per annotation" compact)
                 (const :tag "Fenced YAML" yaml)))


;;;; Review threads

(defvar scholia-review-send-function nil
  "Function delivering what a send selects in a session bound to an agent.
It is called with the session name and the entries
`scholia-thread-select-send' chose, each a file consed onto its turns,
in place of rendering and typing them (AD-16).  It queues each turn for
the bound agent, renders it in reference form and types it
asynchronously, and is idempotent per turn and agent, keeping a `:queued'
send already there (AD-17).  Nil leaves a bound session sending as an
unbound one does.")

(defvar scholia-thread-status-function nil
  "Function giving the review status of a turn, or nil.
It is called with the session name and the turn's annotation and returns
one of `queued', `typing', `typed', `unconfirmed', `delivered', `working'
and `answered', or nil for a turn with no review status.  The glimpse
draws it as a glyph, the reference form prints it and the dashboard
counts it (FR-1, FR-13, FR-18, AD-10).  Nil draws and counts none.")

(defvar scholia-thread-popup-function nil
  "Function opening the transcript popup of a thread, or nil.
It is called with the session name, the file and the thread's root
annotation, and shows the receiver session's transcript narrowed to the
turns the thread opened, in a window of its own (AD-8, FR-16).  The
reading view's promote key calls it, and so does stepping out on a frame
without child frames.  With it nil there is no popup, and where child
frames are missing as well the reading view is the thread buffer in a
`display-buffer' window.")

(defvar scholia-thread-reply-function nil
  "Function opening the composer of a reply to a thread, or nil.
It is called with the session name, the file and the thread's root
annotation from the reply key of every thread view (AD-12, FR-17).  It
hides the thread's pane while the composer is open, and on closing it
writes the turn and redraws the thread through
`scholia-reload-annotations'.  With it nil the reply key reads the reply
as `scholia-reply-to' does.")

(defcustom scholia-thread-glimpse-lines 8
  "How many lines of a turn a thread's glimpse shows before it is cut short.
The glimpse shows the thread's root and its last turn, each cut to this
many lines, and folds every turn between them into one line (FR-13)."
  :type 'natnum)

(defcustom scholia-thread-status-glyphs
  '((queued . "◷")
    (typing . "✎")
    (typed . "✓")
    (unconfirmed . "?")
    (delivered . "✓✓")
    (working . "⋯")
    (answered . "↩"))
  "Glyphs a thread view marks a turn with, by its review status.
The status is what `scholia-thread-status-function' gives the turn; a
status missing here draws no glyph."
  :type '(alist :key-type symbol :value-type string))


;;;; Appearance and behaviour

(defcustom scholia-annotation-editor 'minibuffer
  "Global input interface for `scholia-annotate' and `scholia-edit-annotation'.
`inline' opens a temporary field below the current document line, with
optional Corfu completion.  `minibuffer' uses `completing-read'."
  :type '(choice (const :tag "Minibuffer" minibuffer)
                 (const :tag "Inline field with optional Corfu" inline)))

(defcustom scholia-annotation-history-limit 200
  "How many past annotations are offered as recurring candidates."
  :type 'natnum)

(defcustom scholia-session-colors '("#E5C07B" "#8EF5DD" "#DD8EF5"
                                    "#CFF58E" "#F5988E" "#8EADF5")
  "Colours sessions are drawn in, taken in order, one session each.
Every annotation of a session wears its colour, whichever of them it is.
A buffer showing more sessions than there are colours here turns the hue
wheel on for the rest rather than giving two sessions one colour."
  :type '(repeat color)
  :set (lambda (symbol value)
         (set-default-toplevel-value symbol value)
         (when (fboundp 'scholia-redraw-colors)
           (scholia-redraw-colors))))

(defcustom scholia-reply-tint-step 0.35
  "How much of its saturation a reply loses against the note it answers.
Applied once per level of depth, so a reply to a reply fades twice."
  :type 'float)

(defcustom scholia-render-reply-indent 2
  "Columns a reply is set in past the note it answers."
  :type 'natnum)


(defcustom scholia-source-snapshot-mode 'bounded-full
  "Policy used to retain source text for later access.
`bounded-full' retains complete source that fits the configured limit.
`excerpts' retains only the line context already stored with annotations."
  :type '(choice (const bounded-full) (const excerpts)))

(defcustom scholia-source-snapshot-limit (* 256 1024)
  "Maximum number of bytes retained in a complete source snapshot."
  :type 'natnum)

(defcustom scholia-use-messages t
  "Whether scholia reports what it did in the echo area."
  :type 'boolean)

(defcustom scholia-show-revision-annotations nil
  "Whether working-tree buffers show annotations made against revisions."
  :type 'boolean)

(defcustom scholia-record-authors t
  "Whether a new annotation or reply stores who wrote it.
The author is the git `user.name' and `user.email' of the buffer's
repository.  It is stored whether or not `scholia-annotation-authors'
draws it."
  :type 'boolean)

(defcustom scholia-display t
  "Whether annotations are drawn.
Off, no underline and no note is drawn, yet every annotation stays
attached: it follows edits, saves and sends as a drawn one does.
`scholia-toggle-display' flips it in every buffer."
  :type 'boolean)

(defcustom scholia-annotation-authors nil
  "Whether stored authors are drawn under what they wrote.
Each is drawn in a pane of its own.  `scholia-toggle-annotation-authors'
flips it in every buffer."
  :type 'boolean)

(defcustom scholia-author-icon "nf-md-at"
  "Nerd Font glyph drawn in front of an author, or nil for none."
  :type '(choice (const :tag "None" nil) string))

(defcustom scholia-author-icon-fallback "@"
  "Character drawn in front of an author where the Nerd Font is missing."
  :type '(choice (const :tag "None" nil) string))

(defface scholia-author
  '((t :inherit shadow))
  "Face of the author drawn under a note or reply.")

(defcustom scholia-note-face-function #'scholia-color-note-face
  "Function choosing the face of a displayed note or reply.
Called with the session colour and reply depth (zero for the root).
Return a face name or face attributes.  This affects the read-only
panes, leaving source underlines and the editor alone."
  :type 'function)

(defcustom scholia-note-prefix nil
  "String to display before the root note of a thread, or nil.
The prefix belongs to the pane only.  It is never stored or exported."
  :type '(choice (const :tag "None" nil) string))

(defcustom scholia-annotation-column 85
  "Column where annotation text starts."
  :type 'natnum)

(defcustom scholia-note-width 80
  "Columns a note's line may take at most, its indentation included.
A note wraps at the window's edge or here, whichever comes first, so it
reads at the width code is written in; nil leaves it to the window."
  :type '(choice (const :tag "The window's width" nil) natnum))

(defcustom scholia-note-placement 'beside
  "Where a note is drawn against the last line it annotates.
`beside' draws it to the right of the line, from
`scholia-annotation-column'; `below' draws it on lines of its own under
the line, from the left edge.  `right' aligns rows to the window's
right edge, falling back to `beside' on older Cera versions."
  :type '(choice (const beside) (const below) (const right)))

(defcustom scholia-search-region-lines-delta 2
  "How many lines around its stored position annotated text is searched.
Applies when a file changed while `scholia-mode' was off."
  :type 'natnum)


;;;; Errors

(define-error 'scholia-error "Scholia error")

(define-error 'scholia-db-format-error
              "Session file carries no scholia version tag"
              'scholia-error)


;;;; Buffer-local state

(defvar-local scholia--session-state nil
  "Alist of per-session rendering and preservation state.")

(defvar-local scholia--colors-index-counter 0
  "Always increasing index stored with each annotation this buffer makes.
Kept for the record an annotation round-trips through; a session's colour
is what draws it.")

(defvar-local scholia--replies nil
  "Alist mapping a chain id to the replies drawn under its note.
Each entry is a list of conses of a reply's depth and its annotation,
in thread order.")

(defvar-local scholia--unplaced-annotations nil
  "Stored annotations this buffer could not be shown holding.
Nothing on screen stands for them, so every save folds them back into
the record as they are rather than writing a record without them.")

(defvar-local scholia--hidden-revision-annotations nil
  "Revision annotations intentionally not drawn in this buffer.")


;;;; Annotations

(defvar scholia-session-color-index-function #'ignore
  "Function numbering a session this buffer holds no state for.
Set by `scholia-core' to the numbering the effective sessions give.
Without it a session no state names would take the number of the first,
and the two would be drawn in one colour.")

(defun scholia-session-color-index (session)
  "Return SESSION's index into `scholia-session-colors' in this buffer."
  (let ((entry (assoc-string session scholia--session-state)))
    (or (and entry (plist-get (cdr entry) :color-offset))
        (funcall scholia-session-color-index-function session)
        0)))

(defun scholia-annotation-p (overlay)
  "Return non-nil when OVERLAY is an annotation.
An overlay is an annotation exactly when it still lives in a buffer and
carries annotation text in its `scholia-annotation' property."
  (and (overlayp overlay)
       (buffer-live-p (overlay-buffer overlay))
       (stringp (overlay-get overlay 'scholia-annotation))))

(defmacro scholia-ensure-annotation (spec &rest body)
  "Evaluate BODY only when SPEC's overlay is an annotation.
SPEC is a one-element list holding a form evaluating to an overlay,
which is evaluated exactly once and tested with `scholia-annotation-p'."
  (declare (indent 1) (debug ((form) body)))
  `(when (scholia-annotation-p ,(car spec))
     ,@body))

(provide 'scholia-vars)
;;; scholia-vars.el ends here
