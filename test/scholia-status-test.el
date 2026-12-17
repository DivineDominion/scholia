;;; scholia-status-test.el --- Tests for the scholia status dashboard  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'scholia-test-helper)

(eval-and-compile
  (setq load-prefer-newer t)
  (require 'scholia-vars nil t)
  (require 'scholia-db nil t)
  (require 'scholia-session nil t)
  (require 'scholia-export nil t)
  (require 'scholia-search nil t)
  (require 'scholia-thread nil t)
  (require 'scholia-filter nil t))

(eval-when-compile
  (when (bound-and-true-p byte-compile-current-file)
    (require 'scholia-status)))

(declare-function scholia-herdr--entry "scholia-herdr")

(defun scholia-status-test--annotation (id text &optional reply-to)
  "Return annotation ID carrying TEXT and optionally replying to REPLY-TO."
  (list :id id
        :beg (unless reply-to 1) :end (unless reply-to 5)
        :text text :annotated-text (unless reply-to "text")
        :line (unless reply-to 1) :line-text (unless reply-to "text")
        :column (unless reply-to 0) :end-column (unless reply-to 4)
        :color 0 :position :margin :reply-to reply-to :sends nil))

(ert-deftest scholia-status-01-renders-filtered-threaded-sections ()
  (require 'scholia)
  (should-not (featurep 'scholia-status))
  (require 'scholia-status)
  (let* ((root (scholia-status-test--annotation "root" "keep root"))
         (reply (scholia-status-test--annotation "reply" "keep reply" "root"))
         (hidden (scholia-status-test--annotation "hidden" "drop this"))
         (candidates (list (list :session "alpha" :file "/tmp/one.el" :annotation root)
                           (list :session "alpha" :file "/tmp/one.el" :annotation reply)
                           (list :session "beta" :file "/tmp/two.el" :annotation hidden)))
         (filtered (seq-take candidates 2))
         (received nil)
         (walked nil))
    (scholia-test-with-session-directory
      (cl-letf (((symbol-function 'scholia-search-annotations)
                 (lambda () candidates))
                ((symbol-function 'scholia-filter-parse)
                 (lambda (query) (setq received query) '(text . "keep")))
                ((symbol-function 'scholia-filter-apply)
                 (lambda (_filter input)
                   (should (equal input candidates))
                   filtered))
                ((symbol-function 'scholia-thread-walk)
                 (lambda (annotations function)
                   (setq walked annotations)
                   (list (funcall function root 0)
                         (funcall function reply 1)))))
        (let ((buffer (scholia-status)))
          (with-current-buffer buffer
            (should (string-match-p "keep root" (buffer-string)))
            (goto-char (point-min))
            (search-forward "keep root")
            (let ((section (magit-current-section)))
              (should (equal (scholia-status--section-value section) root))
              (should (equal (scholia-status--section-value (scholia-status--section-parent section))
                             "/tmp/one.el"))
              (should (equal (scholia-status--section-value
                              (scholia-status--section-parent
                               (scholia-status--section-parent section)))
                             "alpha")))))
        (let ((buffer (scholia-status-filter "text:keep")))
          (should (equal received "text:keep"))
          (should (equal walked (list root reply)))
          (with-current-buffer buffer
            (should (string-match-p "keep root" (buffer-string)))
            (should (string-match-p "keep reply" (buffer-string)))
            (should-not (string-match-p "drop this" (buffer-string)))
            (goto-char (point-min))
            (search-forward "keep reply")
            (let ((section (magit-current-section)))
              (should (equal (scholia-status--section-value section) reply))
              (should (equal (scholia-status--section-value (scholia-status--section-parent section))
                             "/tmp/one.el"))
              (should (equal (scholia-status--section-value
                              (scholia-status--section-parent
                               (scholia-status--section-parent section)))
                             "alpha")))))))))

(ert-deftest scholia-status-02-dispatches-marked-session-actions ()
  (require 'scholia-status)
  (let ((switched nil)
        (renamed nil)
        (exports nil))
    (cl-letf (((symbol-function 'scholia-session-switch)
               (lambda (name) (setq switched name)))
              ((symbol-function 'scholia-session-rename)
               (lambda (old new) (setq renamed (list old new))) )
              ((symbol-function 'scholia-export-session)
               (lambda (sessions &rest _) (push sessions exports))))
      (scholia-status-switch-session "review")
      (scholia-status-rename-session "review" "ready")
      (scholia-status-mark-session "ready")
      (scholia-status-mark-session "archive")
      (scholia-status-export-marked-sessions)
      (should (equal switched "review"))
      (should (equal renamed '("review" "ready")))
      (should (equal exports '(("ready" "archive")))))))

(ert-deftest scholia-status-03-jumps-histories-and-deletes-orphans ()
  (require 'scholia-status)
  (scholia-test-with-session-directory
    (let* ((file "/tmp/status-orphan.el")
           (session (scholia-session-file "review"))
           (kept (scholia-status-test--annotation "kept" "still here"))
           (orphan (scholia-status-test--annotation "orphan" "lost reply" "gone"))
           (record (scholia-db-make-record file (list kept orphan) "seed"))
           (entry (list :session "review" :record record :annotation orphan))
           (jumped nil)
           (history nil))
      (scholia-db-create-session session)
      (scholia-db-store-record session record)
      (cl-letf (((symbol-function 'scholia-search--jump)
                 (lambda (value) (setq jumped value)))
                ((symbol-function 'scholia-search-sends)
                 (lambda () (setq history t))))
        (scholia-status-jump entry)
        (scholia-status-show-send-history entry)
        (should (eq jumped entry))
        (should history))
      (scholia-status-delete (list entry))
      (should (equal (mapcar #'scholia-db-annotation-id
                             (scholia-db-record-annotations
                              (scholia-db-record session file)))
                     '("kept"))))))

(ert-deftest scholia-status-04-compact-send-renders-as-every-send ()
  "A compact send goes through the one renderer, under its sessions' heading."
  (require 'scholia-status)
  (let* ((first (scholia-status-test--annotation "one" "first hunk"))
         (second (scholia-status-test--annotation "two" "second hunk"))
         (record (scholia-db-make-record "/tmp/a.el" (list first second) "seed"))
         (entries (list (list :session "review" :file "/tmp/a.el"
                              :record record :annotation first)
                        (list :session "draft" :file "/tmp/a.el"
                              :record record :annotation second)))
         rendered)
    (cl-letf (((symbol-function 'scholia-herdr-render)
               (lambda (scope groups &optional session)
                 (setq rendered (list scope groups session))
                 "section")))
      (should (equal (scholia-status--payload entries 'compact) "section"))
      (should (equal rendered
                     `(status (("/tmp/a.el" ,first ,second)) "review, draft"))))))

(ert-deftest scholia-status-04-sends-selected-hunks-as-one-batch ()
  (require 'scholia-status)
  (scholia-test-with-session-directory
    (let* ((file "/tmp/status-send.el")
           (session (scholia-session-file "review"))
           (first (scholia-status-test--annotation "one" "first hunk"))
           (second (scholia-status-test--annotation "two" "second hunk"))
           (selected (list (list :session "review" :file file :annotation first)
                           (list :session "review" :file file :annotation second)))
           (entry '(agent . "target"))
           (entries 0)
           (renders nil)
           (sends nil)
           (scholia-herdr-send-format 'rustc))
      (scholia-db-create-session session)
      (scholia-db-store-record
       session (scholia-db-make-record file (list first second) "seed"))
      (cl-letf (((symbol-function 'scholia-herdr--entry)
                 (lambda () (setq entries (1+ entries)) entry))
                ((symbol-function 'scholia-export-render)
                 (lambda (annotations &rest _)
                   (push annotations renders)
                   "first hunk\nsecond hunk"))
                ((symbol-function 'scholia-herdr--send)
                 (lambda (annotations payload format scope persist)
                   (let* ((target (scholia-herdr--entry))
                          (send (scholia-db-make-send
                                 :kind (car target) :target (cdr target)
                                 :label "agent · target" :format format :scope scope)))
                     (push (list annotations payload format scope target) sends)
                     (funcall persist
                              (mapcar (lambda (annotation)
                                        (scholia-db-annotation-add-send annotation send))
                                      annotations)
                              send)))))
        (scholia-status-send selected)
        (should (= entries 1))
        (should (equal renders (list (list first second))))
        (should (= (length sends) 1))
        (should (equal (car (car sends)) (list first second)))
        (should (equal (nth 1 (car sends)) "first hunk\nsecond hunk"))
        (let ((stored (scholia-db-record session file)))
          (should (equal (mapcar #'scholia-db-annotation-id
                                 (scholia-db-record-annotations stored))
                         '("one" "two")))
          (should (equal
                   (mapcar (lambda (annotation)
                             (mapcar #'scholia-db-send-target
                                     (scholia-db-annotation-sends annotation)))
                           (scholia-db-record-annotations stored))
                   '(("target") ("target")))))))))

(defun scholia-status-test--line (text)
  "Return the dashboard line holding TEXT, its properties dropped."
  (save-excursion
    (goto-char (point-min))
    (search-forward text)
    (buffer-substring-no-properties (line-beginning-position)
                                    (line-end-position))))

(ert-deftest scholia-status-05-draws-one-line-headings-marks-and-state ()
  (require 'scholia-status)
  (scholia-test-with-session-directory
    (let ((scholia-project-root-function (lambda () nil))
          (default-session (default-value 'scholia-session))
          (sent (plist-put (scholia-status-test--annotation "a" "sent note")
                           :sends (list (scholia-db-make-send
                                         :kind 'agent :target "t1")))))
      (unwind-protect
          (progn
            (dolist (name '("old" "new"))
              (scholia-db-create-session (scholia-session-file name)))
            (scholia-db-store-record
             (scholia-session-file "old")
             (scholia-db-make-record
              "/tmp/old.el"
              (list sent (scholia-status-test--annotation "b" "the reply" "a"))
              "c"))
            (scholia-db-store-record
             (scholia-session-file "new")
             (scholia-db-make-record
              "/tmp/new.el"
              (list (scholia-status-test--annotation "c" "open note"))
              "c"))
            (setq-default scholia-session "new")
            (with-current-buffer (scholia-status)
              (should-not (string-match-p "%s" (buffer-string)))
              (should (string-match-p "\\`Sessions 2  · 3 annotations · 1 unsent"
                                      (scholia-status-test--line "Sessions")))
              (should (string-match-p "● new  · 1 annotation · 1 unsent  · target"
                                      (scholia-status-test--line " new ")))
              (should (string-match-p "○ old  · 2 annotations  · hidden"
                                      (scholia-status-test--line " old ")))
              (should (string-match-p "\\`    /tmp/new\\.el  · 1\\'"
                                      (scholia-status-test--line "/tmp/new.el")))
              (should (string-match-p "\\`    ✓ sent note +L1 "
                                      (scholia-status-test--line "sent note")))
              (should (string-match-p "\\`      ↳ the reply\\'"
                                      (scholia-status-test--line "the reply")))
              (goto-char (point-min))
              (search-forward "open note")
              (scholia-status-mark)
              (should (string-prefix-p "* " (scholia-status-test--line "open note")))
              (should (equal (scholia-status-test--line "open note")
                             (progn (scholia-status-refresh)
                                    (scholia-status-test--line "open note"))))
              (scholia-status-unmark-all)
              (should (string-prefix-p "  " (scholia-status-test--line "open note")))))
        (setq-default scholia-session default-session)))))

(ert-deftest scholia-status-06-delete-keeps-a-drawn-annotation-deleted ()
  (require 'scholia-status)
  (scholia-test-with-session-directory
    (let ((scholia-project-root-function (lambda () nil))
          (scholia-autosave nil))
      (scholia-db-create-session (scholia-session-file "live"))
      (scholia-test-with-temp-file-buffer buffer "alpha beta\n"
        (setq-local scholia-session "live")
        (scholia-mode 1)
        (goto-char 1)
        (scholia-annotate "doomed")
        (scholia-save-annotations)
        (let ((entry (seq-find (lambda (entry)
                                 (equal (scholia-db-entry-session entry) "live"))
                               (scholia-search-annotations))))
          (scholia-status-delete (list entry)))
        (with-current-buffer buffer
          (should-not (scholia-buffer-chains))
          (scholia-save-annotations))
        (should-not (scholia-db-record-annotations
                     (scholia-db-record (scholia-session-file "live")
                                        (buffer-file-name buffer))))))))

(ert-deftest scholia-status-06-delete-refuses-a-typed-turn ()
  "The dashboard deletes no turn typed to an agent, and one sent otherwise."
  (require 'scholia-status)
  (scholia-test-with-session-directory
    (let ((scholia-project-root-function (lambda () nil))
          (scholia-autosave nil)
          (session (scholia-session-file "live")))
      (scholia-db-create-session session)
      (scholia-test-with-temp-file-buffer buffer "alpha beta\n"
        (setq-local scholia-session "live")
        (scholia-mode 1)
        (goto-char 1)
        (scholia-annotate "typed")
        (goto-char 7)
        (scholia-annotate "legacy")
        (scholia-save-annotations)
        (let* ((file (buffer-file-name buffer))
               (id (lambda (text)
                     (scholia-db-annotation-id
                      (seq-find (lambda (annotation)
                                  (equal (scholia-db-annotation-text annotation)
                                         text))
                                (scholia-db-record-annotations
                                 (scholia-db-record session file))))))
               (entry (lambda (text)
                        (seq-find (lambda (entry)
                                    (equal (scholia-db-annotation-text
                                            (scholia-db-entry-annotation entry))
                                           text))
                                  (scholia-search-annotations))))
               (texts (lambda ()
                        (sort (mapcar #'scholia-db-annotation-text
                                      (scholia-db-record-annotations
                                       (scholia-db-record session file)))
                              #'string<))))
          (scholia-db-add-send-batch
           session (list (funcall id "typed"))
           (scholia-db-make-send :kind 'agent :queued "Q" :typing "T"))
          (scholia-db-add-send-batch
           session (list (funcall id "legacy"))
           (scholia-db-make-send :kind 'agent :target "t1"))
          (should (string-match-p
                   "new turn"
                   (cadr (should-error
                          (scholia-status-delete (list (funcall entry "typed")
                                                       (funcall entry "legacy")))
                          :type 'user-error))))
          (should (equal (funcall texts) '("legacy" "typed")))
          (scholia-status-delete (list (funcall entry "legacy")))
          (should (equal (funcall texts) '("typed"))))))))

(ert-deftest scholia-status-07-menus-share-their-keys ()
  (require 'scholia-status)
  (require 'scholia-transient)
  (should (commandp 'scholia-dispatch))
  (should (commandp 'scholia-status-dispatch))
  (pcase-dolist (`(,key . ,command)
                 '(("?" . scholia-status-dispatch)
                   ("RET" . scholia-status-visit)
                   ("s" . scholia-status-send)
                   ("x" . scholia-status-delete)
                   ("n" . scholia-status-new-session)
                   ("h" . scholia-status-toggle-session)
                   ("X" . scholia-status-clear-session)
                   ("K" . scholia-status-delete-session)
                   ("t" . scholia-status-toggle-display)
                   ("g" . scholia-status-refresh)))
    (should (eq (keymap-lookup scholia-status-mode-map key) command))))

(ert-deftest scholia-status-08-send-splits-a-selection-by-binding ()
  "A bound session's never-typed user turns go to review, the rest to herdr.
An unbound session resends what it sent before, as it always did; a
bound session without a review function sends to herdr as an unbound one
does."
  (require 'scholia-status)
  (scholia-test-with-session-directory
    (let* ((bound (scholia-session-file "bound"))
           (loose (scholia-session-file "loose"))
           (legacy (scholia-db-make-send :kind 'agent :target "claude"))
           (root (scholia-db-annotation-add-send
                  (scholia-status-test--annotation "root" "sent root") legacy))
           (answer (scholia-db-annotation-set-agent
                    (scholia-status-test--annotation "answer" "agent answer" "root")
                    "claude" "s1"))
           (queued (scholia-db-annotation-add-send
                    (scholia-status-test--annotation "queued" "queued turn" "root")
                    (scholia-db-make-send :kind 'agent :queued "Q" :agent "claude")))
           (fresh (scholia-status-test--annotation "fresh" "new turn" "root"))
           (resent (scholia-db-annotation-add-send
                    (scholia-status-test--annotation "resent" "sent loose") legacy))
           (bound-record (scholia-db-make-record
                          "/tmp/bound.el" (list root answer queued fresh) "seed"))
           (loose-record (scholia-db-make-record "/tmp/loose.el" (list resent) "seed"))
           (selected
            (append (mapcar (lambda (annotation)
                              (scholia-db-make-entry "bound" "/tmp/bound.el"
                                                     bound-record annotation))
                            (list root answer queued fresh))
                    (list (scholia-db-make-entry "loose" "/tmp/loose.el"
                                                 loose-record resent))))
           (reviewed nil)
           (sent nil)
           (scholia-review-send-function
            (lambda (session entries) (push (list session entries) reviewed))))
      (scholia-db-set-session-value bound scholia-db-review-agent-key "claude")
      (scholia-db-store-record bound bound-record)
      (scholia-db-store-record loose loose-record)
      (cl-letf (((symbol-function 'scholia-status--payload)
                 (lambda (entries _format)
                   (mapconcat (lambda (entry)
                                (scholia-db-annotation-text
                                 (scholia-db-entry-annotation entry)))
                              entries ", ")))
                ((symbol-function 'scholia-herdr--send)
                 (lambda (annotations payload &rest _)
                   (push (list annotations payload) sent))))
        (scholia-status-send selected)
        (should (equal reviewed `(("bound" (("/tmp/bound.el" ,fresh))))))
        (should (equal sent `(((,resent) "sent loose"))))
        (setq reviewed nil sent nil)
        (let ((scholia-review-send-function nil))
          (scholia-status-send selected))
        (should-not reviewed)
        (should (equal sent `(((,root ,answer ,queued ,fresh ,resent)
                               "sent root, agent answer, queued turn, new turn, sent loose"))))
        (setq sent nil)
        (should-error (scholia-status-send (seq-take selected 3)) :type 'user-error)
        (should-not reviewed)
        (should-not sent)))))

(ert-deftest scholia-status-09-counts-review-states-of-bound-sessions ()
  "AC-16: queued and unconfirmed turns and unanswered threads are counted.
An unbound session, legacy sends and all, shows today's counts only, and
a bound session's turn whose sends review did not make counts for
nothing (AD-17)."
  (require 'scholia-status)
  (scholia-test-with-session-directory
    (let* ((scholia-project-root-function (lambda () nil))
           (default-session (default-value 'scholia-session))
           (with-send (lambda (annotation &rest fields)
                        (plist-put annotation :sends
                                   (list (apply #'scholia-db-make-send
                                                :kind 'agent :target "t" fields)))))
           (sent (lambda (annotation)
                   (funcall with-send annotation :queued "Q" :typing "T")))
           (legacy (lambda (annotation) (funcall with-send annotation)))
           (statuses '(("a" . delivered) ("a1" . queued) ("b" . unconfirmed)
                       ("c" . delivered) ("d" . answered) ("p" . queued)
                       ("l" . queued) ("l1" . delivered)))
           (asked nil)
           (scholia-thread-status-function
            (lambda (session turn)
              (push session asked)
              (alist-get (scholia-db-annotation-id turn) statuses nil nil #'equal))))
      (unwind-protect
          (progn
            (dolist (name '("bound" "plain"))
              (scholia-db-create-session (scholia-session-file name)))
            (scholia-db-set-session-value (scholia-session-file "bound")
                                          scholia-db-review-agent-key "claude")
            (scholia-db-store-record
             (scholia-session-file "bound")
             (scholia-db-make-record
              "/tmp/bound.el"
              (list (funcall sent (scholia-status-test--annotation "a" "asked"))
                    (funcall with-send
                             (scholia-status-test--annotation "a1" "queued reply" "a")
                             :queued "Q")
                    (funcall sent (scholia-status-test--annotation "b" "unconfirmed"))
                    (funcall sent (scholia-status-test--annotation "c" "unanswered"))
                    (funcall sent (scholia-status-test--annotation "d" "answered"))
                    (scholia-db-annotation-set-agent
                     (scholia-status-test--annotation "d1" "the answer" "d")
                     "claude" "s1")
                    (funcall legacy (scholia-status-test--annotation "l" "legacy root"))
                    (funcall legacy
                             (scholia-status-test--annotation "l1" "legacy reply" "l")))
              "c"))
            (scholia-db-store-record
             (scholia-session-file "plain")
             (scholia-db-make-record
              "/tmp/plain.el"
              (list (funcall legacy (scholia-status-test--annotation "p" "legacy send")))
              "c"))
            (setq-default scholia-session "plain")
            (with-current-buffer (scholia-status)
              (should (string-match-p
                       (concat "\\`Sessions 2  · 9 annotations"
                               " · 1 queued · 1 unconfirmed · 1 unanswered\\'")
                       (scholia-status-test--line "Sessions")))
              (should (string-match-p
                       "bound  · 8 annotations · 1 queued · 1 unconfirmed · 1 unanswered  · "
                       (scholia-status-test--line " bound ")))
              (should (string-match-p "plain  · 1 annotation  · target\\'"
                                      (scholia-status-test--line " plain ")))
              (should-not (member "plain" asked))
              (let ((scholia-thread-status-function nil))
                (scholia-status-refresh)
                (should (string-match-p "\\`Sessions 2  · 9 annotations\\'"
                                        (scholia-status-test--line "Sessions"))))))
        (setq-default scholia-session default-session)))))

(ert-deftest scholia-status-10-a-root-review-only-queued-is-unsent ()
  "A root whose review send was never typed draws ● and counts unsent (AD-17)."
  (require 'scholia-status)
  (scholia-test-with-session-directory
    (let* ((scholia-project-root-function (lambda () nil))
           (scholia-thread-status-function nil)
           (default-session (default-value 'scholia-session))
           (with-send (lambda (annotation &rest fields)
                        (plist-put annotation :sends
                                   (list (apply #'scholia-db-make-send
                                                :kind 'agent :target "t" fields))))))
      (unwind-protect
          (progn
            (scholia-db-create-session (scholia-session-file "review"))
            (scholia-db-store-record
             (scholia-session-file "review")
             (scholia-db-make-record
              "/tmp/review.el"
              (list (funcall with-send (scholia-status-test--annotation "q" "queued note")
                             :queued "Q")
                    (funcall with-send (scholia-status-test--annotation "t" "typing note")
                             :queued "Q" :typing "T"))
              "c"))
            (setq-default scholia-session "review")
            (with-current-buffer (scholia-status)
              (should (string-match-p "\\`Sessions 1  · 2 annotations · 1 unsent"
                                      (scholia-status-test--line "Sessions")))
              (should (string-match-p "\\`    ● queued note "
                                      (scholia-status-test--line "queued note")))
              (should (string-match-p "\\`    ✓ typing note "
                                      (scholia-status-test--line "typing note")))))
        (setq-default scholia-session default-session)))))

(ert-deftest scholia-status-11-delete-refuses-a-root-over-a-typed-reply ()
  "A root whose stored reply was typed to an agent is not deleted (AD-11)."
  (require 'scholia-status)
  (scholia-test-with-session-directory
    (let* ((session (scholia-session-file "typed"))
           (root (scholia-status-test--annotation "root" "the note"))
           (reply (scholia-status-test--annotation "reply" "first" "root"))
           (deep (plist-put (scholia-status-test--annotation "deep" "deep" "reply")
                            :sends (list (scholia-db-make-send
                                          :kind 'agent :queued "Q" :typing "T"))))
           (record (scholia-db-make-record "/tmp/typed.el" (list root reply deep) "c")))
      (scholia-db-create-session session)
      (scholia-db-store-record session record)
      (should (string-match-p
               "new turn"
               (cadr (should-error
                      (scholia-status-delete
                       (list (scholia-db-make-entry "typed" "/tmp/typed.el" record root)))
                      :type 'user-error))))
      (should (equal (mapcar #'scholia-db-annotation-id
                             (scholia-db-record-annotations
                              (scholia-db-record session "/tmp/typed.el")))
                     '("root" "reply" "deep"))))))

(provide 'scholia-status-test)
;;; scholia-status-test.el ends here
