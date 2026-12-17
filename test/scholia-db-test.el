;;; scholia-db-test.el --- Tests for the scholia record store  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>

;;; Commentary:

;; Covers `scholia-db', the versioned plist record store.  Every assertion
;; goes through the db API rather than the stored representation (INV-12).

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'seq)
(require 'scholia-test-helper)

(eval-and-compile
  (setq load-prefer-newer t)
  (require 'scholia-vars nil t)
  (require 'scholia-db nil t)
  (require 'scholia-store nil t))

(defconst scholia-db-test--source
  "alpha one\nbeta two\ngamma three\ndelta four\n"
  "Buffer contents the file-backed fixtures annotate.")

(defconst scholia-db-test--overlap-source
  "alpha beta gamma delta\n"
  "Single-line contents the merge-helper fixture annotates.")

(defun scholia-db-test--bounds (needle &optional count)
  "Return the cons of start and end of the COUNTth NEEDLE in this buffer.
COUNT defaults to the first occurrence."
  (save-excursion
    (goto-char (point-min))
    (search-forward needle nil nil count)
    (cons (match-beginning 0) (match-end 0))))

(defun scholia-db-test--annotation (id text bounds)
  "Return an annotation with ID and TEXT covering BOUNDS in this buffer."
  (list :id id
        :beg (car bounds)
        :end (cdr bounds)
        :text text
        :annotated-text (buffer-substring-no-properties (car bounds) (cdr bounds))
        :line nil :line-text nil :column nil :end-column nil
        :color 0
        :position :margin
        :reply-to nil
        :sends nil))

(defun scholia-db-test--reply (id text parent-id)
  "Return a reply with ID and TEXT answering the annotation PARENT-ID."
  (list :id id
        :beg nil :end nil
        :text text
        :annotated-text nil
        :line nil :line-text nil :column nil :end-column nil
        :color 0
        :position :margin
        :reply-to parent-id
        :sends nil))

(defun scholia-db-test--session-file (name)
  "Return the path of session NAME inside `scholia-session-directory'."
  (expand-file-name (concat name ".eld") scholia-session-directory))

