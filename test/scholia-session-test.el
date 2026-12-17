;;; scholia-session-test.el --- Tests for the scholia session store  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>

;;; Commentary:

;; Covers `scholia-session', the named session store, and the three public
;; entry points `scholia-db' grows for it: a row writer that persists the
;; record it is handed, a session-file constructor, and a header name
;; setter.  Persisted state is read back through the db API rather than
;; through the stored representation (INV-12).

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'seq)
(require 'scholia-test-helper)

(eval-and-compile
  (setq load-prefer-newer t)
  (require 'scholia-vars nil t)
  (require 'scholia-overlay nil t)
  (require 'scholia-db nil t)
  (require 'scholia-store nil t)
  (require 'scholia-core nil t)
  (require 'scholia-session nil t))

(defconst scholia-session-test--source
  "alpha beta\ngamma delta\n"
  "Two lines the buffer fixtures annotate.
Point at 1 sits on \"alpha\" and point at 12 on \"gamma\".")

(defconst scholia-session-test--globals
  '(scholia-session
    scholia-visible-sessions
    scholia-project-sessions
    scholia-project-root-function
    scholia-autosave
    scholia-session-switch-hook
    scholia-session-state-file)
  "Global state the session fixtures overwrite and put back.")

(defun scholia-session-test--snapshot ()
  "Return the current value of every symbol of `scholia-session-test--globals'.
A symbol that is unbound is recorded as unbound, so a fixture running
before the module defines it leaves it undefined again."
  (mapcar (lambda (symbol)
            (list symbol
                  (boundp symbol)
                  (and (boundp symbol) (default-value symbol))))
          scholia-session-test--globals))

(defun scholia-session-test--restore (snapshot)
  "Put every symbol SNAPSHOT records back the way it found it."
  (dolist (entry snapshot)
    (if (nth 1 entry)
        (set-default (nth 0 entry) (nth 2 entry))
      (makunbound (nth 0 entry)))))

(defun scholia-session-test--quiesce ()
  "Take down every annotated buffer an earlier test left behind.
A session command saves every buffer command `scholia-mode' is on in, and
one left over from another fixture resolves into this fixture's session
directory, where it would mint a session file no test here made."
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'scholia-mode buffer)
      (with-current-buffer buffer (scholia-shutdown nil)))))

(defmacro scholia-session-test--with-state (&rest body)
  "Evaluate BODY with a session directory and the session globals of its own.
The project bindings start empty, the project root function answers with
nothing, `scholia-autosave' is nil so that saving is only ever something
a command did on purpose, and the state file lives inside the session
directory.  Everything is put back when BODY exits, however it exits."
  (declare (indent 0) (debug body))
  (let ((snapshot (make-symbol "snapshot")))
    `(scholia-test-with-session-directory
       (let ((,snapshot (scholia-session-test--snapshot)))
         (unwind-protect
             (progn
               (scholia-session-test--quiesce)
               (set-default 'scholia-session nil)
               (set-default 'scholia-visible-sessions nil)
               (set-default 'scholia-project-sessions nil)
               (set-default 'scholia-project-root-function (lambda () nil))
               (set-default 'scholia-autosave nil)
               (set-default 'scholia-session-switch-hook nil)
               (set-default 'scholia-session-state-file
                            (expand-file-name "assignments.eld"
                                              scholia-session-directory))
               ,@body)
           (scholia-session-test--restore ,snapshot))))))

(defmacro scholia-session-test--reported (&rest body)
  "Evaluate BODY and return everything it warned or reported, oldest first."
  (declare (indent 0) (debug body))
  (let ((collected (make-symbol "collected")))
    `(let ((,collected nil))
       (cl-letf (((symbol-function 'message)
                  (lambda (format &rest arguments)
                    (when format
                      (push (apply #'format-message format arguments)
                            ,collected))))
                 ((symbol-function 'display-warning)
                  (lambda (_type warning &rest _)
                    (push (format "%s" warning) ,collected))))
         ,@body)
       (nreverse ,collected))))

(defmacro scholia-session-test--without-prompting (&rest body)
  "Evaluate BODY with every prompting entry point turned into a failure."
  (declare (indent 0) (debug body))
  `(cl-letf (((symbol-function 'completing-read)
              (lambda (&rest _) (error "Resolution asked the user")))
             ((symbol-function 'read-string)
              (lambda (&rest _) (error "Resolution asked the user")))
             ((symbol-function 'y-or-n-p)
              (lambda (&rest _) (error "Resolution asked the user"))))
     ,@body))

(defun scholia-session-test--annotation (id text &optional beg end)
  "Return a stored annotation carrying ID and TEXT over BEG to END.
BEG and END default to the bounds of \"alpha\".  Its source context names
a line no fixture buffer holds, so a write that snapshots it afresh
against the current buffer is visible in the values that come back."
  (list :id id
        :text text
        :beg (or beg 1)
        :end (or end 6)
        :annotated-text "alpha"
        :line 42
        :line-text "the whole stored line"
        :column 7
        :end-column 12
        :color 0
        :position :margin
        :reply-to nil
        :sends nil))

(defun scholia-session-test--seed (name file annotations)
  "Store ANNOTATIONS as the record FILE keys in the session called NAME."
  (let ((session-file (scholia-session-file name)))
    (scholia-db-create-session session-file)
    (scholia-db-store-record
     session-file (scholia-db-make-record file annotations "seeded"))))

(defun scholia-session-test--stored (name file)
  "Return the annotations the session called NAME carries for FILE."
  (scholia-db-record-annotations
   (scholia-db-record (scholia-session-file name) file)))

(defun scholia-session-test--stamp-created (session-file moment)
  "Set SESSION-FILE's header `:created' to MOMENT, leaving the rest alone.
`:created' is written by `format-time-string' at one-second resolution, so
a header minted fresh during a test compares `equal' to the one the test
started with.  A value from outside the run is what tells a header that
survived from one that was rebuilt underneath the assertion."
  (let ((store (scholia-store-open session-file)))
    (unwind-protect
        (scholia-store-with-transaction store
          (scholia-store-put-session
           store
           (plist-put (plist-get (scholia-store-read store) :session)
                      :created moment)))
      (scholia-store-close store))))

(defun scholia-session-test--journals ()
  "Return the WAL and shared-memory files left in the session directory."
  (directory-files scholia-session-directory nil "-\\(wal\\|shm\\)\\'"))

(defun scholia-session-test--texts (annotations)
  "Return the notes ANNOTATIONS carry, sorted."
  (sort (mapcar #'scholia-db-annotation-text annotations) #'string<))

(defun scholia-session-test--chain-texts ()
  "Return the notes the chains of this buffer carry, in buffer order."
  (mapcar (lambda (chain) (overlay-get (car chain) 'scholia-annotation))
          (scholia-buffer-chains)))

(defun scholia-session-test--first-overlay ()
  "Return the first overlay of the first chain of this buffer."
  (car (car (scholia-buffer-chains))))


;;;; What scholia-db grows for the session store

(ert-deftest scholia-session-db-stores-the-record-it-is-handed ()
  (scholia-session-test--with-state
    (scholia-test-with-temp-file-buffer _buffer scholia-session-test--source
      (let ((file "/nowhere/that/exists/gone.txt")
            (session-file (scholia-session-file "kept")))
        (scholia-db-create-session session-file)
        (scholia-db-store-record
         session-file
         (scholia-db-make-record
          file
          (list (scholia-session-test--annotation "one" "held as it was"))
          "the stored checksum"))
        (let* ((record (scholia-db-record session-file file))
               (stored (car (scholia-db-record-annotations record))))
          (should (equal (scholia-db-annotation-line stored) 42))
          (should (equal (scholia-db-annotation-line-text stored)
                         "the whole stored line"))
          (should (equal (scholia-db-annotation-column stored) 7))
          (should (equal (scholia-db-annotation-end-column stored) 12))
          (should (equal (scholia-db-record-checksum record)
                         "the stored checksum"))
          (should (equal (scholia-db-session-name session-file) "kept")))
        (scholia-db-store-record (scholia-session-file "orphan")
                                 (scholia-db-make-record file nil "none"))
        (should (equal (scholia-db-session-name
                        (scholia-session-file "orphan"))
                       "orphan"))))))

(ert-deftest scholia-session-db-mints-and-renames-a-session-header ()
  "Creating twice keeps the first moment, and renaming changes only the name.
`:created' is stamped from outside the run rather than read back and
compared, because the timestamp has one-second resolution and this test
takes tens of milliseconds: a header rebuilt wholesale mid-test carries a
string `equal' to the one it replaced, so comparing a header to itself
admits the writer it exists to refuse."
  (scholia-session-test--with-state
    (let ((session-file (scholia-session-file "fresh"))
          (born "2020-01-01T00:00:00+0000"))
      (scholia-db-create-session session-file)
      (should (file-exists-p session-file))
      (should (equal (scholia-db-session-name session-file) "fresh"))
      (should (stringp (scholia-db-session-created session-file)))
      (should-not (scholia-db-files session-file))
      (scholia-session-test--stamp-created session-file born)
      (scholia-session-test--seed
       "fresh" "/nowhere/kept.txt"
       (list (scholia-session-test--annotation "one" "already stored")))
      (scholia-db-create-session session-file)
      (should (equal (scholia-session-test--texts
                      (scholia-session-test--stored "fresh"
                                                    "/nowhere/kept.txt"))
                     '("already stored")))
      (should (equal (scholia-db-session-created session-file) born))
      (let ((files (scholia-db-files session-file)))
        (should (equal (scholia-db-session-name session-file) "fresh"))
        (scholia-db-set-session-name session-file "other")
        (should (equal (scholia-db-session-name session-file) "other"))
        (should (equal (scholia-db-session-created session-file) born))
        (should (equal (scholia-db-files session-file) files))
        (should (equal (scholia-session-test--texts
                        (scholia-session-test--stored "fresh"
                                                      "/nowhere/kept.txt"))
                       '("already stored")))))))


;;;; Resolution

(ert-deftest scholia-session-resolves-buffer-local-then-project-then-default ()
  (scholia-session-test--with-state
    (let ((root (file-name-as-directory (make-temp-file "scholia-root-" t))))
      (unwind-protect
          (let ((detour (concat root ".." "/"
                                (file-name-nondirectory
                                 (directory-file-name root)))))
            (set-default 'scholia-project-root-function (lambda () root))
            (set-default 'scholia-project-sessions (list (cons detour "project")))
            (set-default 'scholia-session "global")
            (with-temp-buffer
              (setq-local scholia-session "local")
              (should (equal (scholia-session-name) "local"))
              (should (equal (scholia-session-file)
                             (expand-file-name "local.eld"
                                               scholia-session-directory)))
              (kill-local-variable 'scholia-session)
              (should (equal (scholia-session-name) "project"))
              (set-default 'scholia-project-sessions
                           (list (cons (directory-file-name root) "project")))
              (should (equal (scholia-session-name) "project"))
              (set-default 'scholia-project-sessions nil)
              (should (equal (scholia-session-name) "global"))
              (set-default 'scholia-session nil)
              (should (equal (scholia-session-name) "default"))))
        (delete-directory root t)))))

(ert-deftest scholia-session-project-session-answers-for-any-root ()
  (scholia-session-test--with-state
    (let ((root (file-name-as-directory (make-temp-file "scholia-root-" t))))
      (unwind-protect
          (progn
            (set-default 'scholia-project-sessions
                         (list (cons (directory-file-name root) "project")))
            (should (equal (scholia-project-session root) "project"))
            (should (equal (scholia-project-session (directory-file-name root))
                           "project"))
            (should-not (scholia-project-session temporary-file-directory))
            (should-not (scholia-project-session nil)))
        (delete-directory root t)))))

(ert-deftest scholia-session-project-binding-to-a-missing-file-falls-back ()
  "Opening a file whose project names a session that is gone falls back.
The fallback belongs to the open, not to resolution: `scholia-session-name'
answers with the binding it was given, and only enabling the mode — which
is what opening the file does — finds the session file missing, reports it
by name and binds this buffer to the global default instead.  Putting the
check in the resolver would stat the session file and repeat the warning on
every save and every load, since `scholia-session-file' resolves each time."
  (scholia-session-test--with-state
    (let ((root (file-name-as-directory (make-temp-file "scholia-root-" t))))
      (unwind-protect
          (progn
            (set-default 'scholia-project-root-function (lambda () root))
            (set-default 'scholia-project-sessions (list (cons root "vanished")))
            (set-default 'scholia-session "global")
            (scholia-session-create "global")
            (scholia-test-with-temp-file-buffer buffer scholia-session-test--source
              (should (equal (scholia-session-name) "vanished"))
              (let ((reported (scholia-session-test--reported
                                (scholia-session-test--without-prompting
                                  (scholia-mode 1)))))
                (should (seq-find (lambda (line)
                                    (string-match-p "vanished" line))
                                  reported)))
              (should (equal (scholia-session-name) "global"))
              (should (local-variable-p 'scholia-session))
              (should (equal (default-value 'scholia-session) "global"))
              (goto-char 1)
              (scholia-annotate "lands in the default")
              (scholia-save-annotations)
              (should (equal (scholia-session-test--texts
                              (scholia-session-test--stored
                               "global" (buffer-file-name buffer)))
                             '("lands in the default")))
              (should-not (file-exists-p (scholia-session-file "vanished")))))
        (delete-directory root t)))))


;;;; Creating

(ert-deftest scholia-session-create-writes-a-header-and-nothing-else ()
  (scholia-session-test--with-state
    (set-default 'scholia-session "global")
    (with-temp-buffer
      (scholia-session-create "notes")
      (should (file-exists-p (scholia-session-file "notes")))
      (should (equal (scholia-db-session-name (scholia-session-file "notes"))
                     "notes"))
      (should-not (scholia-db-files (scholia-session-file "notes")))
      (should (equal (default-value 'scholia-session) "notes"))
      (should-not scholia-visible-sessions)
      (should (equal (scholia-session-name) "notes"))
      (should (member "notes" (scholia-session-list)))
      (should-error (scholia-session-create "sub/escaped") :type 'scholia-error)
      (should-not (file-exists-p (expand-file-name "sub/escaped.eld"
                                                   scholia-session-directory)))
      (scholia-session-test--seed
       "notes" "/nowhere/kept.txt"
       (list (scholia-session-test--annotation "one" "already stored")))
      (should-error (scholia-session-create "notes") :type 'scholia-error)
      (should (equal (scholia-session-test--texts
                      (scholia-session-test--stored "notes" "/nowhere/kept.txt"))
                     '("already stored"))))))


(ert-deftest scholia-session-create-keeps-the-session-it-annotated-into ()
  "Creating switches away, and showing the old session brings it back."
  (scholia-session-test--with-state
    (scholia-test-with-temp-file-buffer _buffer scholia-session-test--source
      (scholia-mode 1)
      (goto-char 1)
      (scholia-annotate "first in default")
      (scholia-session-create "bla")
      (should (equal (default-value 'scholia-session) "bla"))
      (should-not scholia-visible-sessions)
      (should-not (scholia-session-test--chain-texts))
      (goto-char 12)
      (scholia-annotate "second in bla")
      (should (equal (scholia-session-test--chain-texts) '("second in bla")))
      (scholia-session-show "default")
      (let ((chains (scholia-buffer-chains)))
        (should (equal (sort (mapcar #'scholia-chain-owner chains) #'string<)
                       '("bla" "default")))
        (should (equal (length (delete-dups
                                (mapcar (lambda (chain)
                                          (overlay-get (car chain) 'face))
                                        chains)))
                       2)))
      (scholia-session-hide "default")
      (should (equal (scholia-session-test--chain-texts) '("second in bla")))
      (should-error (scholia-session-hide "bla") :type 'scholia-error))))


(ert-deftest scholia-session-create-leaves-the-colours-already-given-alone ()
  "Making a session never moves the colour any other session wears."
  (scholia-session-test--with-state
    (scholia-test-with-temp-file-buffer _buffer scholia-session-test--source
      (scholia-mode 1)
      (goto-char 1)
      (scholia-annotate "in default")
      (let ((drawn (overlay-get (scholia-session-test--first-overlay) 'face)))
        (dolist (name '("second" "third" "fourth"))
          (scholia-session-create name)
          (scholia-session-show "default")
          (let ((chain (seq-find (lambda (candidate)
                                   (equal (scholia-chain-owner candidate)
                                          "default"))
                                 (scholia-buffer-chains))))
            (should chain)
            (should (equal (overlay-get (car chain) 'face) drawn)))
          (scholia-session-hide "default"))
        (should (equal (scholia-session-color-index "default") 0))))))

(ert-deftest scholia-session-a-colour-is-stored-and-read-back ()
  "A session's colour lives in its header and outlives the buffer drawing it."
  (scholia-session-test--with-state
    (dolist (name '("alpha" "beta" "gamma"))
      (scholia-session-create name))
    (let ((claimed (mapcar (lambda (name)
                             (with-temp-buffer
                               (let ((scholia-session name))
                                 (scholia-session-color-index name))))
                           '("alpha" "beta" "gamma"))))
      (should (equal (length (delete-dups (copy-sequence claimed))) 3))
      (should (equal claimed
                     (mapcar (lambda (name)
                               (scholia-db-session-color
                                (scholia-session-file name)))
                             '("alpha" "beta" "gamma"))))
      (scholia-session-delete "beta" t)
      (should (equal (scholia-db-session-color (scholia-session-file "gamma"))
                     (nth 2 claimed))))))


(ert-deftest scholia-session-visibility-outlives-emacs-only-when-asked ()
  "What is shown is kept across sittings exactly when the option says so."
  (scholia-session-test--with-state
    (dolist (name '("default" "alpha" "beta"))
      (scholia-session-create name))
    (set-default 'scholia-session "default")
    (let ((scholia-persist-visibility nil))
      (scholia-session-show "alpha")
      (setq scholia--state-cache nil)
      (should-not (plist-get (scholia-stored-state) :visible))
      (should-not (scholia-session-restore-visibility)))
    (let ((scholia-persist-visibility t))
      (scholia-session-show "beta")
      (setq scholia--state-cache nil)
      (should (equal (plist-get (scholia-stored-state) :visible)
                     '("alpha" "beta")))
      (should (equal (plist-get (scholia-stored-state) :session) "default"))
      (set-default 'scholia-visible-sessions nil)
      (set-default 'scholia-session "alpha")
      (should (equal (scholia-session-restore-visibility) '("alpha" "beta")))
      (should (equal scholia-visible-sessions '("alpha" "beta")))
      (should (equal (default-value 'scholia-session) "default"))
      (scholia-session-delete "beta" t)
      (set-default 'scholia-visible-sessions '("alpha" "beta"))
      (should (equal (scholia-session-restore-visibility) '("alpha"))))))

(ert-deftest scholia-session-state-file-keeps-a-bare-assignment-alist ()
  "A state file written before visibility was kept still resolves projects."
  (scholia-session-test--with-state
    (let ((root (file-name-as-directory (make-temp-file "scholia-root-" t))))
      (unwind-protect
          (progn
            (with-temp-file scholia-session-state-file
              (prin1 (list (cons root "legacy")) (current-buffer)))
            (setq scholia--state-cache nil)
            (should (equal (scholia-stored-assignments)
                           (list (cons root "legacy"))))
            (should-not (plist-get (scholia-stored-state) :visible))
            (set-default 'scholia-project-root-function (lambda () root))
            (with-temp-buffer
              (should (equal (scholia-session-name) "legacy"))))
        (delete-directory root t)))))


;;;; Switching

(ert-deftest scholia-session-switch-saves-and-redraws-both-halves ()
  (scholia-session-test--with-state
    (set-default 'scholia-session "alpha")
    (scholia-session-create "alpha")
    (scholia-session-create "beta")
    (set-default 'scholia-session "alpha")
    (scholia-test-with-temp-file-buffer outgoing scholia-session-test--source
      (scholia-test-with-temp-file-buffer incoming scholia-session-test--source
        (let ((outgoing-file (buffer-file-name outgoing))
              (incoming-file (buffer-file-name incoming))
              (defaults-at-hook nil)
              (incoming-overlay nil))
          (with-current-buffer outgoing
            (scholia-mode 1)
            (goto-char 1)
            (scholia-annotate "on the outgoing buffer"))
          (with-current-buffer incoming
            (setq-local scholia-session "beta")
            (scholia-mode 1)
            (goto-char 1)
            (scholia-annotate "on the incoming buffer")
            (setq incoming-overlay (scholia-session-test--first-overlay)))
          (add-hook 'scholia-session-switch-hook
                    (lambda ()
                      (push (default-value 'scholia-session) defaults-at-hook)))
          (should-error (scholia-session-switch "never-created")
                        :type 'scholia-error)
          (should (equal (default-value 'scholia-session) "alpha"))
          (should-not defaults-at-hook)
          (scholia-session-switch "beta")
          (should (equal (default-value 'scholia-session) "beta"))
          (should-not scholia-visible-sessions)
          (should (equal defaults-at-hook '("beta")))
          (should (equal (scholia-session-test--texts
                          (scholia-session-test--stored "beta" incoming-file))
                         '("on the incoming buffer")))
          (should (equal (scholia-session-test--texts
                          (scholia-session-test--stored "alpha" outgoing-file))
                         '("on the outgoing buffer")))
          (with-current-buffer incoming
            (should (equal (scholia-session-test--chain-texts)
                           '("on the incoming buffer")))
            (should-not (scholia-annotation-p incoming-overlay))
            (should (local-variable-p 'scholia-session))
            (should (equal scholia-session "beta"))
            (should scholia-mode))
          (with-current-buffer outgoing
            (should-not (scholia-session-test--chain-texts))
            (should scholia-mode))
          (scholia-session-show "alpha")
          (with-current-buffer outgoing
            (should (equal (scholia-session-test--chain-texts)
                           '("on the outgoing buffer"))))
          (scholia-session-switch "alpha")
          (should-not scholia-visible-sessions)
          (scholia-session-switch "beta" t)
          (should (equal scholia-visible-sessions '("alpha")))
          (with-current-buffer outgoing
            (should (equal (scholia-session-test--chain-texts)
                           '("on the outgoing buffer")))))))))

(ert-deftest scholia-session-switch-leaves-a-project-bound-buffer-alone ()
  (scholia-session-test--with-state
    (let ((root (file-name-as-directory (make-temp-file "scholia-root-" t))))
      (unwind-protect
          (progn
            (set-default 'scholia-session "alpha")
            (set-default 'scholia-project-root-function (lambda () root))
            (set-default 'scholia-project-sessions (list (cons root "gamma")))
            (scholia-session-create "alpha")
            (scholia-session-create "beta")
            (scholia-session-create "gamma")
            (set-default 'scholia-session "alpha")
            (scholia-test-with-temp-file-buffer bound scholia-session-test--source
              (let ((file (buffer-file-name bound)))
                (scholia-mode 1)
                (goto-char 1)
                (scholia-annotate "on the project buffer")
                (let ((overlay (scholia-session-test--first-overlay)))
                  (scholia-session-switch "beta")
                  (should (equal (default-value 'scholia-session) "beta"))
                  (should-not scholia-visible-sessions)
                  (should (equal (scholia-session-name) "gamma"))
                  (should-not (scholia-annotation-p overlay))
                  (should (equal (scholia-session-test--chain-texts)
                                 '("on the project buffer")))
                  (should (equal (scholia-session-test--texts
                                  (scholia-session-test--stored "gamma" file))
                                 '("on the project buffer")))))))
        (delete-directory root t)))))


;;;; Renaming

(ert-deftest scholia-session-rename-rewrites-every-reference-or-fails ()
  "A rename reaches buffers other than the one that asked for it.
The second buffer here is bound to the old name and is not current when
the rename runs, and its annotation is unsaved.  A rename that rewrites
only the invoking buffer leaves it resolving to a session that is gone,
and its next save mints the old name afresh."
  (scholia-session-test--with-state
    (scholia-session-test--seed
     "alpha" "/nowhere/kept.txt"
     (list (scholia-session-test--annotation "one" "carried across")))
    (set-default 'scholia-session "alpha")
    (scholia-test-with-temp-file-buffer elsewhere scholia-session-test--source
      (setq-local scholia-session "alpha")
      (scholia-mode 1)
      (goto-char 1)
      (scholia-annotate "unsaved elsewhere")
      (with-temp-buffer
        (setq-local scholia-session "alpha")
        (scholia-session-rename "alpha" "omega")
        (should (file-exists-p (scholia-session-file "omega")))
        (should-not (file-exists-p (scholia-session-file "alpha")))
        (should (equal (scholia-db-session-name
                        (scholia-session-file "omega"))
                       "omega"))
        (should (equal (scholia-session-test--texts
                        (scholia-session-test--stored "omega" "/nowhere/kept.txt"))
                       '("carried across")))
        (should (equal (default-value 'scholia-session) "omega"))
        (should (equal scholia-session "omega"))
        (scholia-session-create "taken")
        (set-default 'scholia-session "omega")
        (should-error (scholia-session-rename "omega" "taken") :type 'scholia-error)
        (should (file-exists-p (scholia-session-file "omega")))
        (should (equal (scholia-session-test--texts
                        (scholia-session-test--stored "omega" "/nowhere/kept.txt"))
                       '("carried across")))
        (should-not (scholia-db-files
                     (scholia-session-file "taken")))
        (should (equal (default-value 'scholia-session) "omega"))
        (should (equal scholia-session "omega")))
      (with-current-buffer elsewhere
        (should (equal scholia-session "omega"))
        (should (equal (scholia-session-name) "omega"))
        (should (equal (scholia-session-test--texts
                        (scholia-session-test--stored
                         "omega" (buffer-file-name elsewhere)))
                       '("unsaved elsewhere")))
        (should-not (file-exists-p (scholia-session-file "alpha")))))))

(ert-deftest scholia-session-rename-rewrites-the-persisted-project-assignment ()
  (scholia-session-test--with-state
    (let ((root (file-name-as-directory (make-temp-file "scholia-root-" t))))
      (unwind-protect
          (progn
            (set-default 'scholia-project-root-function (lambda () root))
            (set-default 'scholia-session "global")
            (scholia-session-create "global")
            (scholia-session-create "proj")
            (with-temp-buffer
              (scholia-session-assign-project "proj")
              (should (equal (scholia-session-name) "proj"))
              (set-default 'scholia-project-sessions nil)
              (scholia-session-load-assignments)
              (should (equal (scholia-session-name) "proj"))
              (scholia-session-rename "proj" "proj-renamed")
              (should (equal (scholia-session-name) "proj-renamed"))
              (set-default 'scholia-project-sessions nil)
              (scholia-session-load-assignments)
              (should (equal (scholia-session-name) "proj-renamed"))))
        (delete-directory root t)))))


;;;; Deleting

(ert-deftest scholia-session-delete-refuses-a-live-session-until-forced ()
  (scholia-session-test--with-state
    (let ((root (file-name-as-directory (make-temp-file "scholia-root-" t))))
      (unwind-protect
          (progn
            (set-default 'scholia-project-root-function (lambda () root))
            (set-default 'scholia-session "keep")
            (scholia-session-create "keep")
            (scholia-test-with-temp-file-buffer live scholia-session-test--source
              (let ((file (buffer-file-name live)))
                (scholia-session-assign-project "keep")
                (scholia-mode 1)
                (goto-char 1)
                (scholia-annotate "still only on screen")
                (scholia-test-with-temp-file-buffer bound
                    scholia-session-test--source
                  (setq-local scholia-session "keep")
                  (with-current-buffer live
                    (let ((overlay (scholia-session-test--first-overlay)))
                      (should-error (scholia-session-delete "keep")
                                    :type 'scholia-error)
                      (should (file-exists-p (scholia-session-file "keep")))
                      (should (scholia-annotation-p overlay))
                      (should (eq overlay (scholia-session-test--first-overlay)))
                      (scholia-session-delete "keep" t)
                      (should-not (scholia-annotation-p overlay))
                      (should-not (scholia-buffer-chains))))
                  (with-current-buffer bound
                    (should-not (equal (scholia-session-name) "keep"))))
                (should-not (file-exists-p (scholia-session-file "keep")))
                (should-not (scholia-session-test--stored "keep" file))
                (should-not (member "keep" (scholia-session-list)))
                (with-temp-buffer
                  (should-not (equal (scholia-session-name) "keep")))
                (set-default 'scholia-project-sessions nil)
                (scholia-session-load-assignments)
                (with-temp-buffer
                  (should-not (equal (scholia-session-name) "keep"))))))
        (delete-directory root t)))))


;;;; Clearing

(ert-deftest scholia-session-clear-takes-sent-threads-and-keeps-the-session ()
  (scholia-session-test--with-state
    (let* ((file "/tmp/scholia-clear.txt")
           (sent (plist-put (scholia-session-test--annotation "a1" "sent")
                            :sends (list (scholia-db-make-send
                                          :kind 'agent :target "t1"))))
           (reply (plist-put (scholia-session-test--annotation "r1" "answer")
                             :reply-to "a1"))
           (deeper (plist-put (scholia-session-test--annotation "r2" "deeper")
                              :reply-to "r1"))
           (open (scholia-session-test--annotation "a2" "open" 12 17)))
      (scholia-session-test--seed "work" file (list sent reply deeper open))
      (should (= 3 (scholia-session-clear "work")))
      (should (equal (scholia-session-test--texts
                      (scholia-session-test--stored "work" file))
                     '("open")))
      (should (= 1 (scholia-session-clear "work" t)))
      (should-not (scholia-session-test--stored "work" file))
      (should (member "work" (scholia-session-list))))))

(ert-deftest scholia-session-clear-keeps-a-thread-review-only-queued ()
  "A root whose review send was queued but never typed is not sent (AD-17)."
  (scholia-session-test--with-state
    (let* ((file "/tmp/scholia-clear.txt")
           (with-send (lambda (annotation &rest fields)
                        (plist-put annotation :sends
                                   (list (apply #'scholia-db-make-send
                                                :kind 'agent :target "t1" fields)))))
           (queued (funcall with-send (scholia-session-test--annotation "a1" "queued")
                            :queued "Q"))
           (typing (funcall with-send (scholia-session-test--annotation "a2" "typing"
                                                                        12 17)
                            :queued "Q" :typing "T")))
      (scholia-session-test--seed "work" file (list queued typing))
      (should (= 1 (scholia-session-clear "work")))
      (should (equal (scholia-session-test--texts
                      (scholia-session-test--stored "work" file))
                     '("queued"))))))

(ert-deftest scholia-session-clear-redraws-a-buffer-drawing-it ()
  (scholia-session-test--with-state
    (set-default 'scholia-session "live")
    (scholia-session-create "live")
    (scholia-test-with-temp-file-buffer _buffer scholia-session-test--source
      (scholia-mode 1)
      (goto-char 1)
      (scholia-annotate "on screen only")
      (should (= 0 (scholia-session-clear "live")))
      (should (equal (scholia-session-test--chain-texts) '("on screen only")))
      (should (= 1 (scholia-session-clear "live" t)))
      (should scholia-mode)
      (should-not (scholia-buffer-chains)))))


;;;; Importing

(ert-deftest scholia-session-import-merges-into-a-name-already-taken ()
  (scholia-session-test--with-state
    (let ((outside (make-temp-file "scholia-outside-" nil ".eld"))
          (nonsense (make-temp-file "scholia-nonsense-" nil ".eld"
                                    "(:records nil)\n")))
      (unwind-protect
          (progn
            (scholia-db-create-session outside)
            (scholia-db-store-record
             outside
             (scholia-db-make-record
              "/nowhere/shared.txt"
              (list (scholia-session-test--annotation "two" "from outside"
                                                      7 11))
              "seeded"))
            (scholia-session-test--seed
             "target" "/nowhere/shared.txt"
             (list (scholia-session-test--annotation "one" "already here")))
            (scholia-session-import outside "target")
            (should (equal (scholia-session-test--texts
                            (scholia-session-test--stored "target"
                                                          "/nowhere/shared.txt"))
                           '("already here" "from outside")))
            (should (equal (scholia-db-session-name
                            (scholia-session-file "target"))
                           "target"))
            (scholia-session-import outside "brought-in")
            (should (equal (scholia-session-test--texts
                            (scholia-session-test--stored "brought-in"
                                                          "/nowhere/shared.txt"))
                           '("from outside")))
            (should (equal (scholia-db-session-name
                            (scholia-session-file "brought-in"))
                           "brought-in"))
            (should-error (scholia-session-import nonsense "refused")
                          :type 'scholia-db-format-error)
            (should-not (file-exists-p (scholia-session-file "refused"))))
        (delete-file outside)
        (delete-file nonsense)))))

(ert-deftest scholia-session-import-stamps-a-reply-that-arrived-without-its-parent ()
  (scholia-session-test--with-state
    (let ((outside (make-temp-file "scholia-outside-" nil ".eld")))
      (unwind-protect
          (progn
            (scholia-db-create-session outside)
            (scholia-db-store-record
             outside
             (scholia-db-make-record
              "/nowhere/stray.txt"
              (list (scholia-session-test--annotation "kept" "a root")
                    (scholia-db-make-annotation "stray" "answers nothing"
                                                nil nil nil nil nil "gone"))
              "seeded"))
            (scholia-session-import outside "imported")
            (let* ((stored (scholia-session-test--stored "imported"
                                                         "/nowhere/stray.txt"))
                   (stray (seq-find #'scholia-db-annotation-reply-p stored))
                   (kept (seq-find (lambda (annotation)
                                     (equal (scholia-db-annotation-id annotation)
                                            "kept"))
                                   stored)))
              (should (equal (scholia-db-annotation-orphaned-from stray) "gone"))
              (should (string-match-p "\\`[0-9]\\{4\\}-[0-9][0-9]-[0-9][0-9]T"
                                      (scholia-db-annotation-orphaned-at stray)))
              (should (equal (scholia-db-annotation-text stray)
                             "answers nothing"))
              (should-not (scholia-db-annotation-orphaned-from kept))))
        (delete-file outside)))))

(ert-deftest scholia-session-export-writes-an-eld-that-import-reads-back ()
  "A session exports as an interchange `.eld' and imports back unchanged.
The export is what keeps a session something a user can diff, commit and
hand to a colleague once the store itself is a binary database, so it
carries the printed `:scholia' tag rather than the stored bytes."
  (scholia-session-test--with-state
    (let ((exported (make-temp-file "scholia-exported-" nil ".eld")))
      (unwind-protect
          (progn
            (scholia-session-test--seed
             "source" "/nowhere/shared.txt"
             (list (scholia-session-test--annotation "one" "a root" 1 6)
                   (scholia-session-test--annotation "two" "a second" 7 11)))
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
              (scholia-session-export "source" exported))
            (should-not (equal (scholia-test-file-magic exported)
                               scholia-test-sqlite-magic))
            (should (eq (car (with-temp-buffer
                               (insert-file-contents exported)
                               (read (current-buffer))))
                        :scholia))
            (scholia-session-import exported "copy")
            (should (equal (scholia-session-test--stored
                            "copy" "/nowhere/shared.txt")
                           (scholia-session-test--stored
                            "source" "/nowhere/shared.txt")))
            (should (equal (scholia-db-files
                            (scholia-session-file "copy"))
                           (scholia-db-files
                            (scholia-session-file "source"))))
            (should (equal (scholia-db-session-name
                            (scholia-session-file "copy"))
                           "copy")))
        (delete-file exported)))))

(ert-deftest scholia-session-export-asks-before-it-replaces-a-file ()
  "Exporting onto a path that exists asks, and a refusal leaves it whole.
`read-file-name' completes onto existing files, so the one command that
writes where the user points had been replacing them without a word."
  (scholia-session-test--with-state
    (let ((target (make-temp-file "scholia-target-" nil ".eld" "keep me\n")))
      (unwind-protect
          (progn
            (scholia-session-test--seed
             "source" "/nowhere/shared.txt"
             (list (scholia-session-test--annotation "one" "a root")))
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) nil)))
              (should-error (scholia-session-export "source" target)
                            :type 'scholia-session-error))
            (should (equal (with-temp-buffer
                             (insert-file-contents target)
                             (buffer-string))
                           "keep me\n"))
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
              (scholia-session-export "source" target))
            (should (eq (car (with-temp-buffer
                               (insert-file-contents target)
                               (read (current-buffer))))
                        :scholia)))
        (delete-file target)))))

