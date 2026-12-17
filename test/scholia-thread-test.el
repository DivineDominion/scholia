;;; scholia-thread-test.el --- Tests for the scholia reply thread  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>

;;; Commentary:

;; A reply whose parent is outside the candidate set heads a thread of its
;; own rather than vanishing, and a `:reply-to' cycle an imported session
;; carries must terminate the walk.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'seq)
(require 'scholia-test-helper)

(eval-and-compile
  (setq load-prefer-newer t)
  (require 'scholia-vars nil t)
  (require 'scholia-db nil t)
  (require 'scholia-thread nil t))

(defun scholia-thread-test--annotation (id text)
  "Return a root annotation with ID carrying the note TEXT."
  (list :id id
        :beg 10 :end 20
        :text text
        :annotated-text "alpha"
        :line 1 :line-text "alpha beta" :column 0 :end-column 10
        :color 0
        :position :margin
        :reply-to nil
        :sends nil))

(defun scholia-thread-test--reply (id text parent-id)
  "Return a reply with ID carrying TEXT and answering PARENT-ID."
  (list :id id
        :beg nil :end nil
        :text text
        :annotated-text nil
        :line nil :line-text nil :column nil :end-column nil
        :color 0
        :position :margin
        :reply-to parent-id
        :sends nil))

(defun scholia-thread-test--thread ()
  "Return a candidate set nesting a reply to a reply.
The root carries two replies and the first of them carries one, so a
depth-first order and a breadth-first one differ."
  (list (scholia-thread-test--annotation "id-a" "note on alpha")
        (scholia-thread-test--reply "id-b" "first reply" "id-a")
        (scholia-thread-test--reply "id-c" "second reply" "id-a")
        (scholia-thread-test--reply "id-d" "nested reply" "id-b")))

(defun scholia-thread-test--orphaned-thread ()
  "Return a candidate set whose second thread lost its parent.
The orphan carries a reply of its own, so re-rooting it must keep its
subtree rather than only the orphan itself."
  (list (scholia-thread-test--annotation "id-a" "note on alpha")
        (scholia-thread-test--reply "id-b" "first reply" "id-a")
        (scholia-thread-test--reply "id-z" "orphaned note" "id-gone")
        (scholia-thread-test--reply "id-y" "under the orphan" "id-z")))

(defun scholia-thread-test--ids (annotations)
  "Return the ids of ANNOTATIONS in order."
  (mapcar #'scholia-db-annotation-id annotations))

(defun scholia-thread-test--walk-ids-and-depths (annotations)
  "Return the id and depth of every annotation the walk over ANNOTATIONS visits."
  (scholia-thread-walk annotations
                       (lambda (annotation depth)
                         (cons (scholia-db-annotation-id annotation) depth))))

(defun scholia-thread-test--text-count (text)
  "Return how often TEXT occurs in the current buffer."
  (save-excursion
    (goto-char (point-min))
    (cl-loop while (search-forward text nil t) count t)))

(defun scholia-thread-test--text-column (text)
  "Return the column TEXT begins at in the current buffer.
Signal an ERT test failure when TEXT was not rendered."
  (save-excursion
    (goto-char (point-min))
    (should (search-forward text nil t))
    (- (match-beginning 0) (line-beginning-position))))


;;;; The tree model

(ert-deftest scholia-thread-answers-roots-children-and-depth-first-order ()
  (let* ((annotations (scholia-thread-test--thread))
         (root (nth 0 annotations))
         (first-reply (nth 1 annotations))
         (second-reply (nth 2 annotations))
         (nested-reply (nth 3 annotations)))
    (should (scholia-thread-root-p root annotations))
    (should (scholia-thread-root-p root))
    (should-not (scholia-thread-root-p first-reply annotations))
    (should-not (scholia-thread-root-p nested-reply annotations))
    (should (equal (scholia-thread-test--ids
                    (scholia-thread-children root annotations))
                   '("id-b" "id-c")))
    (should (equal (scholia-thread-test--ids
                    (scholia-thread-children first-reply annotations))
                   '("id-d")))
    (should (null (scholia-thread-children second-reply annotations)))
    (should (null (scholia-thread-children nested-reply annotations)))
    (should (equal (scholia-thread-test--walk-ids-and-depths annotations)
                   '(("id-a" . 0) ("id-b" . 1) ("id-d" . 2) ("id-c" . 1))))))

(ert-deftest scholia-thread-orphan-replies-re-root-instead-of-vanishing ()
  (let* ((annotations (scholia-thread-test--orphaned-thread))
         (orphan (nth 2 annotations))
         (orphan-reply (nth 3 annotations)))
    (should (scholia-thread-root-p orphan annotations))
    (should-not (scholia-thread-root-p orphan))
    (should-not (scholia-thread-root-p orphan-reply annotations))
    (should (equal (scholia-thread-test--ids
                    (scholia-thread-children orphan annotations))
                   '("id-y")))
    (should (equal (scholia-thread-test--walk-ids-and-depths annotations)
                   '(("id-a" . 0) ("id-b" . 1) ("id-z" . 0) ("id-y" . 1))))))

(ert-deftest scholia-thread-walk-terminates-on-a-reply-to-cycle ()
  (let* ((root (scholia-thread-test--annotation "id-a" "note on alpha"))
         (reply (scholia-thread-test--reply "id-b" "first reply" "id-a"))
         (cycle-head (scholia-thread-test--reply "id-p" "points at q" "id-q"))
         (cycle-tail (scholia-thread-test--reply "id-q" "points at p" "id-p"))
         (annotations (list root reply cycle-head cycle-tail))
         (calls 0))
    (should (equal (scholia-thread-walk
                    annotations
                    (lambda (annotation depth)
                      (when (> (cl-incf calls) (length annotations))
                        (error "The walk over a cycle did not terminate"))
                      (cons (scholia-db-annotation-id annotation) depth)))
                   '(("id-a" . 0) ("id-b" . 1) ("id-p" . 0) ("id-q" . 1))))))

(ert-deftest scholia-thread-descendants-keep-to-the-annotation-they-hang-off ()
  "Only the replies under the annotation come back, a cycle among them ended."
  (let* ((other (scholia-thread-test--annotation "id-x" "note on another line"))
         (cycle-head (scholia-thread-test--reply "id-p" "points at q" "id-q"))
         (cycle-tail (scholia-thread-test--reply "id-q" "points at p" "id-p"))
         (annotations
          (append (list other
                        (scholia-thread-test--reply "id-x1" "on x" "id-x")
                        (scholia-thread-test--reply "id-x2" "deep on x" "id-x1")
                        cycle-head cycle-tail)
                  (scholia-thread-test--thread)))
         (depths (lambda (annotation)
                   (mapcar (pcase-lambda (`(,depth . ,reply))
                             (cons (scholia-db-annotation-id reply) depth))
                           (scholia-thread-descendants annotation annotations)))))
    (should (equal (funcall depths (scholia-thread-test--annotation "id-a" "a"))
                   '(("id-b" . 1) ("id-d" . 2) ("id-c" . 1))))
    (should (equal (funcall depths other) '(("id-x1" . 1) ("id-x2" . 2))))
    (should (equal (funcall depths cycle-head) '(("id-q" . 1))))))


;;;; The renderer

(ert-deftest scholia-thread-render-indents-every-reply-past-its-parent ()
  (let ((annotations (scholia-thread-test--thread)))
    (with-temp-buffer
      (scholia-thread-render annotations)
      (let ((root (scholia-thread-test--text-column "note on alpha"))
            (first-reply (scholia-thread-test--text-column "first reply"))
            (second-reply (scholia-thread-test--text-column "second reply"))
            (nested-reply (scholia-thread-test--text-column "nested reply")))
        (should (< root first-reply))
        (should (< first-reply nested-reply))
        (should (equal first-reply second-reply)))))
  (let ((annotations
         (list (scholia-thread-test--annotation "id-m" "the root")
               (scholia-thread-test--reply "id-n" "reply one\nreply two" "id-m")
               (scholia-thread-test--reply "id-o" "under the reply" "id-n"))))
    (with-temp-buffer
      (scholia-thread-render annotations)
      (should (equal (scholia-thread-test--text-column "reply two")
                     (scholia-thread-test--text-column "reply one")))
      (should (< (scholia-thread-test--text-column "reply two")
                 (scholia-thread-test--text-column "under the reply")))
      (goto-char (point-min))
      (should (search-forward "reply two" nil t))
      (should (equal (scholia-db-annotation-id
                      (button-get (button-at (match-beginning 0))
                                  'scholia-annotation))
                     "id-n")))))

(ert-deftest scholia-thread-render-re-roots-an-orphan-instead-of-dropping-it ()
  (let ((annotations (scholia-thread-test--orphaned-thread)))
    (with-temp-buffer
      (scholia-thread-render annotations)
      (dolist (text '("note on alpha" "first reply" "orphaned note" "under the orphan"))
        (should (equal (scholia-thread-test--text-count text) 1)))
      (should (equal (scholia-thread-test--text-column "orphaned note")
                     (scholia-thread-test--text-column "note on alpha")))
      (should (< (scholia-thread-test--text-column "orphaned note")
                 (scholia-thread-test--text-column "under the orphan"))))))

(ert-deftest scholia-thread-render-buttons-carry-the-annotation-they-point-at ()
  (let ((annotations (scholia-thread-test--thread)))
    (with-temp-buffer
      (scholia-thread-render annotations)
      (dolist (expected '(("note on alpha" . "id-a")
                          ("nested reply" . "id-d")
                          ("second reply" . "id-c")))
        (goto-char (point-min))
        (should (search-forward (car expected) nil t))
        (let ((button (button-at (match-beginning 0))))
          (should button)
          (should (equal (scholia-db-annotation-id
                          (button-get button 'scholia-annotation))
                         (cdr expected)))
          (should (equal (scholia-db-annotation-text
                          (button-get button 'scholia-annotation))
                         (car expected))))))))

(ert-deftest scholia-thread-render-tells-a-continued-note-from-a-sibling-reply ()
  (let ((annotations
         (list (scholia-thread-test--annotation "id-a" "root note")
               (scholia-thread-test--reply "id-b" "first line\nsecond line"
                                           "id-a")
               (scholia-thread-test--reply "id-c" "second line" "id-a"))))
    (with-temp-buffer
      (scholia-thread-render annotations)
      (let ((lines (split-string (buffer-string) "\n" t)))
        (should (equal (length lines) 4))
        (should-not (equal (nth 2 lines) (nth 3 lines)))))))


(ert-deftest scholia-thread-threads-gives-each-thread-its-turns-root-first ()
  (should (equal (mapcar #'scholia-thread-test--ids
                         (scholia-thread-threads (scholia-thread-test--thread)))
                 '(("id-a" "id-b" "id-d" "id-c"))))
  (should (equal (mapcar #'scholia-thread-test--ids
                         (scholia-thread-threads (scholia-thread-test--orphaned-thread)))
                 '(("id-a" "id-b") ("id-z" "id-y")))))


;;;; What a send carries

(defun scholia-thread-test--sent (annotation &rest fields)
  "Return ANNOTATION carrying a send to claude made of FIELDS."
  (scholia-db-annotation-add-send
   annotation (apply #'scholia-db-make-send :kind 'agent :target "claude" fields)))

(ert-deftest scholia-thread-select-send-keeps-what-an-unbound-session-selects ()
  "Without a review binding a send carries every turn selected, sent or not."
  (scholia-test-with-session-directory
    (let* ((session (expand-file-name "unbound" scholia-session-directory))
           (entries
            (list (list "/tmp/a.el"
                        (scholia-thread-test--sent
                         (scholia-thread-test--annotation "id-a" "sent before"))
                        (scholia-db-annotation-set-agent
                         (scholia-thread-test--reply "id-b" "answer" "id-a")
                         "claude" "s1")
                        (scholia-thread-test--sent
                         (scholia-thread-test--reply "id-c" "typed" "id-a")
                         :queued "Q" :typing "T")))))
      (scholia-db-create-session session)
      (should (equal (scholia-thread-select-send session entries) entries)))))

(ert-deftest scholia-thread-select-send-carries-only-never-typed-user-turns ()
  "A bound session drops turns sent, queued or written by an agent (AD-17).
A root's sends are read from the store, since a buffer's roots hold none.
Without `scholia-review-send-function' the session selects as an unbound
one does."
  (scholia-test-with-session-directory
    (let* ((session (expand-file-name "bound" scholia-session-directory))
           (root (scholia-thread-test--annotation "id-a" "sent before"))
           (fresh (scholia-thread-test--reply "id-e" "never typed" "id-a"))
           (entries
            (list (list "/tmp/a.el"
                        root
                        (scholia-db-annotation-set-agent
                         (scholia-thread-test--reply "id-b" "answer" "id-a")
                         "claude" "s1")
                        (scholia-thread-test--sent
                         (scholia-thread-test--reply "id-c" "queued" "id-a")
                         :queued "Q")
                        (scholia-thread-test--sent
                         (scholia-thread-test--reply "id-d" "typing" "id-a")
                         :queued "Q" :typing "T")
                        fresh)
                  (list "/tmp/b.el"
                        (scholia-thread-test--sent
                         (scholia-thread-test--annotation "id-f" "delivered")
                         :queued "Q" :typing "T" :typed "T" :delivered "D")))))
      (scholia-db-set-session-value session scholia-db-review-agent-key "claude")
      (scholia-db-store-record
       session
       (scholia-db-make-record "/tmp/a.el"
                               (list (scholia-thread-test--sent root))
                               "seed"))
      (let ((scholia-review-send-function #'ignore))
        (should (equal (scholia-thread-select-send session entries)
                       (list (list "/tmp/a.el" fresh)))))
      (let ((scholia-review-send-function nil))
        (should (equal (scholia-thread-select-send session entries) entries))))))


;;;; Elision

(defun scholia-thread-test--lines (from to)
  "Return the lines `line FROM' to `line TO' joined by newlines."
  (mapconcat (lambda (index) (format "line %d" index))
             (number-sequence from to) "\n"))

(defun scholia-thread-test--fenced-root ()
  "Return a 40-line note whose code fence spans lines 6 to 12."
  (concat (scholia-thread-test--lines 1 5)
          "\n```elisp\n"
          (scholia-thread-test--lines 7 11)
          "\n```\n"
          (scholia-thread-test--lines 13 40)))

(ert-deftest scholia-thread-clip-keeps-short-text-and-counts-what-it-cuts ()
  (should (equal (scholia-thread-clip "one\ntwo\nthree" 3) "one\ntwo\nthree"))
  (should (equal (scholia-thread-clip "one\ntwo\nthree" 2) "one\ntwo\n… 1 more line"))
  (should (equal (scholia-thread-clip "one\ntwo\nthree\nfour" 2)
                 "one\ntwo\n… 2 more lines"))
  (should (equal (scholia-thread-clip "one\ntwo\nthree" 1 "C-c C-o")
                 "one\n… 2 more lines: C-c C-o")))

(ert-deftest scholia-thread-clip-never-cuts-inside-a-code-fence ()
  "A fence still open at the cap is cut before it opens; a closed one stays."
  (should (equal (scholia-thread-clip (scholia-thread-test--fenced-root) 8)
                 (concat (scholia-thread-test--lines 1 5) "\n… 35 more lines")))
  (should (equal (scholia-thread-clip (scholia-thread-test--fenced-root) 13)
                 (concat (scholia-thread-test--lines 1 5)
                         "\n```elisp\n" (scholia-thread-test--lines 7 11)
                         "\n```\nline 13\n… 27 more lines")))
  (should (equal (scholia-thread-clip "~~~\ncode\nmore\n~~~\nafter" 2)
                 "… 5 more lines")))

(ert-deftest scholia-thread-folded-names-the-turns-it-hides ()
  (should (equal (scholia-thread-folded 1) "… 1 earlier reply"))
  (should (equal (scholia-thread-folded 5) "… 5 earlier replies"))
  (should (equal (scholia-thread-folded 2 "C-c C-o") "… 2 earlier replies: C-c C-o")))

(ert-deftest scholia-thread-elide-keeps-the-root-and-the-last-turn ()
  "AC-12: a fenced 40-line root and six replies."
  (let* ((root (scholia-thread-test--annotation
                "id-root" (scholia-thread-test--fenced-root)))
         (replies (mapcar (lambda (index)
                            (scholia-thread-test--reply
                             (format "id-%d" index) (format "reply %d" index)
                             "id-root"))
                          (number-sequence 1 6)))
         (glimpse (scholia-thread-elide (cons root replies) 8)))
    (should (equal (scholia-db-annotation-text (plist-get glimpse :root))
                   (concat (scholia-thread-test--lines 1 5) "\n… 35 more lines")))
    (should (equal (scholia-db-annotation-id (plist-get glimpse :root)) "id-root"))
    (should (= (plist-get glimpse :folded) 5))
    (should (equal (scholia-db-annotation-id (plist-get glimpse :last)) "id-6"))
    (should (equal (scholia-db-annotation-text (plist-get glimpse :last)) "reply 6"))
    (should (equal (scholia-db-annotation-text root)
                   (scholia-thread-test--fenced-root))))
  (let ((glimpse (scholia-thread-elide
                  (list (scholia-thread-test--annotation "id-a" "one\ntwo\nthree"))
                  2)))
    (should (equal (scholia-db-annotation-text (plist-get glimpse :root))
                   "one\ntwo\n… 1 more line"))
    (should-not (plist-get glimpse :last))
    (should (= (plist-get glimpse :folded) 0))))

(ert-deftest scholia-thread-status-glyph-draws-what-the-status-function-gives ()
  (let ((turn (scholia-thread-test--annotation "id-a" "note")))
    (let ((scholia-thread-status-function nil))
      (should-not (scholia-thread-status-glyph "s" turn)))
    (let ((scholia-thread-status-function (lambda (_session _turn) nil)))
      (should-not (scholia-thread-status-glyph "s" turn)))
    (let* ((seen nil)
           (scholia-thread-status-function
            (lambda (session turn)
              (setq seen (list session (scholia-db-annotation-id turn)))
              'queued)))
      (should (equal (scholia-thread-status-glyph "s" turn)
                     (alist-get 'queued scholia-thread-status-glyphs)))
      (should (equal seen '("s" "id-a"))))
    (dolist (status '(queued typing typed unconfirmed delivered working answered))
      (should (stringp (alist-get status scholia-thread-status-glyphs))))))

(provide 'scholia-thread-test)
;;; scholia-thread-test.el ends here
