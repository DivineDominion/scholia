;;; scholia-herdr.el --- Send annotations to herdr  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Maintainer: Sören Nikolaus <soeren@code17.io>
;; URL: https://github.com/srnnkls/scholia
;; Keywords: convenience, tools

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Sends rendered annotations to an agent or terminal managed by herdr.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'herdr)
(require 'herdr-agent)
(require 'herdr-input)
(require 'scholia-core)
(require 'scholia-db)
(require 'scholia-export)
(require 'scholia-thread)

(defun scholia-herdr--format ()
  "Return the format used for a herdr send."
  (or scholia-herdr-send-format scholia-export-format))

(defun scholia-herdr--entries ()
  "Return the agents and plain terminals available to receive a send."
  (append (herdr-agent-sessions)
          (mapcar (lambda (terminal) (cons '(kind . "herdr") terminal))
                  (seq-remove #'scholia-herdr--agent-p
                              (herdr-terminal-entries)))))

(defun scholia-herdr--entry ()
  "Return the target entry chosen for a send."
  (let ((entries (scholia-herdr--entries)))
    (if scholia-herdr-default-target
        (or (cl-find-if
             (lambda (entry)
               (equal scholia-herdr-default-target
                      (or (alist-get 'name entry)
                          (alist-get 'terminal_id entry))))
             entries)
            (user-error "No herdr target named %s"
                        scholia-herdr-default-target))
      (herdr-read-entry "Send annotations to herdr: " entries))))

(defun scholia-herdr--agent-p (entry)
  "Return non-nil when ENTRY represents an agent."
  (alist-get 'agent entry))

(defun scholia-herdr--target (entry)
  "Return the API target named by ENTRY."
  (if (scholia-herdr--agent-p entry)
      (or (alist-get 'name entry) (alist-get 'terminal_id entry))
    (alist-get 'terminal_id entry)))

(defun scholia-herdr--send-record (entry format scope)
  "Return the send record for ENTRY, FORMAT, and SCOPE."
  (scholia-db-make-send
   :kind (if (scholia-herdr--agent-p entry) 'agent 'terminal)
   :target (scholia-herdr--target entry)
   :label (alist-get 'label entry)
   :format format
   :scope scope))

(defun scholia-herdr--replace-sent (annotations sent)
  "Return ANNOTATIONS with the entries of SENT replacing matching ones."
  (mapcar
   (lambda (annotation)
     (or (seq-find (lambda (updated)
                     (equal (scholia-db-annotation-id updated)
                            (scholia-db-annotation-id annotation)))
                   sent)
         annotation))
   annotations))

(defun scholia-herdr--dispatch (entry text)
  "Send TEXT to ENTRY's herdr terminal."
  (let ((terminal (alist-get 'terminal_id entry)))
    (if (scholia-herdr--agent-p entry)
        (herdr-agent-prompt terminal text)
      (herdr-input-send terminal text))))

(defun scholia-herdr--send (annotations payload format scope persist)
  "Send ANNOTATIONS as PAYLOAD in FORMAT and SCOPE.
Call PERSIST with durable send metadata after success."
  (let* ((entry (scholia-herdr--entry))
         (send (scholia-herdr--send-record entry format scope)))
    (scholia-db-send-batch
     annotations send
     (lambda () (scholia-herdr--dispatch entry payload))
     persist)))

(defun scholia-herdr--store-buffer (sent send &optional owner)
  "Store this buffer after recording SENT with SEND for OWNER."
  (let* ((owner (or owner (scholia-session-name)))
         (unplaced (scholia-core--state-get owner :unplaced)))
    (scholia-db-add-send-batch
     (scholia-session-file owner)
     (mapcar #'scholia-db-annotation-id sent)
     send)
    (scholia-core--state-put
     owner :unplaced (scholia-herdr--replace-sent unplaced sent))
    (when (equal owner (scholia-session-name))
      (setq-local scholia--unplaced-annotations
                  (scholia-herdr--replace-sent
                   scholia--unplaced-annotations sent)))
    (scholia-core--store
     (scholia-herdr--replace-sent
      (scholia-core--buffer-annotations owner) sent)
     owner)))

(defun scholia-herdr--buffer-payload (&optional owner)
  "Return the annotations exported from this buffer for OWNER."
  (scholia-export--payload owner))

(defun scholia-herdr--overlapping (annotations beg end)
  "Return the root ANNOTATIONS overlapping BEG to END."
  (seq-filter
   (lambda (annotation)
     (and (not (scholia-db-annotation-reply-p annotation))
          (< (scholia-db-annotation-beg annotation) end)
          (< beg (scholia-db-annotation-end annotation))))
   annotations))

(defun scholia-herdr--render-session (session records format)
  "Return SESSION rendered as FORMAT from its RECORDS."
  (cl-letf (((symbol-function 'scholia-export--session-records)
             (lambda (_session) records)))
    (scholia-export-session session nil format)))

(defun scholia-herdr--threads (roots annotations)
  "Return ROOTS among ANNOTATIONS with every reply under them, in order."
  (let ((ids (mapcar #'scholia-db-annotation-id roots))
        (grown t))
    (while grown
      (setq grown nil)
      (dolist (annotation annotations)
        (when (and (scholia-db-annotation-reply-p annotation)
                   (member (scholia-db-annotation-reply-to annotation) ids)
                   (not (member (scholia-db-annotation-id annotation) ids)))
          (push (scholia-db-annotation-id annotation) ids)
          (setq grown t))))
    (delete-dups
     (seq-filter (lambda (annotation)
                   (member (scholia-db-annotation-id annotation) ids))
                 (append roots annotations)))))

(defun scholia-herdr--select (session entries)
  "Return what a send from SESSION carries of ENTRIES, or signal there is none.
ENTRIES are files consed onto their annotations, and the selection is
the one `scholia-thread-select-send' makes."
  (or (scholia-thread-select-send (scholia-session-file session)
                                  (seq-filter #'cdr entries))
      (user-error "No annotations to send")))

(defun scholia-herdr--review-p (session)
  "Return non-nil when SESSION's sends go to `scholia-review-send-function'."
  (and scholia-review-send-function
       (scholia-db-session-review-agent (scholia-session-file session))))

(defun scholia-herdr--candidates (session roots payload)
  "Return what a send of ROOTS among PAYLOAD from SESSION starts from.
A session bound to an agent takes every reply under ROOTS as well, its
turns going out one by one; an unbound one takes ROOTS alone."
  (if (scholia-db-session-review-agent (scholia-session-file session))
      (scholia-herdr--threads roots payload)
    roots))

(defun scholia-herdr-annotations (scope &optional beg end)
  "Return the annotations a send of SCOPE would carry from this buffer.
SCOPE is `point', the annotations covering point; `region', those
overlapping BEG to END; `file', every one of this file; or `session',
every one of the session this buffer annotates into.  Each entry is a
file, or nil for a buffer visiting none, consed onto its annotations,
replies included, as `scholia-thread-select-send' selects them.  Nothing
is sent or recorded, and nil comes back where the scope holds none."
  (scholia-thread-select-send
   (scholia-session-file)
   (if (eq scope 'session)
       (mapcar (lambda (record)
                 (cons (scholia-db-record-file record)
                       (scholia-db-record-annotations record)))
               (seq-filter #'scholia-db-record-annotations
                           (scholia-herdr--session-records
                            (scholia-session-name))))
     (let* ((payload (scholia-herdr--buffer-payload))
            (roots (pcase scope
                     ('point (scholia-herdr--overlapping
                              payload (point) (1+ (point))))
                     ('region (scholia-herdr--overlapping payload beg end))
                     ('file (append payload scholia--unplaced-annotations)))))
       (when roots
         (list (cons (buffer-file-name (buffer-base-buffer))
                     (if (eq scope 'file)
                         roots
                       (scholia-herdr--threads roots payload)))))))))

(defun scholia-herdr-render (scope entries &optional session)
  "Return ENTRIES taken from SESSION by SCOPE as a send carries them.
ENTRIES are files, or buffers, consed onto their annotations, as
`scholia-herdr-annotations' gives them.  They are rendered in
`scholia-herdr-send-format', files named relative to
`scholia-export-directory' or else the project root.  SESSION defaults
to the one this buffer annotates into."
  (let ((scholia-export-directory
         (or scholia-export-directory (funcall scholia-project-root-function))))
    (scholia-export-section entries (scholia-herdr--format)
                            (or session (scholia-session-name)) scope)))

(defun scholia-herdr--send-buffer (candidates scope &optional owner)
  "Send what a send of OWNER carries of CANDIDATES from this buffer with SCOPE.
OWNER defaults to the session this buffer annotates into.  Where
`scholia-herdr--review-p' holds for it, the selection goes to
`scholia-review-send-function'; otherwise it is rendered and typed."
  (let* ((session (or owner (scholia-session-name)))
         (entries (scholia-herdr--select
                   session
                   (list (cons (buffer-file-name (buffer-base-buffer))
                               candidates)))))
    (if (scholia-herdr--review-p session)
        (funcall scholia-review-send-function session entries)
      (let ((annotations (cdar entries)))
        (scholia-herdr--send
         annotations
         (scholia-herdr-render scope (list (cons (current-buffer) annotations))
                               owner)
         (scholia-herdr--format) scope
         (lambda (sent send)
           (scholia-herdr--store-buffer sent send owner)))))))

;;;###autoload
(defun scholia-herdr-send ()
  "Send the annotation at point to a herdr target."
  (interactive)
  (let* ((chain (scholia-core--select-chain))
         (owner (and chain (or (scholia-chain-owner chain)
                               (scholia-session-name))))
         (annotation (and chain (scholia-core--chain-annotation chain))))
    (unless annotation
      (user-error "No annotation at point"))
    (let* ((id (scholia-db-annotation-id annotation))
           (payload (scholia-herdr--buffer-payload owner)))
      (scholia-herdr--send-buffer
       (scholia-herdr--candidates
        owner
        (seq-filter (lambda (candidate)
                      (equal id (scholia-db-annotation-id candidate)))
                    payload)
        payload)
       'point owner))))

;;;###autoload
(defun scholia-herdr-send-region (&optional beg end)
  "Send annotations overlapping BEG to END to a herdr target."
  (interactive "r")
  (let ((beg (or beg (region-beginning)))
        (end (or end (region-end)))
        (payload (scholia-herdr--buffer-payload)))
    (scholia-herdr--send-buffer
     (scholia-herdr--candidates (scholia-session-name)
                                (scholia-herdr--overlapping payload beg end)
                                payload)
     'region)))

;;;###autoload
(defun scholia-herdr-send-file ()
  "Send all annotations of this file to a herdr target."
  (interactive)
  (scholia-herdr--send-buffer (append (scholia-herdr--buffer-payload)
                                      scholia--unplaced-annotations)
                              'file))

(defun scholia-herdr--session-records (session)
  "Return the records stored in SESSION."
  (delq nil
        (mapcar (lambda (file)
                  (scholia-db-record (scholia-session-file session) file))
                (scholia-db-files (scholia-session-file session)))))

(defun scholia-herdr--store-session (session sent send)
  "Store SESSION after recording SENT with SEND."
  (scholia-db-add-send-batch
   (scholia-session-file session)
   (mapcar #'scholia-db-annotation-id sent)
   send))

;;;###autoload
(defun scholia-herdr-send-session (session)
  "Send all annotations of SESSION to a herdr target."
  (interactive
   (list (completing-read "Session: " (scholia-session-list) nil t)))
  (let* ((records (scholia-herdr--session-records session))
         (entries (scholia-herdr--select
                   session
                   (mapcar (lambda (record)
                             (cons (scholia-db-record-file record)
                                   (scholia-db-record-annotations record)))
                           records))))
    (if (scholia-herdr--review-p session)
        (funcall scholia-review-send-function session entries)
      (let ((format (scholia-herdr--format))
            (records (mapcar (lambda (record)
                               (let ((file (scholia-db-record-file record)))
                                 (scholia-db-make-record
                                  file (cdr (assoc file entries))
                                  (scholia-db-record-checksum record))))
                             records)))
        (scholia-herdr--send
         (apply #'append (mapcar #'cdr entries))
         (if (memq format '(compact yaml))
             (scholia-herdr-render
              'session
              (mapcar (lambda (record)
                        (cons (scholia-db-record-file record)
                              (scholia-db-record-annotations record)))
                      records)
              session)
           (scholia-herdr--render-session session records format))
         format 'session
         (lambda (sent send) (scholia-herdr--store-session session sent send)))))))

(provide 'scholia-herdr)
;;; scholia-herdr.el ends here
