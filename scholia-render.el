;;; scholia-render.el --- Note display  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Maintainer: Sören Nikolaus <soeren@code17.io>
;; URL: https://github.com/srnnkls/scholia
;; Keywords: convenience, tools

;; This file is not part of GNU Emacs.

;;; Commentary:

;; A chain's note is a read-only `cera' pane shown beside the chain's
;; last line, from `scholia-annotation-column' on, with each reply a pane
;; of its own under it.
;; Nothing is written to the buffer, so an annotated file stays untouched
;; and undo never sees a note.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'cera)
(require 'scholia-vars)
(require 'scholia-color)
(require 'scholia-db)
(require 'scholia-edit)
(require 'scholia-thread)

(declare-function scholia-chain-thread "scholia-core" (chain))

(defvar-local scholia-render--shown nil
  "Alist of chain ids and the panes showing their notes.")

(defvar-local scholia-render-thread-views t
  "Whether this buffer draws its notes as review thread views.
On, a thread is drawn as its glimpse, the root and the last turn cut to
`scholia-thread-glimpse-lines' with every turn between folded into one
line, and each turn is marked with the glyph of its review status.  A
buffer drawing threads of its own, as forge's diff buffers do, turns it
off and is drawn every turn whole and unmarked.")

(defvar-local scholia-render--expanded nil
  "Chain ids drawn as the thread in place, every turn whole.")

(defvar-local scholia-render--hidden nil
  "Chain ids whose notes are not drawn while a composer stands for them.")


;;;; Finding a note

(defun scholia-render--notes ()
  "Return every note shown in the current buffer."
  (mapcar #'cdr scholia-render--shown))


;;;; Laying out the text

(defun scholia-render--author-pane (id author indent)
  "Return the pane ID naming AUTHOR, set in by INDENT, or nil for none.
It is drawn in `scholia-author', so it reads as a byline under what was
written rather than as more of it."
  (when (and scholia-annotation-authors author)
    (cera-pane :id id :kind 'readonly :bracket nil :indent indent
               :max-width scholia-note-width :face 'scholia-author
               :text (concat (when-let* ((glyph (scholia-edit-glyph
                                                 scholia-author-icon
                                                 scholia-author-icon-fallback)))
                               (concat glyph " "))
                             author))))

(defun scholia-render--marker (chain)
  "Return a function marking a turn's text of CHAIN with its status glyph.
It is called with a turn and its text and returns the text, behind the
glyph `scholia-thread-status-glyph' gives where there is one.  The
session and the stored root are read only while a status function is
set, so a buffer drawing no status reads nothing from the store."
  (if-let* ((thread (and scholia-render-thread-views
                         scholia-thread-status-function
                         (scholia-chain-thread chain))))
      (lambda (turn text)
        (if-let* ((glyph (scholia-thread-status-glyph
                          (plist-get thread :session)
                          (if (eq turn 'root) (plist-get thread :root) turn))))
            (concat glyph " " text)
          text))
    (lambda (_turn text) text)))

(defun scholia-render--glimpse (chain-id text replies)
  "Return what the glimpse of CHAIN-ID shows, or nil while it is drawn whole.
TEXT is the root's note and REPLIES the replies under it as conses of
their index, depth and annotation.  The value is a plist: `:text' the
root's note clipped, `:replies' the replies shown, the last one clipped,
and `:folded' the number folded away."
  (when (and scholia-render-thread-views
             (not (scholia-render-expanded-p chain-id)))
    (let ((glimpse (scholia-thread-elide
                    (cons (list :text text) (mapcar #'cddr replies))
                    scholia-thread-glimpse-lines)))
      (list :text (scholia-db-annotation-text (plist-get glimpse :root))
            :replies (when-let* ((last (plist-get glimpse :last)))
                       (pcase-let ((`(,index ,depth . ,_) (car (last replies))))
                         (list (cons index (cons depth last)))))
            :folded (plist-get glimpse :folded)))))

