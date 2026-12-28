;;; pim-panel.el --- A persistent, source-aware PVS view -*- lexical-binding: t; -*-

;;; Code:

(require 'button)
(require 'pim-render)
(require 'pvs-interaction-mode)
(require 'pim-frame)
(require 'pim-tex)

(defvar pim-mode)
(defvar pim--directory)
(declare-function pim-restart "pim-mode" ())

(defcustom pim-info-delay 0.32
  "Seconds of idle time before following point or inspecting a selection."
  :type 'number :group 'pim)

(defcustom pim-info-auto-check t
  "When enabled, typecheck a saved specification on first visit and after saving."
  :type 'boolean :group 'pim)

(defcustom pim-info-window-width 0.43
  "Initial width of the right-hand pane.
Use a fraction of the frame width or an integer number of columns."
  :type '(choice (float :tag "Fraction of frame width")
                 (integer :tag "Columns"))
  :group 'pim)

(defface pim-info-title
  '((t :inherit bold :height 1.18))
  "Heading in the panel." :group 'pim)
(defface pim-info-label
  '((((background light)) :foreground "#14635e" :weight bold)
    (((background dark)) :foreground "#7dd8c2" :weight bold))
  "Labels in the panel." :group 'pim)
(defface pim-info-action
  '((((background light)) :foreground "#174da0" :background "#e8effb" :weight medium)
    (((background dark)) :foreground "#b6d6ff" :background "#263952" :weight medium))
  "Clickable commands." :group 'pim)
(defface pim-info-selected
  '((t :foreground "#ffffff" :background "#18645d" :weight bold))
  "Selected view." :group 'pim)

(defconst pim-info--name "*PIM*")
(defvar pim-info--source-window nil)
(defvar pim-info--point nil "Marker tracking the latest source position.")
(defcustom pim-info-cursor t
  "Follow point and show types for selected PVS expressions.
When off, Exploration shows a folded declaration outline."
  :type 'boolean :group 'pim
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (and (bound-and-true-p pim-mode) (fboundp 'pim-info--cursor-changed))
           (pim-info--cursor-changed))))
(defvar-local pim-info--folds nil "Per-source expansion overrides keyed by page and item.")
(defvar pim-info--timer nil)
(defvar pim-info--connection nil)
(defvar pim-info--page 'inspect)
(defvar pim-info--session nil)
(defvar pim-info--request-result nil)
(defvar pim-info--request-number 0)
(defvar pim-info--schema nil)
(defvar pim-info--context nil)
(defvar-local pim-info--tcc-cache nil)
(defvar-local pim-info--overview nil
  "Checked file's theory and formula statuses, a pending token, or an error.")

;; A reload of an old panel may find a completed proof still selected.
(when (and pim-info--session (memq (pim-session-status pim-info--session) '(proved quit)))
  (setq pim-info--session nil))

(cl-defstruct pim-info--at
  source version position line column status theory decl)

(defun pim-info--window ()
  "Return the panel window on the selected frame, if present."
  (when-let ((buf (get-buffer pim-info--name)))
    (get-buffer-window buf)))

(defun pim-info--delete-window (window)
  "Close the header and Cursor section along with the PIM body."
  (let ((ignore-window-parameters t))
    (dolist (name (list pim-frame--context pim-frame--header))
      (when-let ((section (pim-frame--window name (window-frame window))))
        (delete-window section)))
    (delete-window window)))

(defun pim-info--show ()
  "Show the panel beside the source and return its window without selecting it."
  (let ((buf (get-buffer-create pim-info--name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'pim-panel-mode) (pim-panel-mode))
      (pim-info--mode-line)
      (add-hook 'kill-buffer-hook #'pim-tex--stop-pdfs nil t))
    (let ((window (or (pim-info--window)
                      (display-buffer-in-side-window
                       buf `((side . right) (slot . 1)
                             (window-width . ,pim-info-window-width))))))
      (unless (window-live-p window)
        (user-error "Make room on the right for the PIM panel"))
      (set-window-dedicated-p window t)
      (set-window-parameter window 'no-delete-other-windows t)
      (set-window-parameter window 'delete-window #'pim-info--delete-window)
      (pim-frame-sync pim-info-cursor)
      (pim-info--render-context)
      (pim-info--render)
      window)))

(defun pim-info--source ()
  (and (markerp pim-info--point) (marker-buffer pim-info--point)))

(defun pim-info--select-source ()
  (let ((window (if (and (window-live-p pim-info--source-window)
                         (eq (window-frame pim-info--source-window) (selected-frame)))
                    pim-info--source-window
                  (get-mru-window nil nil nil t))))
    (unless (and (window-live-p window) (not (eq window (pim-info--window))))
      (user-error "No source window available"))
    (select-window window)))

(defun pim-info-return ()
  "Return focus to the source window, leaving the panel visible."
  (interactive)
  (pim-info--select-source)
  (when-let ((source (pim-info--source)))
    (switch-to-buffer source)
    (goto-char pim-info--point)))

(defun pim-info--jump (file place)
  (unless (and (stringp file) (not (file-remote-p file)) (file-readable-p file))
    (user-error "Source file is unavailable"))
  (pim-info--select-source)
  (find-file file)
  (widen)
  (goto-char (point-min))
  (forward-line (1- (aref place 0)))
  (forward-char (min (aref place 1) (- (line-end-position) (point)))))

;; A region is identified by its buffer, text generation and both endpoints.
;; Each change gets a fresh object, even after moving away and back.
(defvar pim-info--region nil "Active selection as (BUFFER TICK BEGIN END).")
(defvar pim-info--queried nil "Selection already sent to PVS.")
(defvar pim-info--type-label nil)
(defvar pim-info--hover nil "Point being inspected as (BUFFER TICK POSITION).")
(defvar pim-info--definition nil "Source declaration under point, when available.")
(defvar pim-info--pending-render nil "Redraw deferred until the panel selection ends.")

(defun pim-info--active-region ()
  (when (and pim-mode pim-info-cursor
             (or (eq (current-buffer) (pim-info--source))
                 (derived-mode-p 'pim-panel-mode 'pim-proof-mode))
             (use-region-p) (< (region-beginning) (region-end)))
    (list (current-buffer) (buffer-chars-modified-tick) (region-beginning) (region-end))))

(defun pim-info--clear-region ()
  (setq pim-info--region nil pim-info--queried nil pim-info--type-label nil
        pim-info--hover nil pim-info--definition nil)
  (pim-info--render-context))

(defun pim-info--track ()
  "Track the active file and, with Cursor on, its selection or a PIM selection."
  (when (and pim-mode (eq (current-buffer) (window-buffer (selected-window))))
    (let ((source (and buffer-file-name (string-suffix-p ".pvs" buffer-file-name)
                       (not (file-remote-p buffer-file-name)))))
      (when source
        ;; Invalidate an outstanding read when revisiting another source.
        (unless (eq (current-buffer) (pim-info--source)) (setq pim-info--overview nil pim-tex--outline nil))
        (setq pim-info--source-window (selected-window))
        (unless (markerp pim-info--point) (setq pim-info--point (make-marker)))
        (set-marker pim-info--point (point)))
      (let* ((region (pim-info--active-region))
             (changed (not (equal region pim-info--region))))
        (when changed
          (pim-info--clear-region)
          (setq pim-info--region region)
          (when (and (not region) pim-info--pending-render) (pim-info--render)))
        (when (or source changed
                  (and pim-info-cursor (derived-mode-p 'pim-panel-mode 'pim-proof-mode)))
          (pim-info--schedule))))))

(defun pim-info--coordinates (pos place)
  "Map POS in a narrowed fragment back to its PVS origin PLACE."
  (goto-char pos)
  (let ((line (line-number-at-pos)))
    (list (+ line (if place (1- (aref place 0)) 0))
          (+ (- pos (line-beginning-position))
             (if (and place (= line 1)) (aref place 1) 0)))))

(defun pim-info--region-params (beg end)
  "Map a selection to one PVS document, excluding UI text and formula labels."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char beg)
      (skip-chars-forward " \t\r\n" end)
      (setq beg (point))
      (goto-char end)
      (skip-chars-backward " \t\r\n" beg)
      (setq end (point))
      (when (< beg end)
        (let* ((source (eq (current-buffer) (pim-info--source)))
               (origin (if source (list "source" buffer-file-name)
                         (get-text-property beg 'pim-expression)))
               (inhibit-field-text-motion t))
          (when (and origin
                     (or source (not (text-property-not-all beg end 'pim-expression origin))))
            (unless source
              (narrow-to-region (or (previous-single-property-change
                                     (1+ beg) 'pim-expression) (point-min))
                                (point-max)))
            (let ((place (nth 2 origin)))
              (vconcat (list (car origin) (cadr origin)
                             (vconcat (pim-info--coordinates beg place)
                                      (pim-info--coordinates end place)))
                       (nthcdr 3 origin)))))))))

(defun pim-info--render-context ()
  "Update only the bottom section, preserving the mark and any Rule? draft."
  (when-let ((window (and pim-mode pim-info-cursor
                          (pim-frame--window pim-frame--context))))
    (with-current-buffer (window-buffer window)
      (let ((inhibit-read-only t) (deactivate-mark nil)
            (def pim-info--definition))
        (erase-buffer)
        (insert " ")
        (cond
         (pim-info--type-label (insert pim-info--type-label))
         ((and (plist-get def :declname) (plist-get def :filename) (plist-get def :place))
          (let ((path (plist-get def :filename)) (span (plist-get def :place)))
            (insert-text-button
             (format "↗ %s.%s" (plist-get def :theoryid) (plist-get def :declname))
             'follow-link t 'help-echo (or (plist-get def :decl-ppstring) "Go to definition")
             'action (lambda (_) (pim-info--jump path span)))
            (insert "\n " (propertize (pim-info--location path (aref span 0) (aref span 1))
                                      'face 'shadow))))
         (t (insert (propertize "Cursor" 'face 'pim-info-label)
                    (propertize "\n Point at a name or select text." 'face 'shadow))))
        (goto-char (point-min))
        (set-window-point window (point-min))
        (set-window-start window (point-min) t)
        (set-buffer-modified-p nil)))))

(defun pim-info--region-valid-p (region)
  (and (eq region pim-info--region) (buffer-live-p (car region))
       (with-current-buffer (car region) (equal region (pim-info--active-region)))))

(defun pim-info--checked-source-p (source)
  (and (buffer-live-p source) (eq source (pim-info--source))
       (with-current-buffer source
         (and (not (buffer-modified-p)) (verify-visited-file-modtime source)
              (equal pim--checked (pim--source-version))))))

(defun pim-info--query-region ()
  "Inspect the actual checked subterm, without evaluating selected text."
  (when-let* ((region pim-info--region)
              ((not (eq region pim-info--queried)))
              ((pim-info--region-valid-p region))
              ((seq-contains-p pim--methods "expression-type"))
              (params (with-current-buffer (car region)
                        (pim-info--region-params (nth 2 region) (nth 3 region)))))
    ;; Proof views have their own identities, independent of the visited file.
    (let* ((source (pim-info--source))
           (proof (member (aref params 0) '("sequent" "hidden")))
           (finish
            (lambda (data &optional error-text)
              (when (and (pim-info--region-valid-p region)
                         (or proof (pim-info--checked-source-p source)))
                (setq pim-info--type-label
                      (if-let ((type (plist-get data :type)))
                          (propertize (concat (propertize "Type  " 'face 'pim-info-label)
                                              (pim-render-pvs type))
                                      'help-echo (plist-get data :expression))
                        (propertize "No type for this selection" 'face 'shadow
                                    'help-echo error-text)))
                (pim-info--render-context)))))
      (when (or proof (pim-info--checked-source-p source))
        (setq pim-info--queried region)
        (pim-rpc-call (pim--control) "expression-type" params finish
                      (lambda (why) (funcall finish nil why)))))))

(defun pim-info--schedule ()
  (when (timerp pim-info--timer) (cancel-timer pim-info--timer))
  (setq pim-info--timer (run-with-idle-timer pim-info-delay nil #'pim-info--update)))

(defun pim-info--status-page-p ()
  (and (eq pim-info--page 'proof) (not pim-info--session)))

(defun pim-info--current-theory (&optional theories)
  "Locate point in THEORIES or the proof overview, including empty theories."
  (unless theories (setq theories pim-info--overview))
  (when (vectorp theories)
    (let ((line (line-number-at-pos))
          (column (save-excursion (skip-chars-forward " \t") (- (point) (line-beginning-position))))
          best)
      (seq-doseq (theory theories)
        (when-let ((span (plist-get theory :place)))
          (when (or (< (aref span 0) line)
                    (and (= (aref span 0) line) (<= (aref span 1) column)))
            (setq best theory))))
      (plist-get (or best (seq-first theories)) :id))))

(defun pim-info--read-index (slot method)
  "Cache one METHOD snapshot in the source buffer's SLOT for this typecheck."
  (when (and (not (symbol-value slot)) (seq-contains-p pim--methods method))
    (let* ((source (current-buffer)) (version pim--checked) (token (list 'loading))
           (finish
            (lambda (result)
              (when (pim-info--checked-source-p source)
                (with-current-buffer source
                  (when (and (eq token (symbol-value slot)) (equal version pim--checked))
                    (set slot result)
                    (when (if (eq slot 'pim-info--overview) (pim-info--status-page-p)
                            (eq pim-info--page 'presentation))
                      (pim-info--update t))))))))
      (set slot token)
      (pim-rpc-call (pim--control) method (vector buffer-file-name) finish finish))))

(defun pim-info--read-overview (at)
  (pim-info--read-index 'pim-info--overview "proof-overview")
  (when (vectorp pim-info--overview)
    (setf (pim-info--at-theory at) (pim-info--current-theory))))

(defun pim-info--same-location-p (old)
  (cond ((= (point) (pim-info--at-position old)) t)
        ((pim-info--following-p) nil)
        ((eq pim-info--page 'presentation)
         (and (not pim-info-cursor)
              (or (not (vectorp pim-tex--outline))
                  (equal (pim-info--at-theory old)
                         (pim-info--current-theory pim-tex--outline)))))
        ((pim-info--status-page-p)
         (equal (pim-info--at-theory old) (pim-info--current-theory)))
        (t t)))


(defun pim-info--changed ()
  (setq pim-info--tcc-cache nil pim-info--overview nil pim-tex--outline nil)
  (when (eq (current-buffer) (pim-info--source))
    (pim-info--clear-region)
    (setq pim-info--context nil)
    (pim-info--schedule)))

(defun pim-info--killed ()
  (when (memq (current-buffer) (list (car pim-info--region) (pim-info--source)))
    (pim-info--clear-region))
  (cond ((eq (current-buffer) (pim-info--source))
         (setq pim-info--context nil)
         (set-marker pim-info--point nil)
         (pim-info--render))
        ((and pim-info--session
              (eq (current-buffer) (pim-session-buffer pim-info--session)))
         (setq pim-info--session nil)
         (pim-info--update t)
         (pim-info--render))))

(defun pim-info-toggle-cursor ()
  "Toggle point tracking, selection types and the Exploration outline."
  (interactive)
  (setq pim-info-cursor (not pim-info-cursor))
  (pim-info--cursor-changed))

(defun pim-info--cursor-changed ()
  (pim-info--clear-region)
  (when (pim-info--window)
    (pim-frame-sync pim-info-cursor)
    (pim-info--render-context))
  (unless pim-info-cursor (pim-info--reset-folds 'inspect))
  (when (window-live-p pim-info--source-window)
    (with-selected-window pim-info--source-window (pim-info--track)))
  (setq pim-info--context nil)
  (pim-info--update t)
  (pim-info--render t))

(defun pim-info--following-p ()
  (and pim-info-cursor (eq pim-info--page 'inspect)))

(defun pim-info--theory-at (theories line)
  ;; Typecheck provides declaration places but no range for a whole theory.
  (let ((best (and (> (length theories) 0) (seq-elt theories 0))) (last-line 0))
    (seq-doseq (theory theories)
      (seq-doseq (decl (plist-get theory :decls))
        (when-let ((place (plist-get decl :place)))
          (when (<= last-line (aref place 0) line)
            (setq last-line (aref place 0) best theory)))))
    best))

(defun pim-info--point-key ()
  "Follow a rendered expression, otherwise retain the last source point."
  (when (and pim-mode pim-info-cursor (not pim-info--region))
    (let* ((window (selected-window))
           (buffer (window-buffer window))
           (pos (window-point window)))
      (cond
       ((with-current-buffer buffer
          (and (derived-mode-p 'pim-panel-mode 'pim-proof-mode)
               (get-text-property pos 'pim-expression)))
        (list buffer (buffer-chars-modified-tick buffer) pos))
       ((pim-info--source)
        (list (pim-info--source) (buffer-chars-modified-tick (pim-info--source))
              (marker-position pim-info--point)))))))

(defun pim-info--query-point ()
  "Look up a name independently of the selected tab or current theory."
  (let ((key (pim-info--point-key)))
    (unless (equal key pim-info--hover)
      (setq pim-info--hover key pim-info--definition nil)
      (pim-info--render-context)
      (when-let* ((buffer (car key))
                  (pos (nth 2 key))
                  (params
                   (with-current-buffer buffer
                     (save-excursion
                       (goto-char pos)
                       (when (and (looking-at-p "[[:alnum:]_?+*/=<>-]")
                                  (or (not (eq buffer (pim-info--source)))
                                      (not (nth 4 (syntax-ppss)))))
                         (pim-info--region-params pos (1+ pos)))))))
        (let* ((source (pim-info--source))
               (proof (member (aref params 0) '("sequent" "hidden")))
               (file (equal (aref params 0) "source"))
               (method (if file "show-declaration" "expression-type")))
          (when (and (seq-contains-p pim--methods method)
                     (or proof (pim-info--checked-source-p source)))
            (pim-rpc-call
             (pim--control) method
             (if file (vector (aref params 1) (seq-subseq (aref params 2) 0 2)) params)
             (lambda (result)
               (when (and (eq key pim-info--hover) (equal key (pim-info--point-key))
                          (or proof (pim-info--checked-source-p source)))
                 (setq pim-info--definition (if file result (plist-get result :definition)))
                 (pim-info--render-context)))
             ;; Punctuation and local binders need not have a source declaration.
             #'ignore)))))))

(defun pim-info--get-tccs (theory)
  "Request obligations just once per theory and source version.
Results are independent of point. Discard replies from an earlier check."
  (unless (assoc theory pim-info--tcc-cache)
    (let ((source (current-buffer)) (version pim--checked)
          (cell (cons theory 'loading)))
      (push cell pim-info--tcc-cache)
      (let ((finish
             (lambda (items)
               (when (buffer-live-p source)
                 (with-current-buffer source
                   (when (and (eq cell (assoc theory pim-info--tcc-cache))
                              (equal version (pim--source-version)))
                     (setcdr cell items)
                     (when (and (eq source (pim-info--source))
                                (memq pim-info--page '(inspect proof)))
                       (pim-info--render))))))))
        (pim-rpc-call (pim--control) "show-tccs"
                      (vector (concat buffer-file-name "#" theory))
                      finish finish)))))

(defun pim-info--outline-tccs ()
  ;; Generated TCCs have no source span. Fetch their bodies by theory
  ;; whenever the file outline is shown, independently of point.
  (seq-doseq (theory pim--theories)
    (when (seq-some (lambda (d) (and (equal (plist-get d :kind) "formula")
                                    (not (plist-get d :place))))
                    (plist-get theory :decls))
      (pim-info--get-tccs (plist-get theory :id)))))

(defun pim-info--declaration-at (theory line column)
  "Find the source declaration containing LINE and COLUMN in THEORY."
  (seq-find
   (lambda (decl)
     (when-let ((place (plist-get decl :place)))
       (and (<= (aref place 0) line (aref place 2))
            (or (> line (aref place 0)) (>= column (aref place 1)))
            (or (< line (aref place 2)) (<= column (aref place 3))))))
   (plist-get theory :decls)))

(defun pim-info--inspect (at)
  (let* ((line (pim-info--at-line at))
         (column (pim-info--at-column at))
         (theory (pim-info--theory-at pim--theories line))
         ;; Indentation at the start of a declaration belongs to that line.
         (indent (save-excursion (back-to-indentation) (- (point) (line-beginning-position))))
         (decl (pim-info--declaration-at theory line (max column indent))))
    (setf (pim-info--at-theory at) (plist-get theory :id)
          (pim-info--at-decl at) decl)
    (when decl (pim-info--get-tccs (plist-get theory :id)))))

(defun pim-info--live-proof-p ()
  (seq-some (lambda (session)
              (and (pim-session-live-p session)
                   (string-prefix-p (concat buffer-file-name "#")
                                    (pim-session-reference session))))
            pim-sessions))

(defun pim-info--update (&optional force)
  (pim-info--update-source force)
  (if pim-info--region (pim-info--query-region) (pim-info--query-point)))

(defun pim-info--update-source (&optional force)
  "Refresh source context, ignoring obsolete typechecks and late replies."
  (when (and pim-mode (pim-info--source))
    (with-current-buffer (pim-info--source)
      (save-restriction
        (widen)
        (save-excursion
          (goto-char pim-info--point)
          (let ((version (pim--source-version))
                (old pim-info--context))
            (unless (and (not force) old
                         (equal version (pim-info--at-version old))
                         (eq (current-buffer) (pim-info--at-source old))
                         (pim-info--same-location-p old))
              (let ((at (make-pim-info--at
                         :source (current-buffer) :version version :position (point)
                         :line (line-number-at-pos) :column (- (point) (line-beginning-position)))))
                (setq pim-info--context at)
                (setf (pim-info--at-status at)
                      (cond
                       ((not pim--methods) "Waiting for PVS…")
                       ((buffer-modified-p) "Unsaved changes. Save to refresh.")
                       ((not (and buffer-file-name (file-readable-p buffer-file-name)
                                  (verify-visited-file-modtime (current-buffer))))
                        "Source unavailable or changed on disk. Revert to refresh.")
                       (pim--checking "Typechecking…")
                       ((equal version pim--checked)
                        (cond ((pim-info--following-p) (pim-info--inspect at))
                              ((eq pim-info--page 'presentation)
                               (pim-info--read-index 'pim-tex--outline "source-outline")
                               (when (vectorp pim-tex--outline)
                                 (setf (pim-info--at-theory at)
                                       (pim-info--current-theory pim-tex--outline))))
                              ((pim-info--status-page-p)
                               (pim-info--read-overview at)
                               (unless pim-info--overview (pim-info--outline-tccs)))
                              ((eq pim-info--page 'inspect) (pim-info--outline-tccs)))
                        nil)
                       ((equal version (car pim--check-error)) (cdr pim--check-error))
                       ((not pim-info-auto-check) "Typecheck to inspect this source.")
                       ((pim-info--live-proof-p)
                        "Finish proofs of this file before rechecking edits.")
                       (t (pim-typecheck) "Typechecking…")))
                (pim-info--render
                 (and (pim-info--status-page-p) (pim-info--at-theory at)
                      (not (equal (pim-info--at-theory at)
                                  (and old (pim-info--at-theory old))))))))))))))

(defun pim-info--checked ()
  (setq pim-info--tcc-cache nil pim-info--overview nil pim-tex--outline nil)
  (when (eq (current-buffer) (pim-info--source))
    (setq pim-info--hover nil)
    (pim-info--update t)))

(defun pim-info-typecheck ()
  "Check the saved source shown in this view."
  (interactive)
  (unless (pim-info--source) (user-error "Visit a PVS source file first"))
  (with-current-buffer (pim-info--source)
    (when (pim-info--live-proof-p)
      (user-error "Finish proofs of this file before rechecking"))
    (pim-typecheck))
  (pim-info--update t)
  (unless (eq pim-info--page 'presentation) (pim-info-page 'inspect)))

(defun pim-info--begin (name &optional source)
  (unless (and (pim-info--source) (or (not source) (eq source (pim-info--source))))
    (user-error "Source changed. Select a formula in the current file"))
  (with-current-buffer (pim-info--source)
    (unless (equal pim--checked (pim--source-version))
      (user-error "Recheck the source before opening a proof"))
    (let ((pim-proof-display-function #'ignore))
      (setq pim-info--session
            (pim-proof-open (pim--control) (concat (pim--saved-source) "#" name)))))
  (pim-info-page 'proof))

(defun pim-info-prove (&optional choose)
  "Prove at the last source point, or CHOOSE from the typechecked file."
  (interactive "P")
  (unless (pim-info--source) (user-error "Visit a PVS source file first"))
  (with-current-buffer (pim-info--source)
    (pim--saved-source)
    (unless (equal pim--checked (pim--source-version))
      (user-error "Typecheck the source first"))
    (unless pim--formulas (user-error "No provable formulas"))
    (save-excursion
      (goto-char pim-info--point)
      (let ((name (pim--formula-at (line-number-at-pos nil t)
                                   (- (point) (line-beginning-position)))))
        (pim-info--begin
         (if (and name (not choose) (pim-info--following-p)) name
           (completing-read "Theory#formula: " pim--formulas nil t nil nil name)))))))

(defun pim-info-status ()
  "Show current theory status without ending any running proof."
  (interactive)
  (setq pim-info--session nil)
  (pim-info-page 'proof))

(defun pim-info--session-finished (session)
  (let ((selected (eq session pim-info--session)))
    (when selected (setq pim-info--session nil))
    (when-let ((source (pim-info--source)))
      (with-current-buffer source
        ;; PVS may have updated dependencies as well as this formula.
        (when (and buffer-file-name
                   (string-prefix-p (concat buffer-file-name "#") (pim-session-reference session)))
          (setq pim-info--tcc-cache nil pim-info--overview nil pim-tex--outline nil))))
    (if (and selected (eq pim-info--page 'proof))
        (progn
          (pim-info--reset-folds 'proof)
          (pim-info-status))
      (pim-info--update t))))

(defun pim-info--session-update (session)
  (when (and (eq session pim-info--session) (eq pim-info--page 'proof))
    (pim-info--render)))

(defun pim-info--show-attempt (session &optional script)
  "Revisit SESSION, optionally opening its partial or completed SCRIPT."
  (unless (and session (buffer-live-p (pim-session-buffer session)))
    (user-error "No matching proof attempt"))
  (setq pim-info--session session)
  (when script
    (with-current-buffer (pim-session-buffer session)
      (unless (eq pim-proof--view 'script) (pim-proof-toggle-script))))
  (pim-info-page 'proof))

(defun pim-info-switch-proof ()
  "Choose a local session or return to the current theory's status."
  (interactive)
  (let ((choices (cl-loop for s in pim-sessions
                          for name = (buffer-name (pim-session-buffer s))
                          when name collect (cons name s))))
    (unless choices (user-error "No PIM proof buffers"))
    (when (pim-info--source)
      (setq choices (append choices '(("Theory status" . nil)))))
    (if-let ((session (cdr (assoc (completing-read "Proof: " choices nil t) choices))))
        (pim-info--show-attempt session)
      (pim-info-status))))


(defun pim-info--proof-action (command &optional rule)
  (unless (and pim-info--session (buffer-live-p (pim-session-buffer pim-info--session)))
    (user-error "Open a proof first"))
  (with-current-buffer (pim-session-buffer pim-info--session)
    (if rule (pim-proof-command rule) (call-interactively command))))


;; Prefer discovery over the local schema for the list of callable methods.
(defun pim-info--spec (method)
  (unless pim-info--schema
    (let ((path (expand-file-name "json/schema/pvs-jsonrpc.schema.json" pim--directory)))
      (when (file-readable-p path)
        (setq pim-info--schema
              (with-temp-buffer
                (insert-file-contents path)
                (gethash "$defs" (json-parse-buffer)))))))
  (and pim-info--schema (gethash method pim-info--schema)))

(defun pim-info--signature (method)
  (when-let* ((spec (pim-info--spec method))
              (params (gethash "params" (gethash "properties" spec))))
    (let ((index 0))
      (mapconcat
       (lambda (item)
         (format (if (> (cl-incf index) (gethash "minItems" params 0)) "[%s]" "%s")
                 (gethash "title" item "arg")))
       (gethash "prefixItems" params) ", "))))

(defun pim-info--params (method input)
  (let* ((spec (pim-info--spec method))
         (params (and spec (gethash "params" (gethash "properties" spec))))
         (args (condition-case nil (json-parse-string input)
                 ((json-parse-error json-end-of-file) (user-error "Invalid JSON array")))))
    (unless (vectorp args) (user-error "Enter a JSON array of positional arguments"))
    (when (and params (not (<= (gethash "minItems" params 0) (length args)
                               (gethash "maxItems" params most-positive-fixnum))))
      (user-error "Expected %s(%s)" method (pim-info--signature method)))
    args))

(defun pim-info--result (method body)
  (setq pim-info--request-result (concat method "\n\n" body))
  (when (eq pim-info--page 'settings) (pim-info--render t)))

(defun pim-info-request (method)
  "Call a discovered PVS METHOD with positional JSON arguments."
  (interactive
   (progn (pim--control)
          (list (completing-read "PVS method: " (append pim--methods nil) nil t))))
  (let* ((rpc (pim--control))
         (spec (pim-info--spec method))
         (signature (pim-info--signature method)))
    (when (and spec (eq t (gethash "deprecated" spec)))
      (user-error "%s is marked deprecated in the schema" method))
    (pim-info--result
     method (if (not spec) "No local documentation for this server method."
              (concat (gethash "description" spec) "\n\n"
                      (mapconcat
                       (lambda (param)
                         (concat (gethash "title" param) "  ·  " (gethash "description" param)))
                       (gethash "prefixItems" (gethash "params" (gethash "properties" spec)))
                       "\n"))))
    (pim-info-page 'settings)
    (let ((params (pim-info--params
                   method (read-string (format "%s(%s) JSON: " method (or signature "…"))
                                       (cons "[]" 2))))
          (number (cl-incf pim-info--request-number)))
      (pim-info--result method "Waiting for PVS…")
      (pim-rpc-call
       rpc method params
       (lambda (value)
         (when (= number pim-info--request-number)
           (pim-info--result
            method (with-temp-buffer
                     (insert (json-serialize value))
                     (json-pretty-print-buffer)
                     (buffer-string)))))
       (lambda (why)
         (when (= number pim-info--request-number)
           (pim-info--result method (propertize why 'face 'error))))
       'json))))

(defconst pim-info--pages
  '((inspect . "Exploration") (proof . "Development")
    (presentation . "Presentation") (generalization . "Generalization")
    (settings . "Settings")))

;; Keep an open diagnostics page accessible across `pim-reload'.
(when (memq pim-info--page '(messages requests)) (setq pim-info--page 'settings))

(defconst pim-info--actions
  '(("Split" "s" nil "(split)")
    ("Grind" "g" nil "(grind)") ("Undo" "u" nil "(undo)")
    ("Hidden" "h" pim-proof-toggle-hidden) ("Commands" "l" pim-proof-toggle-transcript)
    ("Script" "C-c C-p" pim-proof-toggle-script)
    ("Interrupt" "C-c C-c" pim-proof-interrupt) ("End" "C-c C-q" pim-proof-quit)))

(defun pim-info--action (label)
  (unless (eq pim-info--page 'proof) (user-error "Select Development first"))
  (if (and (equal label "Script") (not pim-info--session))
      (pim-info--show-attempt (pim-info--recent-attempt) t)
    (apply #'pim-info--proof-action (cddr (assoc label pim-info--actions)))))

(defun pim-info--button (label action &optional selected)
  ;; Wrap between controls when the pane is narrow.
  (when-let ((window (and (not (bolp)) (pim-info--window))))
    (when (> (+ (current-column) (string-width label) 3) (window-body-width window))
      (insert "\n")))
  (insert-text-button (concat " " label " ")
                      'follow-link t
                      'action (lambda (_)
                                (if (commandp action) (call-interactively action)
                                  (funcall action)))
                      'face (if selected 'pim-info-selected 'pim-info-action))
  (insert " "))

(defun pim-info--heading (text)
  (insert "\n" (propertize text 'face 'pim-info-label) "\n"))

(defun pim-info--insert-diagnostic (text)
  (insert (propertize text 'face 'error) "\n")
  (when (string-match "\\`\\(.+\\):\\([0-9]+\\):\\([0-9]+\\) — " text)
    (let ((file (match-string 1 text))
          (location (vector (string-to-number (match-string 2 text))
                            (string-to-number (match-string 3 text)))))
      (pim-info--button "Go to error" (lambda () (pim-info--jump file location))))))


(defun pim-info--short-title (title room)
  "Fit a collapsed identifier in ROOM columns, retaining a distinctive suffix."
  (if (or (not room) (< room 7) (<= (string-width title) room)) title
    (let ((tail (min 8 (/ room 2))))
      (concat (truncate-string-to-width title (- room tail 1)) "…"
              (truncate-string-to-width title (string-width title)
                                        (- (string-width title) tail))))))

;; Each source keeps its own open sections for each page. Store overrides
;; only, so a newly encountered declaration always starts collapsed.
(defun pim-info--fold (key title open &optional detail)
  "Insert a disclosure button. Return non-nil to render its body."
  (let* ((owner (or (pim-info--source) (current-buffer)))
         (id (cons pim-info--page key))
         (cell (with-current-buffer owner (assoc id pim-info--folds)))
         (expanded (if cell (cdr cell) open))
         (window (and detail (pim-info--status-page-p) (pim-info--window)))
         (indent (if (eq (car-safe key) 'decl) 2 0))
         ;; Reserve the triangle, two spaces and one column before wrapping.
         (room (and window (- (min 58 (window-body-width window))
                              indent (string-width detail) 5)))
         (short (pim-info--short-title title
                                       (and (not expanded) (memq (car-safe key) '(decl other))
                                            room))))
    (unless (bolp) (insert "\n"))
    (insert-text-button
     (concat (if expanded "▾ " "▸ ")
             (if (eq title short) title (propertize title 'display short)))
     'line-prefix (pcase (car-safe key) ('decl "  ") ('origin "    ") (_ ""))
     'face 'pim-info-label 'follow-link t 'pim-fold id
     'help-echo (cond (expanded "Collapse") ((eq title short) "Expand") (t title))
     'action (lambda (_button)
               (when (buffer-live-p owner)
                 (with-current-buffer owner
                   (setf (alist-get id pim-info--folds nil nil #'equal) (not expanded)))
                 (pim-info--render))))
    (when detail
      (insert (make-string (if room (max 2 (+ 2 (- room (string-width short)))) 2) ?\s)
              detail))
    (insert "\n")
    expanded))

(defun pim-info--reset-folds (page)
  (when-let ((source (pim-info--source)))
    (with-current-buffer source
      (setq pim-info--folds
            (seq-remove (lambda (entry) (eq (caar entry) page)) pim-info--folds)))))

(defun pim-info-fold-file ()
  "Collapse expanded file entries and show the theory headings."
  (interactive)
  (unless (memq pim-info--page '(inspect proof))
    (user-error "Select Exploration or Development to fold declarations"))
  (when (pim-info--following-p) (pim-info-toggle-cursor))
  (pim-info--reset-folds pim-info--page)
  (pim-info--render t))

(defun pim-info-toggle-fold ()
  "Toggle the section on or above this line."
  (interactive)
  (let ((button (button-at (line-beginning-position))))
    (unless (and button (button-get button 'pim-fold))
      (let ((end (previous-single-property-change (point) 'pim-fold)))
        (setq button (and end (> end (point-min)) (button-at (1- end))))))
    (unless (and button (button-get button 'pim-fold))
      (user-error "Move to a section first"))
    (goto-char (button-start button))
    (button-activate button)))

(defun pim-info--source-text (source place)
  "Read the half-open PVS span PLACE without modifying SOURCE."
  (when (and place (buffer-live-p source))
    (with-current-buffer source
      (save-restriction
        (widen)
        (save-excursion
          (goto-char (point-min))
          (forward-line (1- (aref place 0)))
          (let ((start (+ (point) (aref place 1))))
            (forward-line (- (aref place 2) (aref place 0)))
            (let ((end (min (line-end-position) (+ (point) (aref place 3)))))
              (when (< start end) (buffer-substring-no-properties start end)))))))))

(defun pim-info--status-label (decl tcc)
  (cond
   ((and tcc (equal (plist-get tcc :proved) "true")) (propertize "proved" 'face 'success))
   ((and (not tcc) (plist-get decl :proved?)) (propertize "proved" 'face 'success))
   ((or tcc (plist-get decl :provable))
    (propertize (if (plist-get decl :has-proofscript?) "unfinished" "open") 'face 'warning))
   ((equal (plist-get decl :kind) "formula") (propertize "read-only" 'face 'shadow))
   (t (propertize (or (plist-get decl :kind) "") 'face 'shadow))))

(defun pim-info--obligation (theory id)
  "Read a TCC body only when its row is expanded in Development."
  (with-current-buffer (pim-info--source)
    (pim-info--get-tccs theory)
    (let ((items (cdr (assoc theory pim-info--tcc-cache))))
      (cond ((eq items 'loading) "Loading obligation…")
            ((stringp items) items)
            (t (or (seq-find (lambda (item) (equal (plist-get item :id) id)) items)
                   "No obligation text available."))))))

(defun pim-info--origin-place (theory origin)
  "Resolve ORIGIN in the source index, including overloaded declarations."
  (when-let* ((index (buffer-local-value 'pim--theories (pim-info--source)))
              (th (seq-find (lambda (entry) (equal theory (plist-get entry :id))) index)))
    (plist-get (seq-find (lambda (decl) (equal origin (pim-info--origin-id th decl)))
                         (plist-get th :decls))
               :place)))

(defun pim-info--insert-entry (theory decl &optional tcc open detail attempt)
  "Show one declaration or TCC. Qualify actions with its own theory."
  (let* ((source (pim-info--source))
         (file (buffer-file-name source))
         (th (plist-get theory :id))
         (id (or (plist-get tcc :id) (plist-get decl :id) (plist-get decl :importing)))
         (name (concat th "#" id))
         (place (plist-get decl :place)))
    (when (pim-info--fold (list 'decl name place) id open
                          (or detail (pim-info--status-label decl tcc)))
      (when (equal (plist-get decl :kind) "tcc")
        (setq tcc (pim-info--obligation th id)))
      (cond
       ((stringp tcc) (insert (propertize tcc 'face 'shadow) "\n"))
       (tcc
        (let ((origin (plist-get tcc :from-decl)))
          (when (and origin (not open))
            (setq place (pim-info--origin-place th origin)))
          (pim-render-block (plist-get tcc :definition)
                            (list "tcc" (concat file "#" name)))
          (when (and origin (pim-info--fold (list 'origin name)
                                            (if open "Details" (concat "From " origin)) nil))
            (seq-doseq (line (plist-get tcc :comment))
              (insert (propertize (concat (string-trim line) "\n")
                                  'face 'font-lock-comment-face))))))
       (t
        (let ((text (pim-info--source-text source place)))
          (pim-render-block (or text (plist-get decl :type) (plist-get decl :importing))
                            (when text (list "source" file place))))))
      (when (and (eq pim-info--page 'proof)
                 (or tcc (plist-get decl :provable)
                     (and (plist-get decl :status)
                          (not (equal (plist-get decl :status) "read-only")))))
        (if (pim-session-live-p attempt)
            (pim-info--button "Resume" (lambda () (pim-info--show-attempt attempt)))
          (pim-info--button "Prove" (lambda () (pim-info--begin name source)))
          (when attempt
            (pim-info--button "Script" (lambda () (pim-info--show-attempt attempt t))))))
      (when (and place (not open))
        (pim-info--button "Source" (lambda () (pim-info--jump file place))))
      (unless (bolp) (insert "\n"))
      (insert "\n"))))

(defun pim-info--origin-id (theory decl)
  "Match the origin name returned by show-tccs for DECL in THEORY.
PVS numbers overloaded declarations from one, user declarations first."
  (let ((id (plist-get decl :id)))
    (cond
     ((plist-get decl :importing) (concat "IMP_" (plist-get decl :importing)))
     (id
      (let ((matches (seq-filter (lambda (d) (equal (plist-get d :id) id))
                                 (plist-get theory :decls))))
        (if (= (length matches) 1) id
          (let* ((explicit (seq-remove (lambda (d) (plist-get d :generated-by)) matches))
                 (index (cl-position decl explicit :test #'equal)))
            (when index (format "%s_%d" id (1+ index))))))))))

(defun pim-info--insert-tccs (theory current)
  "Show only the obligations generated by CURRENT, preserving the file cache."
  (when-let* ((id (plist-get theory :id))
              (origin (and current (pim-info--origin-id theory current)))
              (items (cdr (assoc id (buffer-local-value 'pim-info--tcc-cache
                                                         (pim-info--source))))))
    (cond
     ((eq items 'loading) (pim-info--heading "Loading obligations…"))
     ((stringp items) (pim-info--insert-diagnostic items))
     (t
      (let ((matches (seq-filter (lambda (item) (equal origin (plist-get item :from-decl)))
                                 items)))
        (when (and matches
                   (pim-info--fold (list 'obligations id origin)
                                   (format "TCCs · %d" (length matches)) t))
          (dolist (item matches)
            (pim-info--insert-entry theory nil item t))))))))


(defun pim-info--insert-outline (formulas-only)
  "List all theories in this file. Include every formula, even axioms."
  (let* ((source (pim-info--source))
         (theories (buffer-local-value 'pim--theories source))
         (cache (buffer-local-value 'pim-info--tcc-cache source)))
    (seq-doseq (theory theories)
      (let* ((id (plist-get theory :id))
             (items (cdr (assoc id cache)))
             (decls (plist-get theory :decls))
             (entries (if formulas-only
                          (seq-filter (lambda (d) (equal (plist-get d :kind) "formula")) decls)
                        decls)))
        (when (pim-info--fold (list 'theory id) (format "%s · %d" id (length entries)) t)
          (cond ((stringp items) (pim-info--insert-diagnostic items))
                ((eq items 'loading) (insert "  Loading obligations…\n")))
          (if (zerop (length entries))
              (insert (if formulas-only "  No formulas\n" "  No declarations\n"))
            (seq-doseq (decl entries)
              (let ((tcc (and (vectorp items) (not (plist-get decl :place))
                              (seq-find (lambda (item) (equal (plist-get item :id)
                                                              (plist-get decl :id))) items))))
                (pim-info--insert-entry theory decl tcc)))))
        (insert "\n")))))

(defun pim-info--proved-p (row)
  (member (plist-get row :status) '("proved-complete" "proved-incomplete")))

(defun pim-info--incomplete-p (rows)
  (seq-some (lambda (row) (equal (plist-get row :status) "proved-incomplete")) rows))

(defun pim-info--proof-ratio (rows)
  (let ((done (seq-count #'pim-info--proved-p rows)) (total (length rows))
        (incomplete (pim-info--incomplete-p rows)))
    (propertize (format "%d/%d proved%s" done total (if incomplete "*" ""))
                'face (cond (incomplete 'warning) ((= done total) 'success) (t 'shadow))
                'help-echo (when incomplete "Incomplete proof chain"))))

(defun pim-info--proof-label (row attempt)
  (pcase (plist-get row :status)
    ((guard (pim-session-live-p attempt)) (propertize "▶ active" 'face 'pim-info-label))
    ("proved-complete" (propertize "✓ proved" 'face 'success))
    ("proved-incomplete" (propertize "◐ proved*" 'face 'warning))
    ("unchecked" (propertize "? unchecked" 'face 'warning))
    ("unfinished" (propertize "◑ unfinished" 'face 'warning))
    ("read-only" (propertize (plist-get row :kind) 'face 'shadow))
    ("untried" (propertize "○ untried" 'face 'shadow))))

(defun pim-info--attempt (name)
  "Return a live attempt for qualified NAME, or its most recent retained proof."
  (let ((ref (concat (buffer-file-name (pim-info--source)) "#" name)) latest)
    (catch 'active
      (dolist (session pim-sessions)
        (when (and (equal ref (pim-session-reference session))
                   (buffer-live-p (pim-session-buffer session)))
          (cond ((pim-session-live-p session) (throw 'active session))
                ((and (not latest) (memq (pim-session-status session) '(proved quit)))
                 (setq latest session)))))
      latest)))

(defun pim-info--insert-status-group (theory title rows &optional read-only)
  (let ((id (plist-get theory :id)))
    (when (and rows
               (pim-info--fold (list 'status id title) title (not read-only)
                               (if read-only (number-to-string (length rows))
                                 (pim-info--proof-ratio rows))))
      (dolist (row rows)
        (let* ((name (plist-get row :id))
               (attempt (pim-info--attempt (concat id "#" name))))
          (pim-info--insert-entry theory row nil nil
                                  (pim-info--proof-label row attempt) attempt))))
    (when rows (insert "\n"))))

(defun pim-info--insert-theory-status (theory)
  (let (formulas tccs assumptions)
    (seq-doseq (row (plist-get theory :formulas))
      (cond ((equal (plist-get row :status) "read-only") (push row assumptions))
            ((equal (plist-get row :kind) "tcc") (push row tccs))
            (t (push row formulas))))
    (when (pim-info--incomplete-p (plist-get theory :formulas))
      (insert (propertize "* Incomplete proof chain\n" 'face 'warning)))
    (unless (or formulas tccs) (insert "No proof obligations.\n"))
    (insert "\n")
    (pim-info--insert-status-group theory "Formulas" (nreverse formulas))
    (pim-info--insert-status-group theory "TCCs" (nreverse tccs))
    (pim-info--insert-status-group theory "Axioms & assumptions" (nreverse assumptions) t)))

(defun pim-info--goals (theory)
  (seq-remove (lambda (row) (equal (plist-get row :status) "read-only"))
              (plist-get theory :formulas)))

(defun pim-info--insert-overview (at overview)
  "Show the current theory first and leave other theories available on demand."
  (if-let* ((current (or (seq-find (lambda (th) (equal (plist-get th :id)
                                                        (pim-info--at-theory at)))
                                    overview)
                         (seq-first overview))))
      (let* ((goals (pim-info--goals current))
             (total (length goals))
             (done (seq-count #'pim-info--proved-p goals)))
        (insert (propertize (plist-get current :id) 'face 'pim-info-title) "\n")
        (when goals
          (insert (propertize (format "%d of %d proved" done total)
                              'face (cond ((pim-info--incomplete-p goals) 'warning)
                                          ((= done total) 'success) (t 'bold))))
          (when (< done total)
            (insert (propertize (format "  ·  %d open" (- total done)) 'face 'warning)))
          (insert "\n"))
        (pim-info--insert-theory-status current)
        (when (> (length overview) 1)
          (insert (propertize "Other theories\n" 'face 'shadow))
          (seq-doseq (theory overview)
            (unless (eq current theory)
              (let ((id (plist-get theory :id)) (other (pim-info--goals theory)))
                (when (pim-info--fold (list 'other id) id nil
                                      (if other (pim-info--proof-ratio other) "—"))
                  (pim-info--insert-theory-status theory)))))))
    (insert "No theories in this file.\n")))


(defun pim-info--location (file line column)
  (format "%s:%d:%d" (file-name-nondirectory file) line column))

(defun pim-info--insert-at-point (at)
  "Show the enclosing declaration and its obligations."
  (let* ((source (pim-info--at-source at))
         (decl (pim-info--at-decl at))
         (name (or (plist-get decl :id) (plist-get decl :importing)))
         (place (plist-get decl :place))
         (id (pim-info--at-theory at)))
    (insert "\n")
    (when name
      (insert (propertize (concat id ".") 'face 'pim-info-label)
              (propertize name 'face 'pim-info-label
                          'pim-expression (and place (list "source" (buffer-file-name source) place)))
              "  "))
    (insert (propertize
             (pim-info--location (buffer-file-name source)
                                 (if place (aref place 0) (pim-info--at-line at))
                                 (if place (aref place 1) (pim-info--at-column at)))
             'face 'shadow) "\n")
    (when decl
      (pim-info--insert-tccs
       (seq-find (lambda (th) (equal (plist-get th :id) id))
                 (buffer-local-value 'pim--theories source))
       decl))))

(defun pim-info--insert-file (formulas-only)
  (if-let* ((at pim-info--context)
            (source (pim-info--source))
            ((eq source (pim-info--at-source at))))
      (let ((status (pim-info--at-status at))
            (overview (and formulas-only (buffer-local-value 'pim-info--overview source))))
        (cond
         (status
          (pim-info--heading (buffer-name source))
          (if (equal status (cdr (buffer-local-value 'pim--check-error source)))
              (pim-info--insert-diagnostic status)
            (insert status "\n")))
         ((and (not formulas-only) pim-info-cursor) (pim-info--insert-at-point at))
         ((vectorp overview) (pim-info--insert-overview at overview))
         ((stringp overview) (pim-info--insert-diagnostic overview))
         (overview (insert "Reading proof status…\n"))
         (t
          ;; Older servers can still provide their typecheck-time outline.
          (pim-info--heading (concat (buffer-name source)
                                     (if formulas-only " · Formulas" " · Declarations")))
          (pim-info--insert-outline formulas-only))))
    (insert "\nVisit a saved .pvs file to see its declarations.\n")))


(defun pim-info--cursor-button ()
  (pim-info--button (if pim-info-cursor "Cursor ✓" "Cursor")
                    #'pim-info-toggle-cursor pim-info-cursor))

(defun pim-info--insert-inspect ()
  (pim-info--cursor-button)
  (pim-info--button "Typecheck" #'pim-info-typecheck)
  (unless pim-info-cursor (pim-info--button "Fold all" #'pim-info-fold-file))
  (insert "\n")
  (pim-info--insert-file nil))

(defvar pim-panel-mode-map)
(defvar pim-info--input-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map pim-proof-input-map)
    (define-key map (kbd "C-c C-z") #'pim-info-return)
    (define-key map (kbd "C-c b") #'pim-info-switch-proof)
    map))

(defun pim-info--recent-attempt ()
  "Find a retained script in the current theory."
  (when-let* ((source (pim-info--source))
              (theory (and pim-info--context (pim-info--at-theory pim-info--context)))
              (prefix (concat (buffer-file-name source) "#" theory "#")))
    (seq-find (lambda (session)
                (and (memq (pim-session-status session) '(proved quit))
                     (buffer-live-p (pim-session-buffer session))
                     (string-prefix-p prefix (pim-session-reference session))))
              pim-sessions)))

(defun pim-info--insert-proof (offset)
  (let* ((session pim-info--session)
         (owner (and session (pim-session-buffer session)))
         (live (and (buffer-live-p owner) (pim-session-live-p session)))
         (active (and live (eq (pim-session-status session) 'active))))
    (if (buffer-live-p owner)
        (pim-info--button "Status" #'pim-info-status)
      (pim-info--button "Refresh" #'pim-info-status))
    (pim-info--cursor-button)
    (pim-info--button "Prove…" (lambda () (pim-info-prove t)))
    (when pim-sessions (pim-info--button "Switch…" #'pim-info-switch-proof))
    (cond
     (active
      (pim-info--button "Undo" (lambda () (pim-info--action "Undo")))
      (pim-info--button "End" (lambda () (pim-info--action "End"))))
     ((and live (eq (pim-session-status session) 'running))
      (pim-info--button "Interrupt" (lambda () (pim-info--action "Interrupt"))))
     ((not (buffer-live-p owner))
      (when-let ((attempt (pim-info--recent-attempt)))
        (pim-info--button "Script" (lambda () (pim-info--show-attempt attempt t))))))
    (insert "\n\n")
    (if (not (buffer-live-p owner))
        (pim-info--insert-file t)
      (let ((input (buffer-local-value 'pim-proof--input-start owner)))
        (insert-buffer-substring owner nil (and input (- input (length pim-proof--prompt)))))
      (when active (pim-proof--start-input session pim-info--input-map offset)))))

(defun pim-info--toggle-auto-check ()
  (setq pim-info-auto-check (not pim-info-auto-check))
  (pim-info--update t)
  (pim-info--render))

(defvar pim-info--full-log nil)

(defun pim-info--insert-settings ()
  (pim-info--cursor-button)
  (pim-info--button (if pim-info-auto-check "Auto-check ✓" "Auto-check")
                    #'pim-info--toggle-auto-check pim-info-auto-check)
  (pim-info--button "Customize…" (lambda () (customize-group 'pim)))
  (insert "\n")
  (pim-info--heading "Connection")
  (insert (or pim-info--connection "Starting…") "\n")
  (pim-info--button "Restart listener" #'pim-restart)
  (insert "\n")
  (pim-info--heading "Messages")
  (pim-info--button (if pim-info--full-log "Recent only" "Full log")
                    (lambda ()
                      (setq pim-info--full-log (not pim-info--full-log))
                      (pim-info--render)))
  (insert "\n")
  (if-let ((log (get-buffer "*PIM log*")))
      (insert-buffer-substring
       log (unless pim-info--full-log
             (with-current-buffer log
               (save-excursion (goto-char (point-max)) (forward-line -4) (point)))))
    (insert "No messages yet.\n"))
  (pim-info--heading "Requests")
  (pim-info--button "Run method…" #'pim-info-request)
  (insert "\n\n" (or pim-info--request-result
                      "Choose a method and enter a JSON array of arguments.\n")))

(defun pim-info--insert-tabs (window)
  ;; Wrap between whole labels.
  (cl-loop for (page . label) in pim-info--pages for i from 1
           do (let ((target page) (title (format "%d %s" i label)))
                (unless (bolp)
                  (insert (if (and window
                                   (> (+ (current-column) 1 (string-width title))
                                      (window-body-width window)))
                              "\n" " ")))
                (insert-text-button title 'follow-link t
                                    'face (if (eq page pim-info--page)
                                              'pim-info-selected 'pim-info-action)
                                    'action (lambda (_) (pim-info-page target)))))
  (insert "\n\n"))

(defun pim-info--render (&optional reset)
  ;; A late obligation or proof-context reply must not erase an active region.
  (if (and (not reset) pim-info--region (eq (car pim-info--region) (get-buffer pim-info--name))
           (pim-info--region-valid-p pim-info--region))
      (setq pim-info--pending-render t)
    (when (and pim-info--region (eq (car pim-info--region) (get-buffer pim-info--name)))
      (pim-info--clear-region))
    (setq pim-info--pending-render nil)
    (pim-info--redraw reset)))

(defun pim-info--redraw (reset)
  (when-let ((buf (and pim-mode (get-buffer pim-info--name))))
    (with-current-buffer buf
      (let* ((inhibit-read-only t)
             (deactivate-mark nil)
             (window (pim-info--window))
             (start (and window (window-start window)))
             (pos (if window (window-point window) (point)))
             (tex-offset (and (not reset) pim-tex--start (>= pos pim-tex--start)
                              (- pos pim-tex--start)))
             (offset (pim-proof--reset-input pim-panel-mode-map)))
        (pim-tex--reset-input)
        (erase-buffer)
        (pim-info--insert-tabs window)
        (when (and (not pim--methods) (memq pim-info--page '(inspect proof)))
          (insert (propertize (or pim-info--connection "Starting…") 'face 'shadow) "\n\n"))
        (pcase pim-info--page
          ('inspect (pim-info--insert-inspect))
          ('proof (pim-info--insert-proof (unless reset offset)))
          ('presentation
           (pim-tex--insert (and pim-info--context (pim-info--at-status pim-info--context))
                            tex-offset))
          ('settings (pim-info--insert-settings)))
        (goto-char (cond ((or pim-proof--input-start pim-tex--start) (point))
                         (reset (point-min))
                         (t (min pos (point-max)))))
        (when window
          (set-window-point window (point))
          (set-window-start window (if reset (point-min) (min start (point-max))) t))
        (set-buffer-modified-p nil)))))

(defun pim-info-page (page)
  (when (and pim-info--region (not (eq (car pim-info--region) (pim-info--source))))
    (pim-info--clear-region))
  (let ((old pim-info--page))
    (setq pim-info--page page)
    (when (and (not (eq page 'proof)) pim-info--session
               (memq (pim-session-status pim-info--session) '(proved quit)))
      (setq pim-info--session nil))
    (cond ((pim-info--status-page-p)
           (when-let ((source (pim-info--source)))
             (with-current-buffer source (setq pim-info--overview nil)))
           (pim-info--update t))
          ((and (not (eq page old)) (memq page '(inspect proof presentation))) (pim-info--update t))))
  (pim-info--render t))

(defun pim-info--enter ()
  (interactive)
  (cond ((button-at (point)) (push-button))
        (pim-proof--input-start (pim-proof-submit))
        (t (forward-button 1 t t))))

(defvar pim-panel-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'pim-info--enter)
    (define-key map (kbd "TAB") #'forward-button)
    (define-key map (kbd "<backtab>") #'backward-button)
    (define-key map "a" #'pim-info-request)
    (define-key map "c" #'pim-info-toggle-cursor)
    (define-key map "f" #'pim-info-toggle-fold)
    (define-key map "F" #'pim-info-fold-file)
    (define-key map "t" #'pim-info-typecheck)
    (define-key map "p" #'pim-info-prove)
    (define-key map "b" #'pim-info-switch-proof)
    (define-key map "q" #'pim-info-return)
    (define-key map "?" #'describe-mode)
    map))

;; Defvar preserves both maps on reload, including in a live Rule? prompt.
(cl-loop for (page . _) in pim-info--pages for i from 1
         do (let* ((target page)
                   (command (lambda () (interactive) (pim-info-page target))))
              (define-key pim-panel-mode-map (number-to-string i) command)
              (dolist (map (list pim-info--input-map pim-tex--input-map))
                (define-key map (kbd (format "C-c %d" i)) command))))

;; Refresh these bindings when reloading an already-open PIM panel.
(dolist (item pim-info--actions)
  (let ((label (car item)))
    (define-key pim-panel-mode-map (kbd (cadr item))
                (lambda () (interactive) (pim-info--action label)))))
(define-key pim-panel-mode-map (kbd "C-c C-l") (lookup-key pim-panel-mode-map "l"))

(define-derived-mode pim-panel-mode special-mode "PIM panel"
  "Follow a PVS source and interact with its proofs.
\\{pim-panel-mode-map}"
  ;; Emacs normally truncates lines in windows narrower than 50 columns.
  (setq-local truncate-partial-width-windows nil)
  (setq-local truncate-lines nil)
  (setq-local word-wrap t))

(defun pim-info--mode-line ()
  "Refresh local shortcuts even when PIM was reloaded in an existing pane."
  (setq-local mode-line-format
              '("  PIM  " (pim-proof--input-start
                           "RET send   M-p recall   C-c C-s sequent   C-c C-z source"
                           (pim-tex--start
                            "C-c C-c preview   C-c C-s save comment   C-c C-z source"
                            (pim-tex--page-width
                             "n/p page   +/− zoom   ←/→ pan   0 fit   b back"
                             "q source   ? help   c Cursor   f fold   p prove   a request"))))))

(defun pim-info--connection-changed (rpc reason)
  (pim-frame-connect rpc reason)
  (pim-info--clear-region)
  (when-let ((source (pim-info--source)))
    (with-current-buffer source (setq pim-info--overview nil pim-tex--outline nil)))
  (setq pim-info--connection
        (if reason (concat reason " · M-x pim-restart")
          (format "%s  ·  %d methods" (pim-rpc-url rpc) (length pim--methods))))
  (setq pim-info--context nil)
  ;; Redraw pre-existing buffers with the reloaded client and refresh the
  ;; tree now that method discovery has completed.
  (unless reason
    (dolist (session pim-sessions)
      (when (and (eq rpc (pim-session-control session))
                 (buffer-live-p (pim-session-buffer session)))
        (when (memq (pim-session-status session) '(proved quit))
          (with-current-buffer (pim-session-buffer session)
            (pim-proof--fetch-script)))
        (pim-proof--render session)
        (pim-proof--refresh-context session))))
  (pim-info--render)
  (when (and pim-mode (not reason)) (pim-info--update t)))

(defun pim-info--logged ()
  (when (eq pim-info--page 'settings) (pim-info--render)))

(defconst pim-info--hooks
  '((post-command-hook . pim-info--track)
    (window-size-change-functions . pim-frame--draw-header)
    (window-size-change-functions . pim-tex--resize-pdf)
    (after-save-hook . pim-info--changed)
    (after-revert-hook . pim-info--changed)
    (kill-buffer-hook . pim-info--killed)
    (pim-connection-hook . pim-info--connection-changed)
    (pim-log-hook . pim-info--logged)
    (pim-typecheck-hook . pim-info--checked)
    (pim-proof-finished-hook . pim-info--session-finished)
    (pim-proof-update-hook . pim-info--session-update)))

(defun pim-info--start ()
  (pim-info--track)
  (pim-info--attach t))

(defun pim-info--attach (&optional open)
  (dolist (entry pim-info--hooks) (add-hook (car entry) (cdr entry)))
  (when (or open (pim-info--window)) (pim-info--show)))

(defun pim-info--detach ()
  (pim-tex--stop-pdfs)
  (when-let ((panel (get-buffer pim-info--name)))
    (with-current-buffer panel
      (pim-tex--cancel-preview)
      (pim-tex--reset-input)))
  (pim-info--clear-region)
  (setq pim-info--pending-render nil)
  (dolist (entry pim-info--hooks) (remove-hook (car entry) (cdr entry)))
  (when (timerp pim-info--timer) (cancel-timer pim-info--timer))
  (setq pim-info--timer nil))

(defun pim-info--stop ()
  (pim-info--detach)
  (pim-frame-stop)
  (when (markerp pim-info--point) (set-marker pim-info--point nil))
  (setq pim-info--source-window nil
        pim-info--context nil pim-info--connection nil pim-info--page 'inspect)
  (when-let ((buf (get-buffer pim-info--name)))
    (dolist (window (get-buffer-window-list buf nil t))
      (when (window-parameter window 'window-side)
        (delete-window window)))
    (kill-buffer buf)))

(provide 'pim-panel)
;;; pim-panel.el ends here
