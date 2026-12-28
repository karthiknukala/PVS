;;; pim-frame.el --- PIM layout in the existing Emacs frame -*- lexical-binding: t; -*-

;;; Code:

(require 'pim-server)

(defvar pim--directory)
(defconst pim-frame--header "*PIM header*")
(defconst pim-frame--context "*PIM context*")
(defvar pim-frame--version nil)
(defvar pim-frame--request nil)

(defun pim-frame--window (name &optional frame)
  (when-let ((buffer (get-buffer name)))
    (get-buffer-window buffer frame)))

(defun pim-frame--remove (name)
  (when-let ((buffer (get-buffer name)))
    (dolist (window (get-buffer-window-list buffer nil t))
      (when (window-parameter window 'window-side) (delete-window window)))
    (kill-buffer buffer)))

(define-derived-mode pim-frame-mode special-mode "PIM"
  "Fixed sections of the PIM layout."
  (setq-local mode-line-format nil
              header-line-format nil
              cursor-type nil
              truncate-partial-width-windows nil
              word-wrap t)
  (buffer-face-set 'header-line))

(defun pim-frame--section (name slot lines)
  ;; Right side slots 0, 1 and 2 hold the header, PIM and Cursor context.
  ;; Don't let a user's side window limit replace the body with a section.
  (let ((window-sides-reversed nil)
        (window-sides-slots nil)
        (window-min-height 1)
        (buffer (get-buffer-create name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'pim-frame-mode) (pim-frame-mode)))
    (when-let ((window (or (get-buffer-window buffer)
                           (display-buffer-in-side-window
                            buffer `((side . right) (slot . ,slot)
                                     (window-height . ,lines))))))
      (set-window-dedicated-p window t)
      (set-window-scroll-bars window 0 nil 0 nil)
      (when (equal name pim-frame--header) (set-window-fringes window 0 0))
      (set-window-parameter window 'no-other-window t)
      (set-window-parameter window 'no-delete-other-windows t)
      (let ((delta (- lines (window-total-height window))))
        (when (and (/= delta 0) (window-resizable-p window delta nil window))
          (window-resize window delta nil window)))
      (window-preserve-size window nil t)
      window)))

(defun pim-frame--version-text (meta)
  "Show the running image's release and build date."
  (let ((version (or (plist-get meta :image-release) (plist-get meta :pvs-version)))
        (date (car (split-string (or (plist-get meta :build-date) "") " " t))))
    (string-join (delq nil (list version (and date (concat "(" date ")")))) " ")))

(defun pim-frame--logo (window compact)
  "Use the PVS startup artwork where scaled images are supported."
  (let* ((height (frame-char-height (window-frame window)))
         (file (expand-file-name "../pvslogo.gif" pim--directory))
         (image (and (display-images-p (window-frame window))
                     (file-readable-p file)
                     (ignore-errors
                       (create-image file 'gif nil :ascent 'center
                                     :height (if compact (max 1 (- height 2))
                                               (floor (* 1.5 height))))))))
    (if (and image (<= (cdr (image-size image t (window-frame window)))
                        (if compact height (* 2 height))))
        (propertize "PVS" 'display image)
      (propertize "PVS" 'face 'bold))))

(defun pim-frame--insert-title (window title)
  "Keep TITLE next to the logo even when the font rounds to discrete sizes."
  (let ((start (point)))
    (insert (propertize title 'face 'bold 'help-echo title))
    (when (display-graphic-p (window-frame window))
      (cl-loop for scale in '(0.95 0.9 0.85 0.8 0.75)
               while (>= (car (window-text-pixel-size window nil (point) t))
                         (window-body-width window t))
               do (put-text-property start (point) 'face `(:inherit bold :height ,scale))))))

(defun pim-frame--draw-header (&optional frame)
  (when-let ((window (pim-frame--window pim-frame--header frame)))
    (with-current-buffer (window-buffer window)
      (let* ((inhibit-read-only t) (deactivate-mark nil)
             (width (window-body-width window))
             (title "Prototype Verification System")
             (version (or pim-frame--version ""))
             (right (- width (string-width version) 1))
             (compact (< right (+ (string-width title) 12))))
        (setq-local truncate-lines t)
        (erase-buffer)
        ;; Keep the name beside the logo. Only the version moves down.
        (unless compact (insert " "))
        (insert (pim-frame--logo window compact) " ")
        (pim-frame--insert-title window title)
        (when compact (insert "\n"))
        (insert (propertize " " 'display `(space :align-to ,(max 0 right)))
                (propertize version 'help-echo "Running PVS image and build date"))
        (goto-char (point-min))
        (set-window-start window (point-min))
        (set-buffer-modified-p nil)))))

(defun pim-frame-connect (rpc reason)
  "Refresh the header once after discovery.  Ignore superseded replies."
  (setq pim-frame--version nil pim-frame--request nil)
  (pim-frame--draw-header)
  (when (and (not reason) (seq-contains-p pim--methods "pvs-meta-info"))
    (let ((token (list rpc)))
      (setq pim-frame--request token)
      (pim-rpc-call rpc "pvs-meta-info" []
                    (lambda (meta)
                      (when (eq token pim-frame--request)
                        (setq pim-frame--version (pim-frame--version-text meta))
                        (pim-frame--draw-header)))
                    #'ignore))))

(defun pim-frame-sync (cursor)
  "Pin the header inside PIM and reserve context space only for CURSOR."
  ;; An in-place reload can inherit the old frame-wide header.
  (when-let ((old (pim-frame--window pim-frame--header)))
    (unless (eq (window-parameter old 'window-side) 'right)
      (delete-window old)))
  (pim-frame--section pim-frame--header 0 2)
  (pim-frame--draw-header)
  (if cursor
      (pim-frame--section pim-frame--context 2 3)
    (pim-frame--remove pim-frame--context)))

(defun pim-frame-stop ()
  (setq pim-frame--request nil pim-frame--version nil)
  (pim-frame--remove pim-frame--context)
  (pim-frame--remove pim-frame--header))

(provide 'pim-frame)
;;; pim-frame.el ends here