(ert-deftest scholia-session-reads-an-interchange-file-without-rewriting-it ()
  "Listing and importing leave the interchange file they were handed alone.
An exported `.eld' is something to diff, commit and hand to a colleague,
and migrating whatever path a caller points at turned a git-tracked file
into a binary blob the moment a session prompt was opened."
  (scholia-session-test--with-state
    (let ((parked (expand-file-name "parked.eld" scholia-session-directory)))
      (scholia-session-test--seed
       "source" "/nowhere/shared.txt"
       (list (scholia-session-test--annotation "one" "a root")))
      (scholia-session-export "source" parked)
      (should (member "parked" (scholia-session-list)))
      (should-not (equal (scholia-test-file-magic parked)
                         scholia-test-sqlite-magic))
      (scholia-session-import parked "copy")
      (should-not (equal (scholia-test-file-magic parked)
                         scholia-test-sqlite-magic))
      (should (equal (scholia-session-test--texts
                      (scholia-session-test--stored "copy"
                                                    "/nowhere/shared.txt"))
                     '("a root"))))))


;;;; The lifecycle of a store on disk

(ert-deftest scholia-session-delete-and-rename-leave-nothing-of-the-old-name ()
  "A deleted name comes back empty and a renamed one leaves no journals.
Unlinking the `.eld' alone orphans the WAL and shared-memory files beside
it, and the next session of the same name then either fails to open or
comes back holding the deleted session's annotations verbatim."
  (scholia-session-test--with-state
    (scholia-session-test--seed
     "notes" "/nowhere/kept.txt"
     (list (scholia-session-test--annotation "one" "deleted with the session")))
    (should (equal (scholia-test-file-magic (scholia-session-file "notes"))
                   scholia-test-sqlite-magic))
    (scholia-session-delete "notes")
    (should-not (file-exists-p (scholia-session-file "notes")))
    (should-not (scholia-session-test--journals))
    (scholia-session-create "notes")
    (should-not (scholia-db-files
                 (scholia-session-file "notes")))
    (should-not (scholia-session-test--stored "notes" "/nowhere/kept.txt"))
    (scholia-session-test--seed
     "notes" "/nowhere/kept.txt"
     (list (scholia-session-test--annotation "two" "carried to the new name")))
    (scholia-session-rename "notes" "archive")
    (should-not (file-exists-p (scholia-session-file "notes")))
    (should-not (scholia-session-test--journals))
    (should (equal (scholia-session-test--texts
                    (scholia-session-test--stored
                     "archive" "/nowhere/kept.txt"))
                   '("carried to the new name")))
    (let ((store (scholia-store-open (scholia-session-file "archive"))))
      (unwind-protect
          (progn
            (scholia-store-put-record
             store (scholia-db-make-record
                    "/nowhere/second.txt"
                    (list (scholia-session-test--annotation "three" "written"))
                    "checksum"))
            (should (scholia-session-test--journals))
            (should (equal (scholia-session-list) '("archive"))))
        (scholia-store-close store)))
    (should-not (scholia-session-test--journals))))

(ert-deftest scholia-session-existing-transitions-refuse-foreign-files-and-rename-rolls-back ()
  "Foreign names stay untouched, and a failed rename restores its route."
  (scholia-session-test--with-state
    (let ((foreign (scholia-session-file "foreign"))
          (exported (expand-file-name "foreign-export.eld" scholia-session-directory)))
      (set-default 'scholia-session "route")
      (scholia-session-create "route")
      (with-temp-file foreign
        (insert "foreign session\n"))
      (let ((route (default-value 'scholia-session))
            (assignments (copy-tree scholia-project-sessions)))
        (dolist (transition
                 (list (lambda () (scholia-session-switch "foreign"))
                       (lambda () (scholia-session-rename "foreign" "moved"))
                       (lambda () (scholia-session-delete "foreign"))
                       (lambda () (scholia-session-export "foreign" exported))))
          (should-error (funcall transition) :type 'scholia-error)
          (should (equal (default-value 'scholia-session) route))
          (should (equal scholia-project-sessions assignments))))
      (should (file-exists-p foreign))
      (should-not (file-exists-p (scholia-session-file "moved")))
      (should-not (file-exists-p exported)))
    (let* ((root (file-name-as-directory (make-temp-file "scholia-root-" t)))
           (scholia--state-cache nil)
           (live (generate-new-buffer " *scholia-session-alpha*"))
           (old-state nil)
           (assignment-cache nil))
      (unwind-protect
          (progn
            (set-default 'scholia-project-root-function (lambda () root))
            (set-default 'scholia-session "alpha")
            (scholia-session-create "alpha")
            (with-current-buffer live
              (setq-local scholia-session "alpha"))
            (with-temp-buffer
              (scholia-session-assign-project "alpha"))
            (should scholia--state-cache)
            (setq assignment-cache (copy-tree scholia--state-cache))
            (setq old-state
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally scholia-session-state-file)
                    (buffer-string)))
            (cl-letf (((symbol-function 'write-region)
                       (lambda (&rest _) (error "assignment write failed"))))
              (should-error (scholia-session-rename "alpha" "omega")))
            (should (file-exists-p (scholia-session-file "alpha")))
            (should-not (file-exists-p (scholia-session-file "omega")))
            (should (equal (scholia-db-session-name
                            (scholia-session-file "alpha"))
                           "alpha"))
            (should (equal (default-value 'scholia-session) "alpha"))
            (should (buffer-live-p live))
            (with-current-buffer live
              (should (equal scholia-session "alpha")))
            (should (equal scholia--state-cache assignment-cache))
            (should (equal scholia-project-sessions (list (cons root "alpha"))))
            (should (equal (with-temp-buffer
                             (set-buffer-multibyte nil)
                             (insert-file-contents-literally
                              scholia-session-state-file)
                             (buffer-string))
                           old-state)))
        (when (buffer-live-p live)
          (kill-buffer live))
        (delete-directory root t)))))

(ert-deftest scholia-multisession-owners-survive-overlap-rechain-selection-and-save ()
  (scholia-session-test--with-state
    (scholia-test-with-temp-file-buffer buffer scholia-session-test--source
      (let* ((file (buffer-file-name buffer))
             (checksum (scholia-buffer-checksum))
             (alpha (scholia-db-make-annotation
                     "alpha-root" "alpha note" 1 6 "alpha" 0))
             (beta (scholia-db-make-annotation
                    "beta-root" "beta note" 1 6 "alpha" 0))
             (prompted 0)
             candidates)
        (set-default 'scholia-session "alpha")
        (set-default 'scholia-visible-sessions '("beta"))
        (scholia-db-save (scholia-session-file "alpha") file (list alpha) checksum)
        (scholia-db-save (scholia-session-file "beta") file (list beta) checksum)
        (scholia-mode 1)
        (let ((chains (scholia-buffer-chains)))
          (should (equal (sort (mapcar (lambda (chain)
                                         (overlay-get (car chain) 'scholia-annotation))
                                       chains)
                               #'string<)
                         '("alpha note" "beta note")))
          (should (equal (mapcar #'scholia-chain-color-index chains) '(0 0)))
          (should (= 2 (length (delete-dups
                                (mapcar (lambda (chain)
                                          (overlay-get (car chain) 'face))
                                        chains))))))
        (goto-char 2)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt collection &rest _)
                     (or (seq-find (lambda (candidate)
                                     (string-match-p "alpha note" candidate))
                                   (all-completions "" collection))
                         (error "No alpha candidate")))))
          (scholia-annotate "same-owner overlap"))
        (should (= 2 (length (scholia-buffer-chains))))
        (goto-char 3)
        (insert "\n")
        (should (seq-every-p (lambda (chain) (= 2 (length chain)))
                             (scholia-buffer-chains)))
        (scholia-save-annotations)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt collection &rest _)
                     (setq prompted (1+ prompted)
                           candidates (all-completions "" collection))
                     (or (seq-find (lambda (candidate)
                                     (and (string-match-p "beta" candidate)
                                          (string-match-p "beta note" candidate)))
                                   candidates)
                         (error "No beta owner candidate")))))
          (goto-char 1)
          (scholia-reply-to "beta answer"))
        (should (= prompted 1))
        (should (seq-some (lambda (candidate)
                            (and (string-match-p "alpha" candidate)
                                 (string-match-p "alpha-root" candidate)))
                          candidates))
        (let ((alpha-stored (scholia-session-test--stored "alpha" file))
              (beta-stored (scholia-session-test--stored "beta" file)))
          (should (equal (scholia-session-test--texts alpha-stored)
                         '("same-owner overlap")))
          (should (equal (scholia-session-test--texts beta-stored)
                         '("beta answer" "beta note")))
          (should (equal (scholia-db-annotation-reply-to
                          (seq-find #'scholia-db-annotation-reply-p beta-stored))
                         "beta-root")))))))

(ert-deftest scholia-multisession-global-lifecycle-and-search-preserve-write-target ()
  (scholia-session-test--with-state
    (let ((root (file-name-as-directory (make-temp-file "scholia-project-" t))))
      (unwind-protect
          (progn
            (set-default 'scholia-session "global")
            (set-default 'scholia-project-root-function (lambda () root))
            (set-default 'scholia-project-sessions (list (cons root "project")))
            (dolist (name '("global" "project" "alpha" "beta" "jumped"))
              (scholia-session-create name))
            (set-default 'scholia-visible-sessions nil)
            (scholia-test-with-temp-file-buffer source scholia-session-test--source
              (let* ((file (buffer-file-name source))
                     (jump-file (expand-file-name "jump.txt" root))
                     (projects (copy-tree scholia-project-sessions)))
                (scholia-session-test--seed
                 "project" file
                 (list (scholia-session-test--annotation
                        "project-id" "project note" 1 6)))
                (scholia-session-test--seed
                 "alpha" file
                 (list (scholia-session-test--annotation
                        "alpha-id" "alpha note" 1 6)))
                (scholia-session-test--seed
                 "beta" file
                 (list (scholia-session-test--annotation
                        "beta-id" "beta note" 1 6)))
                (with-temp-file jump-file (insert "jump target\n"))
                (scholia-session-test--seed
                 "jumped" jump-file
                 (list (scholia-session-test--annotation
                        "jump-id" "jump note" 1 5)))
                (cl-labels ((active ()
                              (sort (copy-sequence scholia-visible-sessions) #'string<))
                            (visible ()
                              (sort (copy-sequence
                                     (scholia-session-test--chain-texts))
                                    #'string<)))
                  (scholia-mode 1)
                  (should (equal (visible) '("project note")))
                  (scholia-session-create "created")
                  (should-not (active))
                  (should (equal (visible) '("project note")))
                  (should (equal (scholia-session-name) "project"))
                  (scholia-session-switch "beta")
                  (should-not (active))
                  (should (equal (default-value 'scholia-session) "beta"))
                  (should (equal (scholia-session-name) "project"))
                  (should (equal (visible) '("project note")))
                  (scholia-session-show "alpha")
                  (should (equal (active) '("alpha")))
                  (should (equal (visible) '("alpha note" "project note")))
                  (scholia-session-rename "alpha" "omega")
                  (should (equal (active) '("omega")))
                  (should (equal (visible) '("alpha note" "project note")))
                  (scholia-session-delete "omega" t)
                  (should-not (active))
                  (should (equal (visible) '("project note")))
                  (require 'scholia-search)
                  (let ((entry (seq-find
                                (lambda (candidate)
                                  (equal (plist-get candidate :session) "jumped"))
                                (scholia-search-annotations))))
                    (should entry)
                    (scholia-search--jump entry))
                  (should (equal (buffer-file-name) jump-file))
                  (should (= (point) 1))
                  (should (equal (default-value 'scholia-session) "beta"))
                  (should (equal scholia-project-sessions projects))
                  (should (equal (scholia-session-name) "project"))
                  (should (member "jumped" scholia-visible-sessions))
                  (should (equal (scholia-session-test--chain-texts)
                                 '("jump note"))))
                (when-let* ((jump-buffer (find-buffer-visiting jump-file)))
                  (with-current-buffer jump-buffer (set-buffer-modified-p nil))
                  (kill-buffer jump-buffer)))))
        (delete-directory root t)))))

(provide 'scholia-session-test)
;;; scholia-session-test.el ends here
