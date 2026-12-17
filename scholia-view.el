;;; scholia-view.el --- Thread views  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Maintainer: Sören Nikolaus <soeren@code17.io>
;; URL: https://github.com/srnnkls/scholia
;; Keywords: convenience, tools

;; This file is not part of GNU Emacs.

;;; Commentary:

;; A thread is seen in three views, each one step further out: the
;; glimpse, its native pane drawn elided; the thread in place, the pane
;; unelided while it fits the window; and the reading view, a buffer of
;; its own shown over the code or as a transcript popup.  A step command
;; and its inverse move between them, and a reply is one action from
;; each.

;;; Code:

(require 'scholia-vars)
(require 'scholia-db)
(require 'scholia-thread)
(require 'scholia-core)

(declare-function cera-slide-over "cera-frame" (buffer window keep-line on-close))
(declare-function lectio-render "lectio" (markdown &optional code))


;;;; The reading view

(defun scholia-view-reading-buffer (session file thread)
  "Return the reading view of THREAD of FILE in SESSION, built afresh.
THREAD is the thread's turns, its root first.  The buffer opens with the
anchor's stored text and holds one section per turn, its author and the
status `scholia-thread-status-function' gives over its text, rendered by
`lectio-render' where lectio is installed and as plain text otherwise.
It is rebuilt on every open and killed when the view closes (FR-15,
AD-8)."
  (ignore session file thread)
  (require 'lectio nil t)
  (error "Not implemented"))


;;;; The thread pane

(defun scholia-view-hide-thread (file root-id)
  "Hide the pane of the thread ROOT-ID heads in every buffer visiting FILE.
The thread composer hides it while it is open, so the thread is not
drawn twice (FR-17, AD-12); `scholia-view-show-thread' undoes it."
  (ignore file root-id)
  (error "Not implemented"))

(defun scholia-view-show-thread (file root-id)
  "Draw the pane of the thread ROOT-ID heads in every buffer visiting FILE.
It undoes `scholia-view-hide-thread', drawing the thread as the store
holds it then (FR-17)."
  (ignore file root-id)
  (error "Not implemented"))


;;;; Stepping between the views

(defun scholia-view-step ()
  "Step the thread at point one view out: glimpse, thread, reading view.
The thread is drawn in place, unelided, while its pane's line count fits
the window body; one that does not steps from the glimpse straight to
the reading view.  The reading view is a `cera-slide-over' of the thread
where child frames are available, else the transcript popup of
`scholia-thread-popup-function', else the thread buffer in a
`display-buffer' window (FR-14, FR-15, AD-7, AD-8)."
  (interactive)
  (error "Not implemented"))

(defun scholia-view-step-back ()
  "Step the thread at point one view in, the inverse of `scholia-view-step'.
The reading view closes back to the thread in place, or to the glimpse
for a thread that does not fit, and the thread in place to the glimpse
\(FR-14, AD-7)."
  (interactive)
  (error "Not implemented"))

(provide 'scholia-view)
;;; scholia-view.el ends here
