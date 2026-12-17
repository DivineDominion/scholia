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

(require 'map)
(require 'seq)
(require 'scholia-vars)
(require 'scholia-db)
(require 'scholia-overlay)
(require 'scholia-render)
(require 'scholia-thread)
(require 'scholia-core)

(declare-function cera-slide-over "cera-frame" (buffer window keep-line on-close))
(declare-function lectio-render "lectio" (markdown &optional code))


;;;; Finding the thread

(defvar-local scholia-view--origin nil
  "Where the reading view in this buffer was opened from, or nil.
A plist: `:buffer' the buffer and `:chain-id' the chain whose thread it
shows, and `:host' `slide-over' or `window', what shows it.")

(defvar-local scholia-view--readings nil
  "Alist of chain ids and the reading views open for their threads.")

(defun scholia-view--key (chain)
  "Return the id CHAIN's overlays share, which re-chaining passes on."
  (overlay-get (car chain) 'scholia--chain-id))

(defun scholia-view--chain ()
  "Return the chain at point, signalling a `user-error' where there is none."
  (or (car (scholia-chains-at))
      (user-error "No annotation at point")))

(defun scholia-view--chain-of (key)
  "Return the chain of this buffer whose id is KEY, or nil."
  (seq-find (lambda (chain) (eq (scholia-view--key chain) key))
            (scholia-buffer-chains)))

(defun scholia-view--thread (chain)
  "Return CHAIN's thread as `scholia-chain-thread' does, with its turns.
`:turns' holds the root first and then each reply the buffer draws, in
thread order."
  (let ((thread (scholia-chain-thread chain)))
    (append thread
            (list :turns (cons (plist-get thread :root)
                               (mapcar #'cdr (alist-get (scholia-view--key chain)
                                                        scholia--replies)))))))

(defun scholia-view--thread-chains (file root-id)
  "Return the buffers visiting FILE, each consed onto its chain ROOT-ID heads."
  (let ((file (expand-file-name file))
        (found nil))
    (dolist (buffer (buffer-list))
      (when (and (buffer-local-value 'scholia-mode buffer)
                 (buffer-file-name buffer)
                 (equal (expand-file-name (buffer-file-name buffer)) file))
        (with-current-buffer buffer
          (dolist (chain (scholia-buffer-chains))
            (when (equal (scholia-db-annotation-id
                          (plist-get (scholia-chain-thread chain) :root))
                         root-id)
              (push (cons buffer chain) found))))))
    (nreverse found)))


;;;; The reading view

(defvar-keymap scholia-view-reading-mode-map
  :doc "Keys of a thread's reading view."
  :parent special-mode-map
  "r" #'scholia-view-reply
  "q" #'scholia-view-step-back
  "p" #'scholia-view-promote
  "C-c C-r" #'scholia-view-reply
  "C-c C-b" #'scholia-view-step-back)

(define-derived-mode scholia-view-reading-mode special-mode "Scholia-Thread"
  "Major mode of a thread's reading view.
The view holds the anchor's text and one section per turn; it is built
again on `revert-buffer' and killed when it closes.

\\{scholia-view-reading-mode-map}"
  (setq-local revert-buffer-function #'scholia-view--revert))

(defun scholia-view--location (file root)
  "Return FILE and the line ROOT covers, as the reading view heads it."
  (let ((line (scholia-db-annotation-line root)))
    (if line
        (format "%s:%d" (abbreviate-file-name file) line)
      (abbreviate-file-name file))))

(defun scholia-view--heading (session turn)
  "Return the heading of TURN of SESSION: its id, author and status."
  (let ((author (scholia-db-annotation-author turn))
        (status (and scholia-thread-status-function
                     (funcall scholia-thread-status-function session turn))))
    (concat (format "[%s]" (scholia-db-annotation-id turn))
            (and author (concat " " author))
            (and status
                 (concat " · "
                         (when-let* ((glyph (alist-get status scholia-thread-status-glyphs)))
                           (concat glyph " "))
                         (symbol-name status))))))

(defun scholia-view--body (text)
  "Return TEXT as the reading view draws it, through lectio where it is there."
  (if (fboundp 'lectio-render)
      (lectio-render text)
    text))

(defun scholia-view-reading-buffer (session file thread)
  "Return the reading view of THREAD of FILE in SESSION, built afresh.
THREAD is the thread's turns, its root first.  The buffer opens with the
anchor's stored text and holds one section per turn, its author and the
status `scholia-thread-status-function' gives over its text, rendered by
`lectio-render' where lectio is installed and as plain text otherwise.
It is rebuilt on every open and killed when the view closes (FR-15,
AD-8)."
  (require 'lectio nil t)
  (let* ((root (car thread))
         (buffer (get-buffer-create
                  (format "*scholia thread %s*" (scholia-db-annotation-id root)))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'scholia-view-reading-mode)
        (scholia-view-reading-mode))
      (let ((inhibit-read-only t)
            (anchor (or (scholia-db-annotation-annotated-text root)
                        (scholia-db-annotation-line-text root))))
        (erase-buffer)
        (insert (propertize (scholia-view--location file root) 'face 'scholia-author)
                "\n")
        (when anchor
          (insert (propertize anchor 'face 'italic) "\n"))
        (dolist (turn thread)
          (insert "\n"
                  (propertize (scholia-view--heading session turn) 'face 'bold)
                  "\n"
                  (scholia-view--body (or (scholia-db-annotation-text turn) ""))
                  "\n"))
        (goto-char (point-min))))
    buffer))

(defun scholia-view--rebuild (reading)
  "Build the reading view READING again from the thread it was opened on."
  (pcase-let (((map :buffer :chain-id)
               (buffer-local-value 'scholia-view--origin reading)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when-let* ((chain (scholia-view--chain-of chain-id)))
          (let ((thread (scholia-view--thread chain)))
            (scholia-view-reading-buffer (plist-get thread :session)
                                         (plist-get thread :file)
                                         (plist-get thread :turns))))))))

(defun scholia-view--revert (&rest _)
  "Build the current reading view again, for `revert-buffer'."
  (scholia-view--rebuild (current-buffer)))

(defun scholia-view--forget-reading ()
  "Drop the reading view in this buffer from the buffer it was opened from."
  (pcase-let (((map :buffer :chain-id) scholia-view--origin))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (setq scholia-view--readings
              (assq-delete-all chain-id scholia-view--readings))))))

(defun scholia-view--slide-over-p ()
  "Return non-nil when the reading view can slide over the selected window.
That takes `cera-slide-over', which upstream cera may lack, and a
graphic frame to hold the child frame."
  (and (or (fboundp 'cera-slide-over) (require 'cera-frame nil t))
       (fboundp 'cera-slide-over)
       (display-graphic-p (selected-frame))))

(defun scholia-view--open-reading (chain)
  "Open the reading view of CHAIN's thread.
It slides over the selected window where `scholia-view--slide-over-p'
says it can, keeping the annotated line in view, and is the transcript
popup of `scholia-thread-popup-function' where it cannot, or the thread
buffer in a `display-buffer' window without a popup (AD-8)."
  (let* ((thread (scholia-view--thread chain))
         (slide (scholia-view--slide-over-p)))
    (if (and (not slide) scholia-thread-popup-function)
        (funcall scholia-thread-popup-function (plist-get thread :session)
                 (plist-get thread :file) (plist-get thread :root))
      (let ((key (scholia-view--key chain))
            (origin (current-buffer))
            (buffer (scholia-view-reading-buffer (plist-get thread :session)
                                                 (plist-get thread :file)
                                                 (plist-get thread :turns))))
        (with-current-buffer buffer
          (setq scholia-view--origin
                (list :buffer origin :chain-id key :host (if slide 'slide-over 'window)))
          (add-hook 'kill-buffer-hook #'scholia-view--forget-reading nil t))
        (setf (alist-get key scholia-view--readings) buffer)
        (if slide
            (cera-slide-over buffer (selected-window)
                             (line-number-at-pos (overlay-start (car chain)))
                             (lambda ()
                               (when (buffer-live-p buffer)
                                 (kill-buffer buffer))))
          (display-buffer buffer))))))

(defun scholia-view--close-reading (buffer)
  "Close the reading view BUFFER, killing it and the window it was given.
A slide-over closes with its buffer."
  (when (buffer-live-p buffer)
    (let ((window (get-buffer-window buffer t)))
      (if (and window
               (not (eq (plist-get (buffer-local-value 'scholia-view--origin buffer)
                                   :host)
                        'slide-over)))
          (quit-window t window)
        (kill-buffer buffer)))))

(defun scholia-view-promote ()
  "Close this reading view and open the thread's transcript popup instead.
The popup is what `scholia-thread-popup-function' opens (FR-15, AD-8)."
  (interactive)
  (unless scholia-thread-popup-function
    (user-error "No transcript popup: `scholia-thread-popup-function' is nil"))
  (pcase-let* (((map :buffer :chain-id) scholia-view--origin)
               (chain (and (buffer-live-p buffer)
                           (with-current-buffer buffer
                             (scholia-view--chain-of chain-id))))
               (thread (if chain
                           (with-current-buffer buffer (scholia-chain-thread chain))
                         (user-error "The thread is no longer in its buffer"))))
    (scholia-view--close-reading (current-buffer))
    (funcall scholia-thread-popup-function (plist-get thread :session)
             (plist-get thread :file) (plist-get thread :root))))


;;;; The thread pane

(defun scholia-view-hide-thread (file root-id)
  "Hide the pane of the thread ROOT-ID heads in every buffer visiting FILE.
The thread composer hides it while it is open, so the thread is not
drawn twice (FR-17, AD-12); `scholia-view-show-thread' undoes it."
  (pcase-dolist (`(,buffer . ,chain) (scholia-view--thread-chains file root-id))
    (with-current-buffer buffer
      (scholia-render-set-hidden (scholia-view--key chain) t))))

(defun scholia-view-show-thread (file root-id)
  "Draw the pane of the thread ROOT-ID heads in every buffer visiting FILE.
It undoes `scholia-view-hide-thread', drawing the thread as the store
holds it then (FR-17)."
  (let ((shown (scholia-view--thread-chains file root-id)))
    (pcase-dolist (`(,buffer . ,chain) shown)
      (with-current-buffer buffer
        (scholia-render-set-hidden (scholia-view--key chain) nil)))
    (scholia-reload-annotations file)
    (pcase-dolist (`(,buffer . ,chain) shown)
      (with-current-buffer buffer
        (scholia-render-chain chain)))))


;;;; Stepping between the views

(defun scholia-view--fits-p (chain)
  "Return non-nil when CHAIN's thread drawn whole fits the window body."
  (<= (scholia-render-whole-lines chain)
      (window-body-height (or (get-buffer-window) (selected-window)))))

(defun scholia-view-step ()
  "Step the thread at point one view out: glimpse, thread, reading view.
The thread is drawn in place, unelided, while its pane's line count fits
the window body; one that does not steps from the glimpse straight to
the reading view.  The reading view is a `cera-slide-over' of the thread
where child frames are available, else the transcript popup of
`scholia-thread-popup-function', else the thread buffer in a
`display-buffer' window (FR-14, FR-15, AD-7, AD-8)."
  (interactive)
  (when scholia-view--origin
    (user-error "The reading view is the furthest out"))
  (unless scholia-render-thread-views
    (user-error "This buffer draws its threads itself"))
  (let* ((chain (scholia-view--chain))
         (key (scholia-view--key chain)))
    (cond ((buffer-live-p (alist-get key scholia-view--readings))
           (user-error "The thread's reading view is open already"))
          ((and (not (scholia-render-expanded-p key))
                (scholia-view--fits-p chain))
           (scholia-render-set-expanded key t)
           (scholia-render-chain chain))
          (t (scholia-view--open-reading chain)))))

(defun scholia-view-step-back ()
  "Step the thread at point one view in, the inverse of `scholia-view-step'.
The reading view closes back to the thread in place, or to the glimpse
for a thread that does not fit, and the thread in place to the glimpse
\(FR-14, AD-7)."
  (interactive)
  (if scholia-view--origin
      (scholia-view--close-reading (current-buffer))
    (let* ((chain (scholia-view--chain))
           (key (scholia-view--key chain))
           (reading (alist-get key scholia-view--readings)))
      (cond ((buffer-live-p reading)
             (scholia-view--close-reading reading))
            ((scholia-render-expanded-p key)
             (scholia-render-set-expanded key nil)
             (scholia-render-chain chain))
            (t (user-error "The thread is drawn as its glimpse already"))))))


;;;; Replying

(defun scholia-view--reply-to-chain (chain)
  "Reply to CHAIN's thread from the current buffer.
`scholia-thread-reply-function' opens its composer; without one the
reply is read as `scholia-reply-to' reads it, at CHAIN's text."
  (if scholia-thread-reply-function
      (let ((thread (scholia-chain-thread chain)))
        (funcall scholia-thread-reply-function (plist-get thread :session)
                 (plist-get thread :file) (plist-get thread :root)))
    (save-excursion
      (goto-char (overlay-start (car chain)))
      (call-interactively #'scholia-reply-to))))

(defun scholia-view-reply ()
  "Reply to the thread at point, or to the one the reading view shows.
The thread's composer is what `scholia-thread-reply-function' opens;
without one the reply is read as `scholia-reply-to' reads it, and a
reading view is built again to show it (FR-17, AD-12)."
  (interactive)
  (if-let* ((origin scholia-view--origin))
      (let ((reading (current-buffer)))
        (with-current-buffer (plist-get origin :buffer)
          (scholia-view--reply-to-chain
           (or (scholia-view--chain-of (plist-get origin :chain-id))
               (user-error "The thread is no longer in its buffer"))))
        (unless scholia-thread-reply-function
          (scholia-view--rebuild reading)))
    (if scholia-thread-reply-function
        (scholia-view--reply-to-chain (scholia-view--chain))
      (call-interactively #'scholia-reply-to))))

(provide 'scholia-view)
;;; scholia-view.el ends here