(defun scholia-db-test--ids (annotations)
  "Return the sorted ids of ANNOTATIONS."
  (sort (mapcar #'scholia-db-annotation-id annotations) #'string<))

(defun scholia-db-test--with-id (id annotations)
  "Return the annotation of ANNOTATIONS carrying ID."
  (seq-find (lambda (annotation)
              (equal (scholia-db-annotation-id annotation) id))
            annotations))

(defun scholia-db-test--annotations (session file)
  "Return the annotations stored for FILE in the session at SESSION."
  (scholia-db-record-annotations
   (scholia-db-record session file)))


;;;; The I/O entry points

(ert-deftest scholia-db-round-trips-annotations-through-a-session-file ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "round-trip"))
             (gamma-bounds (scholia-db-test--bounds "gamma"))
             (gamma (scholia-db-test--annotation "id-gamma" "on gamma" gamma-bounds))
             (delta (scholia-db-test--annotation "id-delta" "on delta"
                                                 (scholia-db-test--bounds "delta"))))
        (scholia-db-save session file (list gamma delta) "checksum-one")
        (should (file-exists-p session))
        (let* ((record (scholia-db-record session file))
               (loaded (scholia-db-record-annotations record))
               (restored (scholia-db-test--with-id "id-gamma" loaded)))
          (should (equal (scholia-db-files session) (list file)))
          (should (equal (scholia-db-session-name session) "round-trip"))
          (should (scholia-db-session-created session))
          (should (equal (scholia-db-record-file record) file))
          (should (equal (scholia-db-record-checksum record) "checksum-one"))
          (should (equal (scholia-db-test--ids loaded) '("id-delta" "id-gamma")))
          (should (equal (scholia-db-annotation-text restored) "on gamma"))
          (should (equal (scholia-db-annotation-annotated-text restored) "gamma"))
          (should (equal (cons (scholia-db-annotation-beg restored)
                               (scholia-db-annotation-end restored))
                         gamma-bounds))
          (should (equal (scholia-db-annotation-line restored) 3))
          (should (equal (scholia-db-annotation-line-text restored) "gamma three")))
        (let ((default-directory scholia-session-directory))
          (scholia-db-save "relative.eld" file (list gamma) "checksum-relative")
          (should (file-exists-p (expand-file-name "relative.eld"
                                                   scholia-session-directory)))
          (should (equal (scholia-db-test--ids
                          (scholia-db-test--annotations "relative.eld" file))
                         '("id-gamma"))))))))

(ert-deftest scholia-db-repeated-save-replaces-the-file-record-instead-of-duplicating-it ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "repeated"))
             (gamma (scholia-db-test--annotation "id-gamma" "on gamma"
                                                 (scholia-db-test--bounds "gamma")))
             (delta (scholia-db-test--annotation "id-delta" "on delta"
                                                 (scholia-db-test--bounds "delta"))))
        (scholia-db-save session file (list gamma) "checksum-one")
        (let ((published (scholia-db-session-created session)))
          (should published)
          (scholia-db-save session file (list gamma delta) "checksum-two")
          (let* ((record (scholia-db-record session file))
                 (loaded (scholia-db-record-annotations record)))
            (should (equal (scholia-db-files session) (list file)))
            (should (equal (scholia-db-session-name session) "repeated"))
            (should (equal (scholia-db-session-created session) published))
            (should (equal (length loaded) 2))
            (should (equal (scholia-db-test--ids loaded) '("id-delta" "id-gamma")))
            (should (equal (scholia-db-record-checksum record) "checksum-two")))
          (let ((put (symbol-function 'scholia-store-put-record))
                (called nil))
            (cl-letf (((symbol-function 'scholia-store-put-record)
                       (lambda (&rest arguments)
                         (setq called t)
                         (apply put arguments)
                         (error "Write interrupted"))))
              (should-error (scholia-db-save session file (list gamma)
                                             "checksum-three"))
              (should called)))
          (let ((record (scholia-db-record session file)))
            (should (equal (scholia-db-test--ids
                            (scholia-db-record-annotations record))
                           '("id-delta" "id-gamma")))
            (should (equal (scholia-db-record-checksum record) "checksum-two"))))))))

(ert-deftest scholia-db-refuses-a-session-file-without-a-version-tag ()
  (scholia-test-with-session-directory
    (let ((session (scholia-db-test--session-file "untagged")))
      (with-temp-file session
        (prin1 '(("/tmp/legacy.txt"
                  ((1 5 "note" "alpha" 0 :margin "id-legacy" nil))
                  "checksum"))
               (current-buffer)))
      (should-error (scholia-db-files session) :type 'scholia-db-format-error)
      (with-temp-file session
        (prin1 '(:session (:name "untagged" :created nil :project nil :description nil)
			  :records nil)
               (current-buffer)))
      (should-error (scholia-db-files session) :type 'scholia-db-format-error)
      (with-temp-file session
        (insert "(:scholia 1 :records ((:file \"x\" :annotations ("))
      (should-error (scholia-db-files session) :type 'scholia-db-format-error)
      (with-temp-file session
        (insert "(:scholia 1 :records #1=((:file \"x\") . #1#))"))
      (should-error (scholia-db-files session) :type 'scholia-db-format-error))))

(ert-deftest scholia-db-reads-an-absent-or-zero-length-session-file-as-empty ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let ((file (buffer-file-name buffer))
            (session (scholia-db-test--session-file "interrupted")))
        (should-not (scholia-db-files session))
        (should-not (scholia-db-record session file))
        (should-not (scholia-db-session-name session))
        (should-not (file-exists-p session))
        (write-region "" nil session nil 'silent)
        (should (equal (file-attribute-size (file-attributes session)) 0))
        (should-not (scholia-db-files session))
        (should-not (scholia-db-record session file))
        (scholia-db-save session file
                         (list (scholia-db-test--annotation
                                "id-gamma" "on gamma"
                                (scholia-db-test--bounds "gamma")))
                         "checksum-one")
        (should (equal (scholia-db-test--ids
                        (scholia-db-test--annotations session file))
                       '("id-gamma")))
        (with-temp-file session (insert "()"))
        (should-error (scholia-db-files session)
                      :type 'scholia-db-format-error)))))

(ert-deftest scholia-db-exports-a-session-holding-nothing-yet-as-an-empty-one ()
  "A session file that is absent or zero length exports as an empty database.
`scholia-db--reading' answers nothing for both, and handing that on
wrote the literal \"nil\" into the export: a file
`scholia-session-export' reported as written that neither scholia nor
the colleague it was made for can read back."
  (scholia-test-with-session-directory
    (let ((absent (scholia-db-test--session-file "never-written"))
          (empty (scholia-db-test--session-file "cut-short"))
          (export (scholia-db-test--session-file "cut-short-export")))
      (write-region "" nil empty nil 'silent)
      (dolist (session (list absent empty))
        (scholia-store-write-interchange export
                                         (scholia-db-interchange session))
        (let ((written (scholia-store-read-interchange export)))
          (should (equal (plist-get written :scholia)
                         scholia-store-format-version))
          (should-not (plist-get written :records)))))))

(ert-deftest scholia-db-record-comes-back-from-one-snapshot-of-the-session ()
  "A record read while another Emacs commits is one version or the other.
The checksum and the annotations are two statements, each taking a
snapshot of its own, so a commit landing between them handed back the
old checksum with the new annotations.  `scholia-db-buffer-annotations'
places the stored positions unchanged while the checksum matches the
buffer, so a torn record puts annotations against content they were
never made against and nothing reports it."
  (scholia-test-with-session-directory
    (let* ((session (scholia-db-test--session-file "torn"))
           (file "/nowhere/torn.txt")
           (before (list :file file
                         :annotations (list (list :id "id-before"))
                         :checksum "checksum-before"))
           (after (list :file file
                        :annotations (list (list :id "id-after"))
                        :checksum "checksum-after"))
           (annotations (symbol-function 'scholia-store-annotations)))
      (scholia-db-store-record session before)
      (should (equal (cl-letf (((symbol-function 'scholia-store-annotations)
                                (lambda (store read-file)
                                  (scholia-db-store-record session after)
                                  (funcall annotations store read-file))))
                       (scholia-db-record session file))
                     before))
      (should (equal (scholia-db-record session file) after)))))

(ert-deftest scholia-db-a-write-to-a-session-that-is-absent-mints-no-half-one ()
  "A write naming no creation makes a whole session or none at all.
Both entry points reach `scholia-db--writing', which creates the session
file it is pointed at, and neither published a header.  A removal left a
headerless database: hidden from `scholia-session-list', refused as
taken by `scholia-session-create' and accepted by
`scholia-session-switch' all at once.  A renaming left a header carrying
a name and nothing else, so `scholia-db-session-created' answered nil
for that session forever, and that one is listed."
  (scholia-test-with-session-directory
    (let ((removed (scholia-db-test--session-file "ghost"))
          (renamed (scholia-db-test--session-file "half")))
      (scholia-db-remove-record removed "/nowhere/absent.txt")
      (should-not (file-exists-p removed))
      (write-region "" nil removed nil 'silent)
      (scholia-db-remove-record removed "/nowhere/absent.txt")
      (should (equal (file-attribute-size (file-attributes removed)) 0))
      (scholia-db-set-session-name renamed "renamed")
      (should (equal (scholia-db-session-name renamed) "renamed"))
      (should (scholia-db-session-created renamed)))))


;;;; The source-context snapshot

(ert-deftest scholia-db-save-snapshots-absolute-source-context-from-a-narrowed-buffer ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "narrowed"))
             (beta (scholia-db-test--annotation "id-beta" "on beta"
                                                (scholia-db-test--bounds "beta")))
             (spanning (scholia-db-test--annotation
                        "id-spanning" "on two lines"
                        (scholia-db-test--bounds "two\ngamma")))
             (below (car (scholia-db-test--bounds "delta"))))
        (save-restriction
          (narrow-to-region below (point-max))
          (scholia-db-save session file (list beta spanning) "checksum-one"))
        (delete-file file)
        (let* ((stored (scholia-db-test--annotations session file))
               (loaded (scholia-db-test--with-id "id-beta" stored))
               (multi-line (scholia-db-test--with-id "id-spanning" stored)))
          (should (equal (scholia-db-annotation-line loaded) 2))
          (should (equal (scholia-db-annotation-line-text loaded) "beta two"))
          (should (equal (substring (scholia-db-annotation-line-text loaded)
                                    (scholia-db-annotation-column loaded)
                                    (scholia-db-annotation-end-column loaded))
                         "beta"))
          (should (equal (scholia-db-annotation-line multi-line) 2))
          (should (equal (scholia-db-annotation-line-text multi-line) "beta two"))
          (should (equal (substring (scholia-db-annotation-line-text multi-line)
                                    (scholia-db-annotation-column multi-line)
                                    (scholia-db-annotation-end-column multi-line))
                         "two")))))))

(ert-deftest scholia-db-replies-carry-no-position-and-fold-back-into-a-later-save ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "replies"))
             (gamma (scholia-db-test--annotation "id-gamma" "on gamma"
                                                 (scholia-db-test--bounds "gamma")))
             (reply (scholia-db-test--reply "id-reply" "a reply" "id-gamma")))
        (scholia-db-save session file (list gamma reply) "checksum-one")
        (let* ((stored (scholia-db-test--annotations session file))
               (stored-reply (seq-find #'scholia-db-annotation-reply-p stored)))
          (should (equal (length stored) 2))
          (should (equal (scholia-db-annotation-id stored-reply) "id-reply"))
          (should (equal (scholia-db-annotation-reply-to stored-reply) "id-gamma"))
          (should-not (scholia-db-annotation-beg stored-reply))
          (should-not (scholia-db-annotation-end stored-reply))
          (should-not (scholia-db-annotation-line stored-reply))
          (should-not (scholia-db-annotation-line-text stored-reply))
          (should-not (scholia-db-annotation-column stored-reply))
          (should-not (scholia-db-annotation-end-column stored-reply))
          (scholia-db-save session file (list gamma) "checksum-two")
          (let* ((refolded-all (scholia-db-test--annotations session file))
                 (refolded (seq-find #'scholia-db-annotation-reply-p refolded-all)))
            (should (equal (length refolded-all) 2))
            (should (equal (scholia-db-annotation-id refolded) "id-reply"))
            (should (equal (scholia-db-annotation-text refolded) "a reply"))
            (should (equal (scholia-db-annotation-reply-to refolded) "id-gamma"))
            (should-not (scholia-db-annotation-beg refolded))
            (should-not (scholia-db-annotation-end refolded))
            (should-not (scholia-db-annotation-line refolded))
            (should-not (scholia-db-annotation-line-text refolded))
            (should-not (scholia-db-annotation-column refolded))
            (should-not (scholia-db-annotation-end-column refolded))
            (let ((carried refolded-all))
              (scholia-db-save session file (list gamma) "checksum-three"
                               carried)
              (let ((once (scholia-db-test--annotations session file)))
                (should (equal (scholia-db-test--ids once)
                               '("id-gamma" "id-reply")))
                (scholia-db-save session file (list gamma) "checksum-four"
                                 once)
                (should (equal (scholia-db-test--ids
                                (scholia-db-test--annotations session file))
                               '("id-gamma" "id-reply")))))))))))


(ert-deftest scholia-db-save-files-a-new-reply-after-the-ones-already-stored ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "reply-order"))
             (gamma (scholia-db-test--annotation
                     "id-gamma" "on gamma" (scholia-db-test--bounds "gamma"))))
        (dolist (made '(("id-one" . "ONE")
                        ("id-two" . "TWO")
                        ("id-three" . "THREE")))
          (scholia-db-save session file
                           (list gamma
                                 (scholia-db-test--reply (car made) (cdr made)
                                                         "id-gamma"))
                           "checksum-one"))
        (should (equal (mapcar #'scholia-db-annotation-text
                               (scholia-db-test--annotations session file))
                       '("on gamma" "ONE" "TWO" "THREE")))))))


(ert-deftest scholia-db-save-stamps-a-reply-that-lost-its-parent ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "orphans"))
             (gamma (scholia-db-test--annotation
                     "id-gamma" "on gamma" (scholia-db-test--bounds "gamma")))
             (delta (scholia-db-test--annotation
                     "id-delta" "on delta" (scholia-db-test--bounds "delta")))
             (reply (scholia-db-test--reply "id-reply" "a reply" "id-gamma"))
             (nested (scholia-db-test--reply "id-nested" "deeper" "id-reply"))
             (kept (scholia-db-test--reply "id-kept" "on delta" "id-delta")))
        (scholia-db-save session file
                         (list gamma delta nested reply kept)
                         "checksum-one")
        (let ((stored (scholia-db-test--annotations session file)))
          (should-not (scholia-db-annotation-orphaned-from
                       (scholia-db-test--with-id "id-reply" stored)))
          (should-not (scholia-db-annotation-orphaned-at
                       (scholia-db-test--with-id "id-nested" stored))))
        (scholia-db-save session file (list delta) "checksum-two")
        (let* ((stored (scholia-db-test--annotations session file))
               (orphan (scholia-db-test--with-id "id-reply" stored))
               (deep (scholia-db-test--with-id "id-nested" stored))
               (attached (scholia-db-test--with-id "id-kept" stored)))
          (should (equal (scholia-db-test--ids stored)
                         '("id-delta" "id-kept" "id-nested" "id-reply")))
          (should (equal (scholia-db-annotation-orphaned-from orphan)
                         "id-gamma"))
          (should (equal (scholia-db-annotation-orphaned-from deep)
                         "id-gamma"))
          (should (string-match-p "\\`[0-9]\\{4\\}-[0-9][0-9]-[0-9][0-9]T"
                                  (scholia-db-annotation-orphaned-at orphan)))
          (should (equal (scholia-db-annotation-orphaned-at deep)
                         (scholia-db-annotation-orphaned-at orphan)))
          (should-not (scholia-db-annotation-orphaned-from attached))
          (should-not (scholia-db-annotation-orphaned-at attached))
          (should (equal (scholia-db-annotation-text orphan) "a reply"))
          (should (equal (scholia-db-annotation-reply-to orphan) "id-gamma"))
          (let ((stamped-at (scholia-db-annotation-orphaned-at orphan)))
            (sleep-for 1)
            (scholia-db-save session file (list delta) "checksum-three")
            (let ((again (scholia-db-test--annotations session file)))
              (should (equal (scholia-db-annotation-orphaned-at
                              (scholia-db-test--with-id "id-reply" again))
                             stamped-at))
              (should (equal (scholia-db-annotation-orphaned-at
                              (scholia-db-test--with-id "id-nested" again))
                             stamped-at))
              (should (equal (scholia-db-annotation-orphaned-from
                              (scholia-db-test--with-id "id-nested" again))
                             "id-gamma")))
            (let ((late (scholia-db-test--reply "id-late" "later"
                                                "id-reply")))
              (scholia-db-save session file (list gamma delta late)
                               "checksum-four")
              (let* ((back (scholia-db-test--annotations session file))
                     (fresh (scholia-db-test--with-id "id-late" back))
                     (historical (scholia-db-test--with-id "id-reply" back)))
                (should (equal (scholia-db-test--ids back)
                               '("id-delta" "id-gamma" "id-kept" "id-late"
                                 "id-nested" "id-reply")))
                (should-not (scholia-db-annotation-orphaned-from fresh))
                (should-not (scholia-db-annotation-orphaned-at fresh))
                (should (equal (scholia-db-annotation-orphaned-at historical)
                               stamped-at))
                (should (equal (scholia-db-annotation-orphaned-from historical)
                               "id-gamma"))))))))))


;;;; The record and annotation surface

(ert-deftest scholia-db-record-surface-looks-up-adds-replaces-and-removes-by-file ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (other (expand-file-name "other.txt" scholia-session-directory))
             (session (scholia-db-test--session-file "records"))
             (gamma (scholia-db-test--annotation "id-gamma" "on gamma"
                                                 (scholia-db-test--bounds "gamma")))
             (delta (scholia-db-test--annotation "id-delta" "on delta"
                                                 (scholia-db-test--bounds "delta"))))
        (write-region scholia-db-test--source nil other nil 'silent)
        (scholia-db-save session file (list gamma) "checksum-one")
        (should (equal (scholia-db-record-file (scholia-db-record session file))
                       file))
        (should-not (scholia-db-record session other))
        (scholia-db-store-record
         session (scholia-db-make-record other (list delta) "checksum-other"))
        (should (equal (sort (scholia-db-files session) #'string<)
                       (sort (list file other) #'string<)))
        (should (equal (scholia-db-test--ids
                        (scholia-db-record-annotations
                         (scholia-db-record session other)))
                       '("id-delta")))
        (scholia-db-store-record
         session
         (scholia-db-make-record other (list gamma delta) "checksum-again"))
        (should (equal (length (scholia-db-files session)) 2))
        (should (equal (scholia-db-test--ids
                        (scholia-db-record-annotations
                         (scholia-db-record session other)))
                       '("id-delta" "id-gamma")))
        (should (equal (scholia-db-record-checksum
                        (scholia-db-record session other))
                       "checksum-again"))
        (should (equal (scholia-db-test--ids
                        (scholia-db-record-annotations
                         (scholia-db-record session file)))
                       '("id-gamma")))
        (scholia-db-remove-record session file)
        (should (equal (scholia-db-files session) (list other)))
        (should-not (scholia-db-record session file))))))

(ert-deftest scholia-db-annotation-accessors-and-keyed-mutators-survive-a-round-trip ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "mutation"))
             (bounds (scholia-db-test--bounds "gamma"))
             (access '(:kind git :path "/source.txt" :revision "abc123"))
             (gamma (append (scholia-db-test--annotation
                             "id-gamma" "on gamma" bounds)
                            (list :source-id "source:gamma"
                                  :access access
                                  :snapshot scholia-db-test--source
                                  :snapshot-status 'full
                                  :snapshot-truncated nil
                                  :extension "preserved")))
             (reply (scholia-db-test--reply "id-reply" "a reply" "id-gamma"))
             (record (scholia-db-make-record file (list gamma) "checksum-entry"))
             (entry (scholia-db-make-entry "mutation" file record gamma)))
        (should (equal entry
                       (list :session "mutation" :file file
                             :record record :annotation gamma)))
        (should (equal (scholia-db-entry-session entry) "mutation"))
        (should (equal (scholia-db-entry-file entry) file))
        (should (eq (scholia-db-entry-record entry) record))
        (should (eq (scholia-db-entry-annotation entry) gamma))
        (should (equal (scholia-db-annotation-id gamma) "id-gamma"))
        (should (equal (scholia-db-annotation-beg gamma) (car bounds)))
        (should (equal (scholia-db-annotation-end gamma) (cdr bounds)))
        (should (equal (scholia-db-annotation-text gamma) "on gamma"))
        (should (equal (scholia-db-annotation-annotated-text gamma) "gamma"))
        (should (equal (scholia-db-annotation-source-id gamma) "source:gamma"))
        (should (equal (scholia-db-annotation-access gamma) access))
        (should (equal (scholia-db-annotation-snapshot gamma)
                       scholia-db-test--source))
        (should (eq (scholia-db-annotation-snapshot-status gamma) 'full))
        (should-not (scholia-db-annotation-snapshot-truncated-p gamma))
        (setq gamma
              (scholia-db-annotation-set-access
               gamma '(:kind file :path "/fallback.txt")))
        (should (equal (scholia-db-annotation-access gamma)
                       '(:kind file :path "/fallback.txt")))
        (should (equal (plist-get gamma :extension) "preserved"))
        (should-not (scholia-db-annotation-reply-p gamma))
        (should (scholia-db-annotation-reply-p reply))
        (should (equal (scholia-db-annotation-reply-to reply) "id-gamma"))
        (let* ((shuffled (list :sends nil :reply-to nil :position :margin :color 0
                               :end-column nil :column nil :line-text nil :line nil
                               :annotated-text "gamma" :text "on gamma"
                               :end (cdr bounds) :beg (car bounds) :id "id-shuffled"))
               (renamed (scholia-db-annotation-set-text shuffled "only the text")))
          (should (equal (scholia-db-annotation-id shuffled) "id-shuffled"))
          (should (equal (scholia-db-annotation-beg shuffled) (car bounds)))
          (should (equal (scholia-db-annotation-end shuffled) (cdr bounds)))
          (should (equal (scholia-db-annotation-annotated-text shuffled) "gamma"))
          (should (equal (scholia-db-annotation-text renamed) "only the text"))
          (should (equal (scholia-db-annotation-id renamed) "id-shuffled"))
          (should (equal (scholia-db-annotation-beg renamed) (car bounds)))
          (should (equal (scholia-db-annotation-end renamed) (cdr bounds)))
          (should (equal (scholia-db-annotation-annotated-text renamed) "gamma"))
          (should-not (scholia-db-annotation-reply-p renamed)))
        (let* ((retexted (scholia-db-annotation-set-text gamma "revised note"))
               (moved (scholia-db-annotation-set-bounds retexted 4 9)))
          (should (equal (scholia-db-annotation-text retexted) "revised note"))
          (should (equal (scholia-db-annotation-id retexted) "id-gamma"))
          (should (equal (scholia-db-annotation-beg moved) 4))
          (should (equal (scholia-db-annotation-end moved) 9))
          (should (equal (scholia-db-annotation-text moved) "revised note"))
          (scholia-db-save session file (list moved) "checksum-one")
          (let ((loaded (car (scholia-db-test--annotations session file))))
            (should (equal (scholia-db-annotation-id loaded) "id-gamma"))
            (should (equal (scholia-db-annotation-text loaded) "revised note"))
            (should (equal (scholia-db-annotation-beg loaded) 4))
            (should (equal (scholia-db-annotation-source-id loaded) "source:gamma"))
            (should (equal (scholia-db-annotation-access loaded)
                           '(:kind file :path "/fallback.txt")))
            (should (equal (scholia-db-annotation-snapshot loaded)
                           scholia-db-test--source))
            (should (eq (scholia-db-annotation-snapshot-status loaded) 'full))
            (should-not (scholia-db-annotation-snapshot-truncated-p loaded))
            (should (equal (plist-get loaded :extension) "preserved"))))))))


;;;; The checksum-drift re-search

(ert-deftest scholia-db-buffer-annotations-relocate-within-the-search-window-on-drift ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "drift"))
             (gamma-beg (car (scholia-db-test--bounds "gamma")))
             (gamma (scholia-db-test--annotation "id-gamma" "on gamma"
                                                 (scholia-db-test--bounds "gamma")))
             (beta-beg (car (scholia-db-test--bounds "beta")))
             (beta (scholia-db-test--annotation "id-beta" "on beta"
                                                (scholia-db-test--bounds "beta")))
             (record nil))
        (scholia-db-save session file (list gamma beta) "checksum-one")
        (setq record (scholia-db-record session file))
        (let* ((kept (scholia-db-buffer-annotations record "checksum-one"))
               (unmoved (scholia-db-test--with-id "id-gamma" kept)))
          (should (equal (scholia-db-test--ids kept) '("id-beta" "id-gamma")))
          (should (equal (scholia-db-annotation-beg unmoved) gamma-beg)))
        (save-excursion
          (goto-char (point-min))
          (insert "xx ")
          (search-forward "beta")
          (replace-match "zeta")
          (goto-char (point-max))
          (insert "filler five\nfiller six\nfiller seven\nan echo of beta again\n"))
        (let ((far (save-excursion
                     (goto-char (point-min))
                     (search-forward "beta" nil t))))
          (should far)
          (should (> (- (line-number-at-pos far t) (line-number-at-pos beta-beg t))
                     scholia-search-region-lines-delta)))
        (let* ((unplaced nil)
               (relocated (scholia-db-buffer-annotations
                           record "checksum-two"
                           (lambda (dropped) (setq unplaced dropped))))
               (moved (car relocated)))
          (should (equal (scholia-db-test--ids relocated) '("id-gamma")))
          (should (equal (buffer-substring-no-properties
                          (scholia-db-annotation-beg moved)
                          (scholia-db-annotation-end moved))
                         "gamma"))
          (should-not (equal (scholia-db-annotation-beg moved) gamma-beg))
          (should (equal (scholia-db-test--ids unplaced) '("id-beta")))
          (should (equal (scholia-db-annotation-line-text (car unplaced))
                         "beta two"))
          (scholia-db-save session file relocated "checksum-two" unplaced)
          (let* ((stored (scholia-db-test--annotations session file))
                 (kept (scholia-db-test--with-id "id-beta" stored)))
            (should (equal (scholia-db-test--ids stored)
                           '("id-beta" "id-gamma")))
            (should (equal (scholia-db-annotation-line kept) 2))
            (should (equal (scholia-db-annotation-line-text kept) "beta two"))
            (should (equal (scholia-db-annotation-annotated-text kept)
                           "beta"))
            (should (equal (scholia-db-record-checksum
                            (scholia-db-record session file))
                           "checksum-one"))
            (let* ((still nil)
                   (reopened (scholia-db-buffer-annotations
                              (scholia-db-record session file) "checksum-two"
                              (lambda (dropped) (setq still dropped)))))
              (should (equal (scholia-db-test--ids reopened) '("id-gamma")))
              (should (equal (scholia-db-test--ids still) '("id-beta")))
              (scholia-db-save session file reopened "checksum-two")
              (should (equal (scholia-db-record-checksum
                              (scholia-db-record session
                                                 file))
                             "checksum-two")))))))))

(ert-deftest scholia-db-drift-re-search-never-mints-a-new-annotation-id ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "stable-id"))
             (gamma (scholia-db-test--annotation "id-gamma" "on gamma"
                                                 (scholia-db-test--bounds "gamma"))))
        (scholia-db-save session file (list gamma) "checksum-one")
        (save-excursion
          (goto-char (point-min))
          (insert "xx "))
        (let ((relocated (scholia-db-buffer-annotations
                          (scholia-db-record session file) "checksum-two")))
          (should (equal (scholia-db-test--ids relocated) '("id-gamma")))
          (scholia-db-save session file relocated "checksum-two")
          (should (equal (scholia-db-test--ids (scholia-db-test--annotations session file))
                         '("id-gamma"))))))))


(ert-deftest scholia-db-drift-re-search-takes-the-hit-nearest-the-stored-position ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer "header\ntarget\nmiddle\ntarget\nfooter\n"
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "nearest"))
             (first-bounds (scholia-db-test--bounds "target"))
             (second-bounds (scholia-db-test--bounds "target" 2))
             (first (scholia-db-test--annotation "id-first" "on the first" first-bounds))
             (second (scholia-db-test--annotation "id-second" "on the second"
                                                  second-bounds))
             (record nil))
        (scholia-db-save session file (list first second) "checksum-one")
        (setq record (scholia-db-record session file))
        (save-excursion
          (goto-char (point-max))
          (insert "an unrelated trailing line\n"))
        (let ((relocated (scholia-db-buffer-annotations record "checksum-two")))
          (should (equal (scholia-db-test--ids relocated) '("id-first" "id-second")))
          (should (equal (scholia-db-annotation-interval
                          (scholia-db-test--with-id "id-first" relocated))
                         first-bounds))
          (should (equal (scholia-db-annotation-interval
                          (scholia-db-test--with-id "id-second" relocated))
                         second-bounds)))))
    (scholia-test-with-temp-file-buffer buffer "x\nx\nfoo\nbar\n"
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "past-the-limit"))
             (span (scholia-db-test--bounds "foo\nbar"))
             (spanning (scholia-db-annotation-set-bounds
                        (scholia-db-test--annotation "id-span" "on the span" span)
                        (point-min) (point-min))))
        (should (equal scholia-search-region-lines-delta 2))
        (scholia-db-save session file (list spanning) "checksum-one")
        (let ((relocated (scholia-db-buffer-annotations
                          (scholia-db-record session file) "checksum-two")))
          (should (equal (scholia-db-test--ids relocated) '("id-span")))
          (should (equal (scholia-db-annotation-interval (car relocated)) span)))))
    (scholia-test-with-temp-file-buffer buffer "one\ntwo\nedge\ntarget\nfive\n"
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "past-the-window"))
             (edge-bounds (scholia-db-test--bounds "edge"))
             (edge (scholia-db-annotation-set-bounds
                    (scholia-db-test--annotation "id-edge" "on the last line in range"
                                                 edge-bounds)
                    (point-min) (point-min)))
             (beyond (scholia-db-annotation-set-bounds
                      (scholia-db-test--annotation "id-beyond" "one line out of range"
                                                   (scholia-db-test--bounds "target"))
                      (point-min) (point-min))))
        (scholia-db-save session file (list edge beyond) "checksum-one")
        (let ((relocated (scholia-db-buffer-annotations
                          (scholia-db-record session file) "checksum-two")))
          (should (equal (scholia-db-test--ids relocated) '("id-edge")))
          (should (equal (scholia-db-annotation-interval (car relocated))
                         edge-bounds)))))))


;;;; The merge helpers session import consumes

(ert-deftest scholia-db-merge-helpers-expand-overlaps-and-leave-disjoint-annotations-alone ()
  (with-temp-buffer
    (insert scholia-db-test--overlap-source)
    (let* ((first-bounds (scholia-db-test--bounds "alpha beta"))
           (second-bounds (scholia-db-test--bounds "beta gamma"))
           (span (scholia-db-test--bounds "alpha beta gamma"))
           (first (scholia-db-test--annotation "id-1" "first note" first-bounds))
           (second (scholia-db-test--annotation "id-2" "second note" second-bounds))
           (third (scholia-db-test--annotation "id-3" "third note"
                                               (scholia-db-test--bounds "delta")))
           (reply (scholia-db-test--reply "id-r" "a reply" "id-1")))
      (should (equal (scholia-db-annotation-interval first) first-bounds))
      (should (equal (scholia-db-merge-interval (scholia-db-annotation-interval first)
                                                (scholia-db-annotation-interval second))
                     span))
      (should (scholia-db-annotations-overlap-p first second))
      (should-not (scholia-db-annotations-overlap-p first third))
      (should-not (scholia-db-annotations-overlap-p first reply))
      (should-not (scholia-db-merge-annotations first third))
      (let ((merged (scholia-db-merge-annotations first second)))
        (should (equal (scholia-db-annotation-id merged) "id-1"))
        (should (equal (cons (scholia-db-annotation-beg merged)
                             (scholia-db-annotation-end merged))
                       span))
        (should (equal (scholia-db-annotation-annotated-text merged) "alpha beta gamma"))
        (should (string-match-p "first note" (scholia-db-annotation-text merged)))
        (should (string-match-p "second note" (scholia-db-annotation-text merged))))
      (let ((collapsed (scholia-db-remove-overlaps (list first second third))))
        (should (equal (length collapsed) 2))
        (should (equal (sort (mapcar #'scholia-db-annotation-annotated-text collapsed)
                             #'string<)
                       '("alpha beta gamma" "delta")))))))

(ert-deftest scholia-db-import-joins-an-incoming-database-into-the-rows-per-file ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (other "/nowhere/only-outside.txt")
             (session (scholia-db-test--session-file "import-target"))
             (gamma (scholia-db-test--annotation "id-gamma" "on gamma"
                                                 (scholia-db-test--bounds "gamma")))
             (delta (scholia-db-test--annotation "id-delta" "on delta"
                                                 (scholia-db-test--bounds "delta")))
             (incoming
              (list :scholia scholia-store-format-version
                    :records
                    (list (scholia-db-make-record file (list delta) "checksum-b")
                          (scholia-db-make-record
                           other
                           (list (scholia-db-test--annotation
                                  "id-other" "on beta"
                                  (scholia-db-test--bounds "beta")))
                           "checksum-other")))))
        (scholia-db-save session file (list gamma) "checksum-a")
        (scholia-db-import session incoming)
        (should (equal (sort (scholia-db-files session) #'string<)
                       (sort (list file other) #'string<)))
        (should (equal (scholia-db-test--ids
                        (scholia-db-record-annotations
                         (scholia-db-record session file)))
                       '("id-delta" "id-gamma")))
        (should (equal (scholia-db-test--ids
                        (scholia-db-record-annotations
                         (scholia-db-record session other)))
                       '("id-other")))
        (should (equal (scholia-db-session-name session) "import-target"))))))

(ert-deftest scholia-db-import-folds-an-overlapping-guest-into-the-stored-host ()
  (scholia-test-with-session-directory
    (let* ((file "/nowhere/shared.txt")
           (session (scholia-db-test--session-file "folding"))
           (host (scholia-db-make-annotation "id-host" "host note" 5 10 "hello"))
           (guest (scholia-db-make-annotation "id-guest" "guest note" 5 12
                                              "hello wor"))
           (reply (scholia-db-make-annotation "id-reply" "under the guest"
                                              nil nil nil nil nil "id-guest"))
           (elsewhere (scholia-db-make-annotation "id-far" "far note" 40 44
                                                  "away")))
      (scholia-db-create-session session)
      (scholia-db-store-record
       session (scholia-db-make-record file (list host) "host-sum"))
      (scholia-db-import
       session
       (list :scholia scholia-store-format-version
             :records (list (scholia-db-make-record
                             file (list guest reply elsewhere) "guest-sum"))))
      (let* ((stored (scholia-db-record-annotations
                      (scholia-db-record session file)))
             (folded (scholia-db-test--with-id "id-host" stored)))
        (should (equal (scholia-db-test--ids stored)
                       '("id-far" "id-host" "id-reply")))
        (should (equal (scholia-db-annotation-interval folded) '(5 . 12)))
        (should (string-match-p "host note" (scholia-db-annotation-text folded)))
        (should (string-match-p "guest note" (scholia-db-annotation-text folded)))
        (should (equal (scholia-db-annotation-annotated-text folded) "hello"))
        (should (equal (scholia-db-annotation-interval
                        (scholia-db-test--with-id "id-far" stored))
                       '(40 . 44)))))))


;;;; Review threads

(defun scholia-db-test--queued-send (send-id &rest fields)
  "Return the review send SEND-ID, queued for claude, carrying FIELDS."
  (apply #'scholia-db-make-send
         :send-id send-id :kind 'agent :target "claude" :agent "claude"
         :queued "2026-12-17T10:00:00+0100" fields))

(defun scholia-db-test--sends (session file id)
  "Return the sends the annotation ID of FILE in SESSION holds."
  (scholia-db-annotation-sends
   (scholia-db-test--with-id id (scholia-db-test--annotations session file))))

(defmacro scholia-db-test--with-file (var &rest body)
  "Evaluate BODY with VAR bound to a file holding the fixture source.
No buffer visits it, so what reads it reads it from disk."
  (declare (indent 1) (debug (symbolp body)))
  `(let ((,var (scholia-test--write-temp-file scholia-db-test--source)))
     (unwind-protect
         (progn ,@body)
       (when (file-exists-p ,var)
         (delete-file ,var)))))

(ert-deftest scholia-db-session-values-sit-beside-the-header ()
  (scholia-test-with-session-directory
    (let ((session (scholia-db-test--session-file "values")))
      (should-not (scholia-db-session-value session "anything"))
      (should-not (file-exists-p session))
      (scholia-db-create-session session)
      (scholia-db-store-record
       session (scholia-db-make-record "/nowhere/a.txt" nil "sum"))
      (should-not (scholia-db-session-review-agent session))
      (scholia-db-set-session-value session scholia-db-review-agent-key "claude")
      (scholia-db-set-session-value session "other" '(1 2))
      (should (equal (scholia-db-session-review-agent session) "claude"))
      (should (equal (scholia-db-session-value session "other") '(1 2)))
      (should (equal (scholia-db-session-name session) "values"))
      (should (equal (scholia-db-files session) '("/nowhere/a.txt")))
      (scholia-db-set-session-value session "other" nil)
      (should-not (scholia-db-session-value session "other"))
      (should (equal (scholia-db-session-review-agent session) "claude")))))

(ert-deftest scholia-db-session-values-travel-through-export-and-import ()
  (scholia-test-with-session-directory
    (let ((source (scholia-db-test--session-file "bound"))
          (fresh (scholia-db-test--session-file "fresh"))
          (taken (scholia-db-test--session-file "taken"))
          (export (expand-file-name "export.eld" scholia-session-directory)))
      (scholia-db-set-session-value source scholia-db-review-agent-key "claude")
      (scholia-db-set-session-value taken scholia-db-review-agent-key "codex")
      (scholia-store-write-interchange export (scholia-db-interchange source))
      (let ((incoming (scholia-db-interchange export)))
        (scholia-db-import fresh incoming)
        (scholia-db-import taken incoming))
      (should (equal (scholia-db-session-review-agent fresh) "claude"))
      (should (equal (scholia-db-session-review-agent taken) "codex")))))

(ert-deftest scholia-db-agent-fields-mark-who-wrote-a-turn ()
  (let* ((turn (scholia-db-make-annotation "id-turn" "answer" nil nil nil
                                           nil nil "id-root"))
         (agent (scholia-db-annotation-set-agent turn "claude" "s1" "p1"))
         (replied (scholia-db-annotation-set-agent turn "claude" "s1"))
         (root (scholia-db-annotation-set-review-agent
                (scholia-db-make-annotation "id-root" "note" 1 5 "text")
                "other")))
    (should (eq (scholia-db-annotation-author-kind turn) 'user))
    (should-not (scholia-db-annotation-agent turn))
    (should-not (scholia-db-annotation-session-id turn))
    (should (eq (scholia-db-annotation-author-kind agent) 'agent))
    (should (memq (scholia-db-annotation-author-kind agent)
                  scholia-db-author-kinds))
    (should (equal (scholia-db-annotation-agent agent) "claude"))
    (should (equal (scholia-db-annotation-author agent) "claude"))
    (should (equal (scholia-db-annotation-session-id agent) "s1"))
    (should (equal (scholia-db-annotation-prompt-id agent) "p1"))
    (should-not (scholia-db-annotation-prompt-id replied))
    (should (equal (scholia-db-annotation-review-agent root) "other"))
    (should-not (scholia-db-annotation-review-agent agent))
    (should (equal (scholia-db-annotation-author
                    (scholia-db-annotation-set-agent
                     (scholia-db--with-fields turn :author "Claude Code")
                     "claude" "s1"))
                   "Claude Code"))))

(ert-deftest scholia-db-agent-fields-survive-save-export-and-import ()
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "agent"))
             (target (scholia-db-test--session-file "imported"))
             (bounds (scholia-db-test--bounds "gamma"))
             (rebuilt (scholia-db-test--annotation "id-root" "look" bounds))
             (root (scholia-db-annotation-set-review-agent
                    (scholia-db-annotation-set-agent rebuilt "claude" "s1" "p1")
                    "other"))
             (reply (scholia-db-annotation-set-agent
                     (scholia-db-test--reply "id-reply" "answer" "id-root")
                     "claude" "s1" "p2"))
             (check (lambda (annotations)
                      (let ((root (scholia-db-test--with-id "id-root" annotations))
                            (reply (scholia-db-test--with-id "id-reply"
                                                             annotations)))
                        (should (eq (scholia-db-annotation-author-kind root) 'agent))
                        (should (equal (scholia-db-annotation-agent root) "claude"))
                        (should (equal (scholia-db-annotation-session-id root) "s1"))
                        (should (equal (scholia-db-annotation-prompt-id root) "p1"))
                        (should (equal (scholia-db-annotation-review-agent root)
                                       "other"))
                        (should (equal (scholia-db-annotation-prompt-id reply)
                                       "p2"))))))
        (scholia-db-save session file (list root reply) "checksum-one")
        (scholia-db-save session file (list rebuilt) "checksum-two")
        (funcall check (scholia-db-test--annotations session file))
        (scholia-db-import target (scholia-db-interchange session))
        (funcall check (scholia-db-test--annotations target file))
        (scholia-db-store-record
         target (scholia-db-make-record file (list rebuilt) "checksum-three"))
        (scholia-db-import target (scholia-db-interchange session))
        (funcall check (scholia-db-test--annotations target file))))))

(ert-deftest scholia-db-make-id-mints-distinct-version-1-uuids ()
  (let ((ids (cl-loop repeat 2000 collect (scholia-db-make-id))))
    (should (= (length (delete-dups (copy-sequence ids))) 2000))
    (dolist (id ids)
      (should (string-match-p
               (concat "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-1[0-9a-f]\\{3\\}"
                       "-[89ab][0-9a-f]\\{3\\}-[0-9a-f]\\{12\\}\\'")
               id)))))

(ert-deftest scholia-db-add-root-covers-whole-lines-of-the-file ()
  (scholia-test-with-session-directory
    (scholia-db-test--with-file file
      (let* ((session (scholia-db-test--session-file "roots"))
             (root (scholia-db-add-root session file 2 3 "look here"
                                        :author "claude" :review-agent "other"))
             (single (scholia-db-add-root session file 4 4 "and here")))
        (should (scholia-db-annotation-id root))
        (should-not (equal (scholia-db-annotation-id root)
                           (scholia-db-annotation-id single)))
        (should (equal (scholia-db-annotation-interval root) '(11 . 31)))
        (should (equal (scholia-db-annotation-annotated-text root)
                       "beta two\ngamma three"))
        (should (equal (scholia-db-annotation-text root) "look here"))
        (should (equal (scholia-db-annotation-line root) 2))
        (should (equal (scholia-db-annotation-line-text root) "beta two"))
        (should (equal (scholia-db-annotation-column root) 0))
        (should-not (scholia-db-annotation-reply-p root))
        (should (equal (scholia-db-annotation-author root) "claude"))
        (should (equal (scholia-db-annotation-review-agent root) "other"))
        (should (equal (scholia-db-annotation-annotated-text single) "delta four"))
        (should (equal (scholia-db-test--annotations session file)
                       (list root single)))
        (should-error (scholia-db-add-root session file 3 9 "past the end")
                      :type 'args-out-of-range)
        (should-error (scholia-db-add-root session file 3 2 "backwards")
                      :type 'args-out-of-range)
        (should (= (length (scholia-db-test--annotations session file)) 2))))))

(ert-deftest scholia-db-add-reply-with-send-stores-the-turn-and-its-send ()
  (scholia-test-with-session-directory
    (scholia-db-test--with-file file
      (let* ((session (scholia-db-test--session-file "replies"))
             (root (scholia-db-add-root session file 1 1 "root"))
             (reply (scholia-db-test--reply "id-reply" "a reply"
                                            (scholia-db-annotation-id root)))
             (send (scholia-db-test--queued-send "send-1"))
             (stored (scholia-db-add-reply-with-send session file reply send)))
        (should (equal (scholia-db-annotation-sends stored) (list send)))
        (should (equal (scholia-db-test--with-id
                        "id-reply" (scholia-db-test--annotations session file))
                       stored))))))

(ert-deftest scholia-db-add-agent-turn-stores-one-turn-per-prompt ()
  (scholia-test-with-session-directory
    (let* ((session (scholia-db-test--session-file "ingest"))
           (file "/nowhere/a.txt")
           (other "/nowhere/b.txt")
           (turn (lambda (id prompt)
                   (scholia-db-annotation-set-agent
                    (scholia-db-test--reply id "answer" "id-root")
                    "claude" "s1" prompt)))
           (first (funcall turn "id-a1" "p1")))
      (should (equal (scholia-db-add-agent-turn session file first) first))
      (should (equal (scholia-db-add-agent-turn
                      session other (funcall turn "id-a2" "p1"))
                     first))
      (should (equal (scholia-db-annotation-id
                      (scholia-db-add-agent-turn
                       session file (funcall turn "id-a3" "p2")))
                     "id-a3"))
      (should (equal (scholia-db-test--ids
                      (scholia-db-test--annotations session file))
                     '("id-a1" "id-a3")))
      (should-not (scholia-db-record session other)))))

(ert-deftest scholia-db-update-send-merges-monotonically-wherever-filed ()
  (scholia-test-with-session-directory
    (let* ((session (scholia-db-test--session-file "updates"))
           (file "/nowhere/b.txt")
           (root (scholia-db-annotation-add-send
                  (scholia-db-make-annotation "id-root" "note" 1 5 "text")
                  (scholia-db-test--queued-send "send-1"))))
      (scholia-db-store-record
       session (scholia-db-make-record "/nowhere/a.txt" nil "sum-a"))
      (scholia-db-store-record
       session (scholia-db-make-record file (list root) "sum-b"))
      (scholia-db-update-send session "id-root" "send-1"
                              :typing "T1" :session-id "s1" :transcript "/t.jsonl")
      (scholia-db-update-send session "id-root" "send-1" :typed "T2")
      (let ((send (scholia-db-update-send session "id-root" "send-1"
                                          :typing "T9" :typed nil
                                          :delivered "T3")))
        (should (equal (scholia-db-send-typing send) "T1"))
        (should (equal (scholia-db-send-typed send) "T2"))
        (should (equal (scholia-db-send-delivered send) "T3"))
        (should (equal (scholia-db-send-session-id send) "s1"))
        (should (equal (scholia-db-send-transcript send) "/t.jsonl"))
        (should (equal (scholia-db-send-queued send) "2026-12-17T10:00:00+0100"))
        (should (equal (scholia-db-test--sends session file "id-root")
                       (list send))))
      (should-not (scholia-db-update-send session "id-root" "no-such" :typed "x"))
      (should-not (scholia-db-update-send session "no-such" "send-1" :typed "x"))
      (should (= (length (scholia-db-test--sends session file "id-root")) 1)))))

(ert-deftest scholia-db-a-save-keeps-the-typed-state-of-a-stale-queued-send ()
  "AC-18: a buffer's stale queued send merges into the typed one by id."
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer scholia-db-test--source
      (let* ((file (buffer-file-name buffer))
             (session (scholia-db-test--session-file "stale"))
             (stale (scholia-db-annotation-add-send
                     (scholia-db-test--annotation
                      "id-root" "note" (scholia-db-test--bounds "beta"))
                     (scholia-db-test--queued-send "send-1")))
             (typed-p (lambda ()
                        (let ((sends (scholia-db-test--sends
                                      session file "id-root")))
                          (should (= (length sends) 1))
                          (should (equal (scholia-db-send-id (car sends))
                                         "send-1"))
                          (should (equal (scholia-db-send-typed (car sends))
                                         "T2"))))))
        (scholia-db-save session file (list stale) "checksum-one")
        (scholia-db-update-send session "id-root" "send-1"
                                :typing "T1" :typed "T2")
        (scholia-db-save session file (list stale) "checksum-two")
        (funcall typed-p)
        (scholia-db-save session file nil "checksum-three" (list stale))
        (funcall typed-p)))))

(ert-deftest scholia-db-merge-sends-keys-on-the-send-id-and-keeps-legacy-sends ()
  (let ((legacy-a '(:at "A" :kind agent :target "a"))
        (legacy-b '(:at "B" :kind agent :target "b"))
        (typed '(:send-id "s1" :queued "Q" :typing "T1" :typed "T2"))
        (stale '(:send-id "s1" :queued "Q" :label "late"))
        (other '(:send-id "s2" :queued "Q")))
    (should (equal (scholia-db--merge-sends (list legacy-a) (list legacy-a legacy-b))
                   (list legacy-a legacy-b)))
    (should (equal (scholia-db--merge-sends (list legacy-a typed)
                                            (list stale legacy-a other))
                   (list legacy-a
                         '(:send-id "s1" :queued "Q" :typing "T1" :typed "T2"
                                    :label "late")
                         other)))))

(ert-deftest scholia-db-update-send-keeps-a-drop ()
  (scholia-test-with-session-directory
    (let* ((session (scholia-db-test--session-file "drops"))
           (file "/nowhere/a.txt")
           (root (scholia-db-annotation-add-send
                  (scholia-db-make-annotation "id-root" "note" 1 5 "text")
                  (scholia-db-test--queued-send "send-1"))))
      (scholia-db-store-record session (scholia-db-make-record file (list root) "sum"))
      (should-not (scholia-db-send-dropped
                   (car (scholia-db-test--sends session file "id-root"))))
      (scholia-db-update-send session "id-root" "send-1" :dropped "T1")
      (let ((send (scholia-db-update-send session "id-root" "send-1" :dropped "T9")))
        (should (equal (scholia-db-send-dropped send) "T1"))))))

(ert-deftest scholia-db-annotation-sent-p-counts-what-reached-a-receiver ()
  "A send review made counts once typing began; any other send at once."
  (let ((with-sends (lambda (&rest sends)
                      (let ((annotation (scholia-db-make-annotation
                                         "id-a" "note" 1 5 "text")))
                        (dolist (send sends annotation)
                          (setq annotation (scholia-db-annotation-add-send
                                            annotation send))))))
        (send (lambda (&rest fields)
                (apply #'scholia-db-make-send :kind 'agent :target "t" fields))))
    (should-not (scholia-db-annotation-sent-p (funcall with-sends)))
    (should (scholia-db-annotation-sent-p (funcall with-sends (funcall send))))
    (should-not (scholia-db-annotation-sent-p
                 (funcall with-sends (funcall send :queued "Q"))))
    (should-not (scholia-db-annotation-sent-p
                 (funcall with-sends (funcall send :queued "Q" :dropped "D"))))
    (dolist (reached '((:typing "T") (:typed "T") (:delivered "T")))
      (should (scholia-db-annotation-sent-p
               (funcall with-sends (apply send :queued "Q" reached)))))
    (should (scholia-db-annotation-sent-p
             (funcall with-sends (funcall send :queued "Q") (funcall send))))))

(ert-deftest scholia-db-import-merges-sends-by-id-monotonically ()
  (scholia-test-with-session-directory
    (let* ((session (scholia-db-test--session-file "host"))
           (file "/nowhere/a.txt")
           (annotation (scholia-db-make-annotation "id-root" "note" 1 5 "text"))
           (queued (scholia-db-test--queued-send "send-1"))
           (typed (scholia-db--with-fields queued :typing "T1" :typed "T2"))
           (legacy '(:at "A" :kind terminal :target "t"))
           (import (lambda (&rest sends)
                     (scholia-db-import
                      session
                      (list :scholia scholia-store-format-version
                            :records
                            (list (scholia-db-make-record
                                   file
                                   (list (scholia-db--with-fields
                                          annotation :sends sends))
                                   "guest-sum")))))))
      (scholia-db-store-record
       session (scholia-db-make-record
                file (list (scholia-db-annotation-add-send annotation queued))
                "host-sum"))
      (funcall import typed legacy)
      (should (equal (scholia-db-test--sends session file "id-root")
                     (list typed legacy)))
      (funcall import queued legacy)
      (should (equal (scholia-db-test--sends session file "id-root")
                     (list typed legacy))))))

(provide 'scholia-db-test)
;;; scholia-db-test.el ends here
