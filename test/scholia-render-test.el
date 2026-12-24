;;; scholia-render-test.el --- Tests for the scholia note panes  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>

;;; Commentary:

;; A thread's native pane is drawn as its glimpse: the root and the last
;; turn clipped, every turn between folded into one line, and each turn
;; marked with the status `scholia-thread-status-function' gives it.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'seq)
(require 'scholia-test-helper)

(eval-and-compile
  (setq load-prefer-newer t)
  (require 'scholia-vars nil t)
  (require 'scholia-render nil t)
  (require 'scholia-core nil t))

(defconst scholia-render-test--source "alpha beta\ngamma delta\n"
  "Two lines the fixtures annotate.")

(defun scholia-render-test--panes ()
  "Return the text of every pane shown for the buffer's first chain."
  (mapcar #'cera-pane-text
          (cera-shown-panes
           (alist-get (overlay-get (car (car (scholia-buffer-chains)))
                                   'scholia--chain-id)
                      scholia-render--shown))))

(defun scholia-render-test--lines (from to)
  "Return the lines `line FROM' to `line TO' joined by newlines."
  (mapconcat (lambda (index) (format "line %d" index))
             (number-sequence from to) "\n"))

(defmacro scholia-render-test--with-thread (root replies &rest body)
  "Evaluate BODY in a buffer annotated with ROOT and REPLIES under it.
ROOT is the note's text and REPLIES the texts of its replies, in order."
  (declare (indent 2) (debug (form form body)))
  `(scholia-test-with-session-directory
     (scholia-test-with-temp-file-buffer _buffer scholia-render-test--source
       (setq-local scholia-session "render")
       (setq-local scholia-project-root-function (lambda () nil))
       (let ((scholia-annotation-authors nil)
             (scholia-record-authors nil))
         (scholia-mode 1)
         (goto-char 1)
         (scholia-annotate ,root)
         (let ((root-id (scholia-core--chain-id (car (scholia-buffer-chains)))))
           (dolist (reply ,replies)
             (scholia-reply-to reply root-id)))
         ,@body))))

(ert-deftest scholia-render-custom-right-placement ()
  "Right placement uses Cera's inset, or the configured column on older Cera."
  (let ((scholia-note-placement 'right)
        (scholia-annotation-column 12))
    (cl-letf (((symbol-function 'cera--display-widths) (lambda () '((nil . 24)))))
      (scholia-render-test--with-thread "note" nil
        (let* ((shown (cdar scholia-render--shown))
               (overlay (car (cera-shown-overlays shown))))
          (should (equal (overlay-get overlay 'before-string)
                         (if (boundp 'cera-pane-right-padding)
                             "        note"
                           "  note"))))))))

(ert-deftest scholia-render-custom-note-style-keeps-the-original-text ()
  "A prefix decorates the root only.  The face receives the reply depth."
  (let ((scholia-note-prefix "Note: ")
        (scholia-note-face-function (lambda (_color depth)
                                      (if (zerop depth) 'bold 'italic))))
    (scholia-render-test--with-thread "check" '("yes")
      (should (equal (scholia-render-test--panes) '("Note: check" "yes")))
      (let* ((shown (cdar scholia-render--shown))
             (panes (cera-shown-panes shown)))
        (should (equal (mapcar #'cera-pane-face panes) '(bold italic))))
      (scholia-save-annotations)
      (let ((text (scholia-export-session "render" nil 'compact)))
        (should (string-match-p "check" text))
        (should-not (string-match-p "Note: " text))))))

(ert-deftest scholia-render-draws-a-thread-as-its-glimpse ()
  "AC-12: the root clipped before its fence, five replies folded, the last shown."
  (let ((scholia-thread-glimpse-lines 8)
        (scholia-thread-status-function nil))
    (scholia-render-test--with-thread
        (concat (scholia-render-test--lines 1 5) "\n```\n"
                (scholia-render-test--lines 7 11) "\n```\n"
                (scholia-render-test--lines 13 40))
        (mapcar (lambda (index) (format "reply %d" index)) (number-sequence 1 6))
      (should (equal (scholia-render-test--panes)
                     (list (concat (scholia-render-test--lines 1 5)
                                   "\n… 35 more lines")
                           "… 5 earlier replies"
                           "reply 6"))))))

(ert-deftest scholia-render-draws-a-short-thread-whole ()
  (let ((scholia-thread-status-function nil))
    (scholia-render-test--with-thread "note" '("only reply")
      (should (equal (scholia-render-test--panes) '("note" "only reply"))))))

(ert-deftest scholia-render-marks-each-turn-with-its-status ()
  "The status function is asked with the session and the stored turn."
  (let* ((asked nil)
         (scholia-thread-status-function
          (lambda (session turn)
            (push (list session (scholia-db-annotation-text turn)) asked)
            (if (equal (scholia-db-annotation-text turn) "note") 'delivered 'queued))))
    (scholia-render-test--with-thread "note" '("first" "second")
      (should (equal (scholia-render-test--panes)
                     (list (concat (alist-get 'delivered scholia-thread-status-glyphs)
                                   " note")
                           "… 1 earlier reply"
                           (concat (alist-get 'queued scholia-thread-status-glyphs)
                                   " second"))))
      (should (member '("render" "note") asked)))))

(ert-deftest scholia-render-draws-every-turn-where-views-are-off ()
  "A buffer drawing its own threads, as forge's does, is drawn as before."
  (let ((scholia-thread-glimpse-lines 1)
        (scholia-thread-status-function (lambda (_session _turn) 'queued)))
    (scholia-render-test--with-thread "one\ntwo" '("first" "second")
      (setq-local scholia-render-thread-views nil)
      (mapc #'scholia-render-chain (scholia-buffer-chains))
      (should (equal (scholia-render-test--panes) '("one\ntwo" "first" "second"))))))

(provide 'scholia-render-test)
;;; scholia-render-test.el ends here
