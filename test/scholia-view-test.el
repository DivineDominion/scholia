;;; scholia-view-test.el --- Tests for the scholia thread views  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>

;;; Commentary:

;; A thread steps out from its glimpse to the thread in place, while that
;; fits the window, and on to the reading view, and back in again; a
;; reply is one key from each view.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'seq)
(require 'scholia-test-helper)

(eval-and-compile
  (setq load-prefer-newer t)
  (require 'scholia-vars nil t)
  (require 'scholia-render nil t)
  (require 'scholia-core nil t)
  (require 'scholia-view nil t))

(defconst scholia-view-test--source "alpha beta\ngamma delta\n"
  "Two lines the fixtures annotate.")

(defun scholia-view-test--chain ()
  "Return the buffer's first chain."
  (car (scholia-buffer-chains)))

(defun scholia-view-test--panes ()
  "Return the text of every pane shown for the buffer's first chain."
  (when-let* ((shown (alist-get (overlay-get (car (scholia-view-test--chain))
                                             'scholia--chain-id)
                                scholia-render--shown)))
    (mapcar #'cera-pane-text (cera-shown-panes shown))))

(defun scholia-view-test--reading-buffers ()
  "Return the live reading view buffers."
  (seq-filter (lambda (buffer)
                (eq (buffer-local-value 'major-mode buffer) 'scholia-view-reading-mode))
              (buffer-list)))

(defmacro scholia-view-test--with-thread (root replies &rest body)
  "Evaluate BODY in a shown buffer annotated with ROOT and REPLIES under it.
ROOT is the note's text and REPLIES the texts of its replies, in order.
The thread is stored, and point is on the annotated text."
  (declare (indent 2) (debug (form form body)))
  `(scholia-test-with-session-directory
     (scholia-test-with-temp-file-buffer buffer scholia-view-test--source
       (setq-local scholia-session "view")
       (setq-local scholia-project-root-function (lambda () nil))
       (let ((scholia-annotation-authors nil)
             (scholia-record-authors nil)
             (scholia-thread-status-function nil)
             (scholia-thread-reply-function nil)
             (scholia-thread-popup-function nil)
             (scholia-thread-glimpse-lines 8))
         (unwind-protect
             (progn
               (switch-to-buffer buffer)
               (delete-other-windows)
               (scholia-mode 1)
               (goto-char 1)
               (scholia-annotate ,root)
               (let ((root-id (scholia-core--chain-id (scholia-view-test--chain))))
                 (dolist (reply ,replies)
                   (scholia-reply-to reply root-id)))
               (scholia-save-annotations)
               (goto-char 2)
               ,@body)
           (mapc #'kill-buffer (scholia-view-test--reading-buffers)))))))

(ert-deftest scholia-view-steps-out-through-the-thread-in-place-and-back ()
  "AC-13: glimpse, thread in place, reading view, and the inverse back."
  (scholia-view-test--with-thread "note" '("first" "second" "third")
    (should (equal (scholia-view-test--panes)
                   '("note" "… 2 earlier replies" "third")))
    (scholia-view-step)
    (should (equal (scholia-view-test--panes) '("note" "first" "second" "third")))
    (should-not (scholia-view-test--reading-buffers))
    (scholia-view-step)
    (let ((reading (car (scholia-view-test--reading-buffers))))
      (should reading)
      (should (get-buffer-window reading))
      (with-current-buffer reading
        (should (string-match-p "third" (buffer-string))))
      (scholia-view-step-back)
      (should-not (buffer-live-p reading)))
    (should (equal (scholia-view-test--panes) '("note" "first" "second" "third")))
    (scholia-view-step-back)
    (should (equal (scholia-view-test--panes)
                   '("note" "… 2 earlier replies" "third")))))

(ert-deftest scholia-view-steps-a-thread-too-tall-straight-to-the-reading-view ()
  (scholia-view-test--with-thread
      (mapconcat #'number-to-string (number-sequence 1 60) "\n")
      '("first" "second")
    (scholia-view-step)
    (should (scholia-view-test--reading-buffers))
    (should (string-match-p "… 1 earlier reply" (string-join (scholia-view-test--panes))))))

(ert-deftest scholia-view-reading-view-closes-from-its-own-buffer ()
  (scholia-view-test--with-thread "note" '("first")
    (scholia-view-step)
    (scholia-view-step)
    (let ((reading (car (scholia-view-test--reading-buffers))))
      (with-current-buffer reading
        (scholia-view-step-back))
      (should-not (buffer-live-p reading)))))

(ert-deftest scholia-view-reading-buffer-holds-the-anchor-and-each-turn ()
  "The anchor's stored text opens it, then one section per turn."
  (let* ((root (list :id "id-root" :text "**root** note" :annotated-text "alpha"
                     :line 1 :line-text "alpha beta" :author "Ada"))
         (reply (list :id "id-reply" :text "an answer" :reply-to "id-root"
                      :author "claude"))
         (scholia-thread-status-function
          (lambda (_session turn)
            (and (equal (plist-get turn :id) "id-reply") 'delivered)))
         (buffer nil))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'lectio-render)
                     (lambda (markdown &optional _code) (concat "<" markdown ">"))))
            (setq buffer (scholia-view-reading-buffer "s" "/tmp/a.el" (list root reply))))
          (with-current-buffer buffer
            (should (derived-mode-p 'scholia-view-reading-mode))
            (let ((text (buffer-string)))
              (should (string-match-p "\\`/tmp/a.el:1\nalpha\n" text))
              (should (string-match-p "\\[id-root\\] Ada\n<\\*\\*root\\*\\* note>" text))
              (should (string-match-p
                       (concat "\\[id-reply\\] claude · "
                               (regexp-quote (alist-get 'delivered scholia-thread-status-glyphs))
                               " delivered\n<an answer>")
                       text))
              (should (< (string-search "id-root" text) (string-search "id-reply" text)))))
          (should (eq (scholia-view-reading-buffer "s" "/tmp/a.el" (list root)) buffer))
          (with-current-buffer buffer
            (should-not (string-match-p "id-reply" (buffer-string)))
            (should (string-match-p "\\*\\*root\\*\\* note" (buffer-string)))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest scholia-view-reply-calls-the-reply-function-from-every-view ()
  (scholia-view-test--with-thread "note" '("first")
    (let* ((calls nil)
           (scholia-thread-reply-function
            (lambda (session file root)
              (push (list session file (scholia-db-annotation-id root)) calls)))
           (expected (list "view" (buffer-file-name)
                           (scholia-core--chain-id (scholia-view-test--chain)))))
      (scholia-view-reply)
      (scholia-view-step)
      (scholia-view-reply)
      (scholia-view-step)
      (with-current-buffer (car (scholia-view-test--reading-buffers))
        (scholia-view-reply))
      (should (equal calls (list expected expected expected))))))

(ert-deftest scholia-view-reply-reads-the-reply-without-a-reply-function ()
  (scholia-view-test--with-thread "note" '("first")
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "typed reply"))
              ((symbol-function 'completing-read)
               (lambda (_prompt collection &rest _) (caar collection))))
      (scholia-view-reply)
      (should (member "typed reply" (scholia-view-test--panes)))
      (scholia-view-step)
      (scholia-view-step)
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "from reading")))
        (with-current-buffer (car (scholia-view-test--reading-buffers))
          (scholia-view-reply)
          (should (string-match-p "from reading" (buffer-string))))))))

(ert-deftest scholia-view-hides-and-shows-a-thread-pane ()
  "The composer hides the pane; showing it draws what the store holds then."
  (scholia-view-test--with-thread "note" '("first")
    (let ((file (buffer-file-name))
          (root-id (scholia-core--chain-id (scholia-view-test--chain))))
      (scholia-view-hide-thread file root-id)
      (should-not (scholia-view-test--panes))
      (scholia-render-chain (scholia-view-test--chain))
      (should-not (scholia-view-test--panes))
      (scholia-db-add-reply (scholia-session-file) file
                            (scholia-db-make-annotation "id-new" "stored meanwhile"
                                                        nil nil nil nil nil root-id))
      (scholia-view-show-thread file root-id)
      (should (equal (scholia-view-test--panes)
                     '("note" "… 1 earlier reply" "stored meanwhile"))))))

(ert-deftest scholia-view-keys-are-in-the-mode-map-and-the-menu ()
  (require 'scholia-transient)
  (should (eq (keymap-lookup scholia-mode-map "C-c C-o") #'scholia-view-step))
  (should (eq (keymap-lookup scholia-mode-map "C-c C-b") #'scholia-view-step-back))
  (should (eq (keymap-lookup scholia-mode-map "C-c C-r") #'scholia-view-reply))
  (should (eq (keymap-lookup scholia-view-reading-mode-map "r") #'scholia-view-reply))
  (should (eq (keymap-lookup scholia-view-reading-mode-map "q") #'scholia-view-step-back))
  (pcase-dolist (`(,key . ,command) '(("o" . scholia-view-step)
                                      ("b" . scholia-view-step-back)
                                      ("r" . scholia-view-reply)))
    (should (eq (plist-get (cdr (transient-get-suffix 'scholia-dispatch key)) :command)
                command))))


;;;; Reading view hosts

(defmacro scholia-view-test--on-display (graphic &rest body)
  "Evaluate BODY as on a GRAPHIC frame, recording slide-overs and popups.
BODY sees `slides', the arguments of each `cera-slide-over' call, and
`popups', those of each popup function call, newest first."
  (declare (indent 1) (debug (form body)))
  `(let ((slides nil)
         (popups nil))
     (cl-letf (((symbol-function 'scholia-view--slide-over-p) (lambda () ,graphic))
               ((symbol-function 'cera-slide-over)
                (lambda (&rest arguments) (push arguments slides) nil)))
       (let ((scholia-thread-popup-function
              (lambda (&rest arguments) (push arguments popups))))
         ,@body))))

(ert-deftest scholia-view-slides-over-only-on-a-graphic-frame-with-cera ()
  (cl-letf (((symbol-function 'cera-slide-over) #'ignore))
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t)))
      (should (scholia-view--slide-over-p)))
    (cl-letf (((symbol-function 'display-graphic-p) #'ignore))
      (should-not (scholia-view--slide-over-p)))))

(ert-deftest scholia-view-slides-the-reading-view-over-the-code ()
  "AC-13: on a graphic frame the reading view is a slide-over, killed on close."
  (scholia-view-test--with-thread "note" '("first")
    (scholia-view-test--on-display t
      (scholia-view-step)
      (scholia-view-step)
      (should-not popups)
      (pcase-let ((`((,buffer ,window ,keep-line ,on-close)) slides))
        (should (eq (buffer-local-value 'major-mode buffer) 'scholia-view-reading-mode))
        (should (eq window (selected-window)))
        (should (= keep-line 1))
        (funcall on-close)
        (should-not (buffer-live-p buffer)))
      (should (equal (scholia-view-test--panes) '("note" "first")))
      (scholia-view-step)
      (let ((buffer (car (car slides))))
        (scholia-view-step-back)
        (should-not (buffer-live-p buffer))))))

(ert-deftest scholia-view-opens-the-popup-on-a-terminal ()
  (scholia-view-test--with-thread "note" '("first")
    (scholia-view-test--on-display nil
      (scholia-view-step)
      (scholia-view-step)
      (should-not slides)
      (should-not (scholia-view-test--reading-buffers))
      (should (equal (mapcar (lambda (call)
                               (list (nth 0 call) (nth 1 call)
                                     (scholia-db-annotation-id (nth 2 call))))
                             popups)
                     (list (list "view" (buffer-file-name)
                                 (scholia-core--chain-id (scholia-view-test--chain)))))))))

(ert-deftest scholia-view-promotes-the-reading-view-to-the-popup ()
  (scholia-view-test--with-thread "note" '("first")
    (scholia-view-test--on-display t
      (scholia-view-step)
      (scholia-view-step)
      (let ((buffer (car (car slides))))
        (should (eq (keymap-lookup scholia-view-reading-mode-map "p")
                    #'scholia-view-promote))
        (with-current-buffer buffer
          (scholia-view-promote))
        (should-not (buffer-live-p buffer))
        (should (equal (scholia-db-annotation-text (nth 2 (car popups))) "note"))))
    (scholia-view-step)
    (with-current-buffer (car (scholia-view-test--reading-buffers))
      (should-error (scholia-view-promote) :type 'user-error))))

(provide 'scholia-view-test)
;;; scholia-view-test.el ends here
