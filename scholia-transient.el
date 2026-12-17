;;; scholia-transient.el --- Command menu  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Maintainer: Sören Nikolaus <soeren@code17.io>
;; URL: https://github.com/srnnkls/scholia
;; Keywords: convenience, tools

;; This file is not part of GNU Emacs.

;;; Commentary:

;; `scholia-dispatch' offers every scholia command from one menu.

;;; Code:

(require 'transient)
(require 'scholia-vars)

(defvar global-scholia-mode)

(declare-function scholia-herdr-send "scholia-herdr")
(declare-function scholia-herdr-send-region "scholia-herdr" (&optional beg end))
(declare-function scholia-herdr-send-file "scholia-herdr")
(declare-function scholia-herdr-send-session "scholia-herdr" (session))
(declare-function scholia-session-switch "scholia-session" (name &optional keep-shown))
(declare-function scholia-session-clear "scholia-session" (name &optional all))
(declare-function scholia-session--read-name "scholia-session" (prompt))

(defun scholia-transient--herdr-p ()
  "Return non-nil when annotations can be sent through herdr."
  (or (featurep 'scholia-herdr) (locate-library "scholia-herdr")))

(defun scholia-transient--on-off (label value)
  "Return LABEL followed by whether VALUE is on."
  (format "%s (%s)" label (if value "on" "off")))

(defun scholia-transient-send ()
  "Send the annotations in the region, or the one at point, through herdr."
  (interactive)
  (require 'scholia-herdr)
  (call-interactively (if (use-region-p)
                          #'scholia-herdr-send-region
                        #'scholia-herdr-send)))

(defun scholia-transient-send-file ()
  "Send every annotation of this file through herdr."
  (interactive)
  (require 'scholia-herdr)
  (call-interactively #'scholia-herdr-send-file))

(defun scholia-transient-send-session ()
  "Send every annotation of a session through herdr."
  (interactive)
  (require 'scholia-herdr)
  (call-interactively #'scholia-herdr-send-session))

(defun scholia-transient-switch-keeping-shown (name)
  "Annotate into session NAME, still drawing the sessions drawn until now."
  (interactive (progn (require 'scholia-session)
                      (list (scholia-session--read-name "Switch to session: "))))
  (scholia-session-switch name t))

(defun scholia-transient-clear-all (name)
  "Take every annotation out of session NAME."
  (interactive (progn (require 'scholia-session)
                      (list (scholia-session--read-name
                             "Clear every annotation of session: "))))
  (scholia-session-clear name t))

(transient-define-prefix scholia-dispatch ()
  "Annotate, manage sessions and send from one menu.
An action the dashboard also offers is on the key the dashboard binds it
to, so the two menus can be read as one."
  [["Annotate"
    ("a" "annotate" scholia-annotate)
    ("e" "edit" scholia-edit-annotation)
    ("r" "reply" scholia-view-reply)
    ("x" "delete" scholia-delete-annotation)
    ("]" "next" scholia-goto-next-annotation :transient t)
    ("[" "previous" scholia-goto-previous-annotation :transient t)
    ("/" "search" scholia-search)]
   ["Session"
    ("n" "new, annotating into it" scholia-session-create)
    ("j" "switch" scholia-session-switch)
    ("J" "switch, keep shown" scholia-transient-switch-keeping-shown)
    ("h" "show or hide" scholia-session-toggle)
    ("X" "clear sent" scholia-session-clear)
    ("M-X" "clear all" scholia-transient-clear-all)
    ("K" "delete" scholia-session-delete)
    ("R" "rename" scholia-session-rename)
    ("P" "assign to project" scholia-session-assign-project)]
   ["Send"
    ("s" "at point or region" scholia-transient-send
     :if scholia-transient--herdr-p)
    ("F" "file" scholia-transient-send-file :if scholia-transient--herdr-p)
    ("S" "session" scholia-transient-send-session :if scholia-transient--herdr-p)
    ("E" "export" scholia-export)
    ("M-E" "export session" scholia-export-session)]
   ["View"
    ("t" scholia-toggle-display
     :description (lambda () (scholia-transient--on-off "display" scholia-display)))
    ("A" scholia-toggle-annotation-authors
     :description (lambda () (scholia-transient--on-off
                              "authors" scholia-annotation-authors)))
    ("G" global-scholia-mode
     :description (lambda () (scholia-transient--on-off
                              "everywhere" (bound-and-true-p global-scholia-mode))))
    ("o" "step out to the thread" scholia-view-step)
    ("b" "step back to the glimpse" scholia-view-step-back)
    ("i" "dashboard" scholia-status)]])

(provide 'scholia-transient)
;;; scholia-transient.el ends here
