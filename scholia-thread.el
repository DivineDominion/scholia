;;; scholia-thread.el --- Reply threads  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Maintainer: Sören Nikolaus <soeren@code17.io>
;; URL: https://github.com/srnnkls/scholia
;; Keywords: convenience, tools

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Replies form a tree over a candidate set of annotations: a reply names
;; the annotation it answers by id and holds no position of its own.  The
;; tree is read from the candidate set alone, so a reply whose parent is
;; not in it heads a thread of its own rather than being dropped.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'scholia-db)
(require 'scholia-color)

(defconst scholia-thread--indent-width 2
  "Columns a reply is set in past the annotation it answers.")

(defconst scholia-thread--continuation-string "┆ "
  "Opens a line continuing the note above rather than a note of its own.")


;;;; The tree model

(defun scholia-thread-root-p (annotation &optional annotations)
  "Return non-nil when ANNOTATION heads a thread.
An annotation answering none of them does.  Given the candidate set
ANNOTATIONS, one answering an annotation outside it does as well, so an
orphaned reply heads a thread of its own instead of leaving with the
parent it lost.  Without ANNOTATIONS the parent is taken to be there."
  (let ((parent (scholia-db-annotation-reply-to annotation)))
    (or (null parent)
        (and annotations
             (not (seq-find (lambda (candidate)
                              (equal (scholia-db-annotation-id candidate)
                                     parent))
                            annotations))))))

(defun scholia-thread-children (annotation annotations)
  "Return the replies among ANNOTATIONS answering ANNOTATION directly.
They come in the order ANNOTATIONS holds them, and the replies they
carry themselves are not among them."
  (let ((id (scholia-db-annotation-id annotation)))
    (seq-filter (lambda (candidate)
                  (and (scholia-db-annotation-reply-p candidate)
                       (equal (scholia-db-annotation-reply-to candidate) id)))
                annotations)))

(defun scholia-thread-walk (annotations function)
  "Return the results of FUNCTION over the threads of ANNOTATIONS.
FUNCTION is called with an annotation and its depth, depth-first in
pre-order over each thread ANNOTATIONS heads, in the order ANNOTATIONS
holds them and each root at depth 0.  An annotation no root reaches is
walked as a root of its own once the roots are done, so nothing is left
unvisited, and no annotation is visited twice however its `:reply-to'
points, so a cycle an imported session carries terminates."
  (let ((visited nil)
        (results nil))
    (cl-labels
        ((descend (annotation depth)
           (let ((id (scholia-db-annotation-id annotation)))
             (unless (member id visited)
               (push id visited)
               (push (funcall function annotation depth) results)
               (dolist (child (scholia-thread-children annotation annotations))
                 (descend child (1+ depth)))))))
      (dolist (annotation annotations)
        (when (scholia-thread-root-p annotation annotations)
          (descend annotation 0)))
      (dolist (annotation annotations)
        (descend annotation 0)))
    (nreverse results)))


;;;; What a send carries

(defun scholia-thread--stored-turns (session-file)
  "Return a table of the turns SESSION-FILE stores, keyed by their ids."
  (let ((turns (make-hash-table :test #'equal)))
    (dolist (file (scholia-db-files session-file))
      (dolist (turn (scholia-db-record-annotations
                     (scholia-db-record session-file file)))
        (puthash (scholia-db-annotation-id turn) turn turns)))
    turns))

(defun scholia-thread--undelivered-p (turn)
  "Return non-nil when a bound session's send still carries TURN.
TURN must be the user's and hold no send: a review send is pending while
`:queued' and typed to a receiver from `:typing' on, and any other send
counts as delivered (AD-17)."
  (and (eq (scholia-db-annotation-author-kind turn) 'user)
       (null (scholia-db-annotation-sends turn))))

(defun scholia-thread-select-send (session-file entries)
  "Return what a send from SESSION-FILE carries of ENTRIES.
ENTRIES are files consed onto their turns, as `scholia-herdr-annotations'
gives them, and the value has that shape, an entry left with no turn
dropped.  A session bound to an agent applies the delivery filter: a
turn with a `:typing' or later send to any receiver, one holding a
pending `:queued' send and one an agent wrote are dropped, and a send
review did not make counts as delivered (AD-17).  A turn is judged by
what SESSION-FILE stores of it as well, since a buffer's roots carry no
sends.  An unbound session keeps ENTRIES as they are.  Every send path
selects through this one function (TR-1, AD-16)."
  (if (not (scholia-db-session-review-agent session-file))
      entries
    (let ((stored (scholia-thread--stored-turns session-file)))
      (seq-filter
       #'cdr
       (mapcar
        (lambda (entry)
          (cons (car entry)
                (seq-filter
                 (lambda (turn)
                   (let ((kept (gethash (scholia-db-annotation-id turn) stored)))
                     (and (scholia-thread--undelivered-p turn)
                          (or (null kept) (scholia-thread--undelivered-p kept)))))
                 (cdr entry))))
        entries)))))


;;;; Turns a send has frozen

(defun scholia-thread-read-only-p (turn)
  "Return non-nil when TURN can no longer be edited or deleted.
A review send of it typing, typed or delivered to any receiver freezes
it, and a correction is a new turn; a queued send and a send review did
not make leave it editable (AD-11, AD-17)."
  (seq-some (lambda (send)
              (and (scholia-db-send-review-p send)
                   (or (scholia-db-send-typing send)
                       (scholia-db-send-typed send)
                       (scholia-db-send-delivered send))))
            (scholia-db-annotation-sends turn)))

(defun scholia-thread-refuse-read-only (turns)
  "Signal a `user-error' when one of TURNS is `scholia-thread-read-only-p'."
  (when (seq-some #'scholia-thread-read-only-p turns)
    (user-error "A turn typed to an agent is read-only; add a new turn instead")))


;;;; Elision

(defun scholia-thread-clip (text lines &optional hint)
  "Return TEXT cut to its first LINES lines, saying how many more there are.
The cut never falls inside a code fence: one still open at line LINES is
cut before it opens.  Cut text ends in `… N more lines', followed by
HINT when given; TEXT within LINES lines comes back as it is (AD-9,
FR-13)."
  (ignore text lines hint)
  (error "Not implemented"))

(defun scholia-thread-elide (thread lines)
  "Return the glimpse of THREAD, its turns elided to fit a pane.
THREAD is the thread's turns, its root first.  The value is a plist:
`:root' the root, `:last' the last turn or nil for a root alone, each
with its text clipped to LINES by `scholia-thread-clip', and `:folded'
the number of turns between them, drawn as `… N earlier replies'
\(FR-13, AD-7, AC-12)."
  (ignore thread lines)
  (error "Not implemented"))


;;;; The renderer

(defun scholia-thread-render (annotations &optional color)
  "Insert the threads of ANNOTATIONS at point, a line per line of note.
COLOR is the colour of the session they were read from, defaulting to
the first of `scholia-session-colors'; a reply is set in the tint of that
colour its depth gives it.
Every note is set in one step past the note it answers, and a note
carrying several lines sets each of them there, so its own lines stay
flush with one another and every reply still reads as the deeper one.
A line continuing the note above it opens with
`scholia-thread--continuation-string' where a note of its own opens with
as many spaces, since the indent alone leaves a continuation line and a
sibling reply carrying the same text identical.  Each line is a button of
its own carrying the annotation in the `scholia-annotation' property, so
a multi-line note answers wherever it is clicked."
  (let ((color (or color (scholia-color-for-index 0))))
    (scholia-thread-walk
     annotations
     (lambda (annotation depth)
       (let ((indent (make-string (* depth scholia-thread--indent-width) ?\s))
             (opening (make-string (length scholia-thread--continuation-string)
                                   ?\s))
             (face (scholia-color-note-face color depth))
             (lines (split-string (scholia-db-annotation-text annotation) "\n")))
         (dolist (line lines)
           (insert indent opening)
           (insert-text-button line
                               'scholia-annotation annotation
                               'face face)
           (insert "\n")
           (setq opening scholia-thread--continuation-string)))))))

(provide 'scholia-thread)
;;; scholia-thread.el ends here