(defun scholia-render--panes (chain &optional whole)
  "Return the panes showing CHAIN's note and each reply under it.
A reply is set in by `scholia-render-reply-indent' columns per level,
and each of them is followed by a pane naming its author while
`scholia-annotation-authors' is on.  While the thread is drawn as its
glimpse, the replies between the note and the last one are folded into
one line under the note; WHOLE draws every turn whatever the view.  Each
turn is marked with its status glyph."
  (let* ((head (car chain))
         (chain-id (overlay-get head 'scholia--chain-id))
         (owner (overlay-get head 'scholia--owner))
         (revision (overlay-get head 'scholia-core--revision))
         (replies (seq-map-indexed (lambda (entry index) (cons index entry))
                                   (alist-get chain-id scholia--replies)))
         (mark (scholia-render--marker chain))
         (glimpse (and (not whole)
                       (scholia-render--glimpse
                        chain-id (overlay-get head 'scholia-annotation) replies)))
         (folded (or (plist-get glimpse :folded) 0)))
    (delq nil
          (append
           (list (cera-pane :id chain-id :kind 'readonly :bracket nil
                            :max-width scholia-note-width
                            :face (funcall scholia-note-face-function
                                           (scholia-render-color owner chain-id) 0)
                            :text (concat scholia-note-prefix
                                          (funcall mark 'root
                                                   (if glimpse
                                                       (plist-get glimpse :text)
                                                     (overlay-get head 'scholia-annotation)))
                                          (and revision (format " [%s]" revision))))
                 (scholia-render--author-pane (cons chain-id 'author)
                                              (get chain-id 'scholia-author) 0)
                 (and (> folded 0)
                      (cera-pane :id (cons chain-id 'folded) :kind 'readonly
                                 :max-width scholia-note-width
                                 :bracket nil :indent scholia-render-reply-indent
                                 :face (funcall scholia-note-face-function
                                                (scholia-render-color owner chain-id) 1)
                                 :text (scholia-thread-folded folded))))
           (apply
            #'append
            (mapcar
             (pcase-lambda (`(,index ,depth . ,reply))
               (let ((indent (* depth scholia-render-reply-indent)))
                 (list (cera-pane :id (cons chain-id index) :kind 'readonly
                                  :max-width scholia-note-width
                                  :bracket nil :indent indent
                                  :face (funcall scholia-note-face-function
                                                 (scholia-render-color owner chain-id reply)
                                                 depth)
                                  :text (funcall mark reply
                                                 (scholia-db-annotation-text reply)))
                       (scholia-render--author-pane
                        (list chain-id index 'author)
                        (scholia-db-annotation-author reply) indent))))
             (if glimpse (plist-get glimpse :replies) replies)))))))


;;;; Drawing

(defun scholia-render-chain (chain)
  "Show CHAIN's note beside the last line it covers, replacing any shown.
Return the shown note, or nil for an empty CHAIN or while
`scholia-display' is off."
  (when chain
    (let ((chain-id (overlay-get (car chain) 'scholia--chain-id)))
      (scholia-render-forget chain-id)
      (when (and scholia-display (not (memq chain-id scholia-render--hidden)))
        (let* ((column (pcase scholia-note-placement
                         ('beside scholia-annotation-column)
                         ('right (if (boundp 'cera-pane-right-padding)
                                     'right
                                   scholia-annotation-column))))
               (shown (cera-pane-show (scholia-render--panes chain)
                                      (overlay-end (car (last chain)))
                                      column)))
          (push (cons chain-id shown) scholia-render--shown)
          shown)))))

(defun scholia-render-whole-lines (chain)
  "Return how many lines CHAIN's thread takes drawn whole, as in place.
Each pane counts the lines its text holds, wrapping aside."
  (seq-reduce (lambda (count pane)
                (+ count 1 (seq-count (lambda (char) (eq char ?\n))
                                      (cera-pane-text pane))))
              (scholia-render--panes chain t)
              0))

(defun scholia-render-expanded-p (chain-id)
  "Return non-nil when CHAIN-ID is drawn as the thread in place."
  (and (memq chain-id scholia-render--expanded) t))

(defun scholia-render-set-expanded (chain-id expanded)
  "Draw CHAIN-ID as the thread in place when EXPANDED, else as its glimpse.
The note is drawn again by the caller."
  (setq scholia-render--expanded
        (if expanded
            (cl-adjoin chain-id scholia-render--expanded)
          (delq chain-id scholia-render--expanded))))

(defun scholia-render-set-hidden (chain-id hidden)
  "Leave CHAIN-ID's note undrawn while HIDDEN, removing the one shown.
Drawing it again once HIDDEN is nil is the caller's."
  (if hidden
      (progn (setq scholia-render--hidden (cl-adjoin chain-id scholia-render--hidden))
             (scholia-render-forget chain-id))
    (setq scholia-render--hidden (delq chain-id scholia-render--hidden))))

(defun scholia-render-note (chain)
  "Return the string drawn for CHAIN's note, or nil when nothing is."
  (when-let* ((shown (alist-get (overlay-get (car chain) 'scholia--chain-id)
                                scholia-render--shown))
              (overlay (car (cera-shown-overlays shown))))
    (or (overlay-get overlay 'before-string)
        (overlay-get overlay 'after-string))))

(defun scholia-render-forget (chain-id)
  "Remove the note shown for CHAIN-ID."
  (when-let* ((shown (alist-get chain-id scholia-render--shown)))
    (cera-pane-remove shown)
    (setq scholia-render--shown (assq-delete-all chain-id scholia-render--shown))))

(defun scholia-render-clear ()
  "Remove every note of the current buffer."
  (mapc #'cera-pane-remove (scholia-render--notes))
  (setq scholia-render--shown nil))

(defvar-local scholia-render--emphasized nil
  "Chain ids drawn as the annotations point is in.")

(defvar-local scholia-render-color-function nil
  "Function choosing the colour a note or reply is drawn in, or nil.
Called with the OWNER, CHAIN-ID and REPLY `scholia-render-color' is,
it returns a colour or nil for the session's own.  A buffer whose notes
are coloured by something other than the session they belong to, such
as their author, sets it.")

(defun scholia-render-color (owner chain-id &optional reply)
  "Return the colour a chain of OWNER named CHAIN-ID is drawn in.
REPLY is the annotation of a reply under the chain, drawn in its own
colour, or nil for the chain's note and the text it underlines.  The
colour is what `scholia-render-color-function' gives, or the session's
own, lit a step off the theme while point is in the annotation, so the
underline on the text and the note beside it move together."
  (let ((own (scholia-color-on-theme
              (or (and scholia-render-color-function
                       (funcall scholia-render-color-function
                                owner chain-id reply))
                  (scholia-color-for-index (scholia-session-color-index owner))))))
    (if (scholia-render-emphasized-p chain-id)
        (scholia-color-emphasis-color own)
      own)))

(defun scholia-render-highlight-face (owner chain-id)
  "Return the face underlining a chain of OWNER named CHAIN-ID, or nil.
Nil while `scholia-display' is off, so the text reads as unannotated."
  (and scholia-display
       (scholia-color-highlight-face (scholia-render-color owner chain-id))))

(defun scholia-render-emphasized-p (chain-id)
  "Return non-nil when CHAIN-ID's note is drawn as one point is in."
  (and (member chain-id scholia-render--emphasized) t))

(defun scholia-render-set-emphasis (chain-ids)
  "Draw the notes of CHAIN-IDS as the ones point is in.
Return the ids whose state changed, which are the notes a caller has to
draw again; point staying inside the same annotations changes nothing."
  (let ((changed (append (seq-difference chain-ids scholia-render--emphasized)
                         (seq-difference scholia-render--emphasized chain-ids))))
    (setq scholia-render--emphasized chain-ids)
    changed))

(defun scholia-render-emphasis-clear ()
  "Forget which notes were drawn as the ones point is in."
  (setq scholia-render--emphasized nil))

(provide 'scholia-render)
;;; scholia-render.el ends here
