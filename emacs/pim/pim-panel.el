;;; pim-panel.el --- A persistent, source-aware PVS view -*- lexical-binding: t; -*-

;;; Code:

(require 'button)
(require 'pim-render)
(require 'pvs-interaction-mode)

(defvar pim-mode)
(defvar pim--directory)
(declare-function pim-restart "pim-mode" ())

(defcustom pim-info-delay 0.32
  "Seconds of idle time before following point in a specification."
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
  "Follow point in Inspect. When off show the file's declaration outline."
  :type 'boolean :group 'pim)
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

;; A new object on each movement makes obsolete replies easy to reject, even
;; after going from A to B and back to A while a request is pending.
(cl-defstruct pim-info--at
  source version position line column status theory decl definition)

(defun pim-info--window ()
  "Return the panel window on the selected frame, if present."
  (when-let ((buf (get-buffer pim-info--name)))
    (get-buffer-window buf)))

(defun pim-info--show ()
  "Show the panel beside the source and return its window without selecting it."
  (let ((buf (get-buffer-create pim-info--name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'pim-panel-mode) (pim-panel-mode)))
    (let ((window (or (pim-info--window)
                      (display-buffer-in-side-window
                       buf `((side . right) (slot . 1)
                             (window-width . ,pim-info-window-width))))))
      (unless (window-live-p window)
        (user-error "Make room on the right for the PIM panel"))
      (set-window-dedicated-p window t)
      (set-window-parameter window 'no-delete-other-windows t)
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

(defun pim-info--track ()
  "Track the active PVS file, even when Cursor is off."
  (when (and pim-mode (eq (current-buffer) (window-buffer (selected-window)))
             buffer-file-name (string-suffix-p ".pvs" buffer-file-name)
             (not (file-remote-p buffer-file-name)))
    (setq pim-info--source-window (selected-window))
    (unless (markerp pim-info--point) (setq pim-info--point (make-marker)))
    (set-marker pim-info--point (point))
    (pim-info--schedule)))

(defun pim-info--schedule ()
  (when (timerp pim-info--timer) (cancel-timer pim-info--timer))
  (setq pim-info--timer (run-with-idle-timer pim-info-delay nil #'pim-info--update)))

(defun pim-info--changed ()
  (when pim-info--tcc-cache (setq pim-info--tcc-cache nil))
  (when (eq (current-buffer) (pim-info--source))
    (setq pim-info--context nil)
    (pim-info--schedule)))

(defun pim-info--killed ()
  (cond ((eq (current-buffer) (pim-info--source))
         (setq pim-info--context nil)
         (set-marker pim-info--point nil)
         (pim-info--render))
        ((and pim-info--session
              (eq (current-buffer) (pim-session-buffer pim-info--session)))
         (setq pim-info--session nil)
         (pim-info--render))))

(defun pim-info-toggle-cursor ()
  "Toggle between inspecting the source at point and a folded file outline."
  (interactive)
  (setq pim-info-cursor (not pim-info-cursor))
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

(defun pim-info--valid-p (at)
  (and pim-mode at (eq at pim-info--context)
       (eq (pim-info--at-source at) (pim-info--source))
       (pim-info--source)
       (or (not (pim-info--following-p))
           (equal (pim-info--at-position at) (marker-position pim-info--point)))
       (with-current-buffer (pim-info--source)
         (and (not (buffer-modified-p))
              (equal (pim-info--at-version at) (pim--source-version))))))

(defun pim-info--lookup (at method params store)
  (pim-rpc-call
   (pim--control) method params
   (lambda (data)
     (when (and (pim-info--following-p) (pim-info--valid-p at))
       (funcall store data)
       (pim-info--render)))
   ;; Binders and punctuation do not always resolve to declarations.
   #'ignore))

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
  (let* ((file buffer-file-name)
         (line (pim-info--at-line at))
         (column (pim-info--at-column at))
         (theory (pim-info--theory-at pim--theories line))
         ;; Indentation at the start of a declaration belongs to that line.
         (indent (save-excursion (back-to-indentation) (- (point) (line-beginning-position))))
         (decl (pim-info--declaration-at theory line (max column indent))))
    (setf (pim-info--at-theory at) (plist-get theory :id)
          (pim-info--at-decl at) decl)
    (when decl (pim-info--get-tccs (plist-get theory :id)))
    (when (and (looking-at-p "[[:alnum:]_?+*/=<>-]") (not (nth 4 (syntax-ppss))))
      (pim-info--lookup at "show-declaration" (vector file (vector line column))
                        (lambda (value) (setf (pim-info--at-definition at) value))))))


(defun pim-info--live-proof-p ()
  (seq-some (lambda (session)
              (and (pim-session-live-p session)
                   (string-prefix-p (concat buffer-file-name "#")
                                    (pim-session-reference session))))
            pim-sessions))

(defun pim-info--update (&optional force)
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
                         (or (not (pim-info--following-p))
                             (= (point) (pim-info--at-position old))))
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
                              ((memq pim-info--page '(inspect proof))
                               (pim-info--outline-tccs)))
                        nil)
                       ((equal version (car pim--check-error)) (cdr pim--check-error))
                       ((not pim-info-auto-check) "Typecheck to inspect this source.")
                       ((pim-info--live-proof-p)
                        "Finish proofs of this file before rechecking edits.")
                       (t (pim-typecheck) "Typechecking…")))
                (pim-info--render)))))))))

(defun pim-info--checked ()
  (setq pim-info--tcc-cache nil)
  (when (eq (current-buffer) (pim-info--source)) (pim-info--update t)))

(defun pim-info-typecheck ()
  "Check the saved source shown in this view."
  (interactive)
  (unless (pim-info--source) (user-error "Visit a PVS source file first"))
  (with-current-buffer (pim-info--source)
    (when (pim-info--live-proof-p)
      (user-error "Finish proofs of this file before rechecking"))
    (pim-typecheck))
  (pim-info--update t)
  (pim-info-page 'inspect))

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

(defun pim-info--session-update (session)
  (when (and (memq (pim-session-status session) '(proved quit)) (pim-info--source))
    ;; Re-read TCC status and resume any check deferred during the proof.
    (with-current-buffer (pim-info--source)
      (when (and buffer-file-name
                 (string-prefix-p (concat buffer-file-name "#") (pim-session-reference session)))
        (setq pim-info--tcc-cache nil)
        (pim-info--update t))))
  (when (and (eq session pim-info--session) (eq pim-info--page 'proof))
    (pim-info--render)))

(defun pim-info-switch-proof ()
  "Choose a local session without opening a source window."
  (interactive)
  (let ((choices (cl-loop for s in pim-sessions
                          for name = (buffer-name (pim-session-buffer s))
                          when name collect (cons name s))))
    (unless choices (user-error "No PIM proof buffers"))
    (setq pim-info--session (cdr (assoc (completing-read "Proof: " choices nil t) choices)))
    (pim-info-page 'proof)))

(defun pim-info--proof-action (command &optional rule)
  (unless (and pim-info--session (buffer-live-p (pim-session-buffer pim-info--session)))
    (user-error "Open a proof first"))
  (with-current-buffer (pim-session-buffer pim-info--session)
    (if rule (pim-proof-command rule) (call-interactively command)))
  (pim-info-page 'proof))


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
  (when (eq pim-info--page 'requests) (pim-info--render t)))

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
    (pim-info-page 'requests)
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

(defconst pim-info--pages '((inspect . "Inspect") (proof . "Proof")
                            (messages . "Messages") (requests . "Requests")))
(defconst pim-info--actions
  '(("Rule" "r" pim-proof-command) ("Split" "s" nil "(split)")
    ("Grind" "g" nil "(grind)") ("Undo" "u" nil "(undo)")
    ("Hidden" "h" pim-proof-toggle-hidden) ("History" "l" pim-proof-toggle-transcript)
    ("Interrupt" "C-c C-c" pim-proof-interrupt) ("End" "C-c C-q" pim-proof-quit)))

(defun pim-info--action (label)
  (unless (eq pim-info--page 'proof) (user-error "Select the Proof tab first"))
  (apply #'pim-info--proof-action (cddr (assoc label pim-info--actions))))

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


;; Each source keeps its own open sections for each page. Store overrides
;; only, so a newly encountered declaration always starts collapsed.
(defun pim-info--fold (key title open &optional detail)
  "Insert a disclosure button. Return non-nil to render its body."
  (let* ((owner (or (pim-info--source) (current-buffer)))
         (id (cons pim-info--page key))
         (cell (with-current-buffer owner (assoc id pim-info--folds)))
         (expanded (if cell (cdr cell) open)))
    (unless (bolp) (insert "\n"))
    (insert-text-button
     (concat (if expanded "▾ " "▸ ") title)
     'line-prefix (pcase (car-safe key) ('decl "  ") ('origin "    ") (_ ""))
     'face 'pim-info-label 'follow-link t 'pim-fold id
     'help-echo (if expanded "Collapse" "Expand")
     'action (lambda (_button)
               (when (buffer-live-p owner)
                 (with-current-buffer owner
                   (setf (alist-get id pim-info--folds nil nil #'equal) (not expanded)))
                 (pim-info--render))))
    (when detail (insert "  " detail))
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
    (user-error "Select Inspect or Proof to fold declarations"))
  (when (pim-info--following-p) (pim-info-toggle-cursor))
  (pim-info--reset-folds pim-info--page)
  (when (and (eq pim-info--page 'proof) pim-info--session (pim-info--source))
    (with-current-buffer (pim-info--source)
      (push (cons (list 'proof 'session (pim-session-buffer pim-info--session)) nil)
            pim-info--folds)))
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

(defun pim-info--insert-entry (theory decl &optional tcc open)
  "Show one declaration or TCC. Qualify actions with its own theory."
  (let* ((source (pim-info--source))
         (file (buffer-file-name source))
         (id (or (plist-get tcc :id) (plist-get decl :id) (plist-get decl :importing)))
         (name (concat (plist-get theory :id) "#" id))
         (origin (plist-get tcc :from-decl))
         (place (or (plist-get decl :place)
                    (and origin
                         (plist-get (seq-find (lambda (d) (equal (plist-get d :id) origin))
                                              (plist-get theory :decls)) :place)))))
    (when (pim-info--fold (list 'decl name (plist-get decl :place)) id open
                          (pim-info--status-label decl tcc))
      (cond
       (tcc
        (pim-render-block (plist-get tcc :definition))
        (when (and origin (pim-info--fold (list 'origin name)
                                                (if open "Details" (concat "From " origin)) nil))
          (seq-doseq (line (plist-get tcc :comment))
            (insert (propertize (concat (string-trim line) "\n")
                                'face 'font-lock-comment-face)))))
       (t
        (pim-render-block (or (pim-info--source-text source place)
                              (plist-get decl :type) (plist-get decl :importing)))))
      (when (or tcc (plist-get decl :provable))
        (pim-info--button "Prove" (lambda () (pim-info--begin name source))))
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

(defun pim-info--location (file line column)
  (format "%s:%d:%d" (file-name-nondirectory file) line column))

(defun pim-info--insert-at-point (at)
  "Show a compact source header and a link for a distinct reference."
  (let* ((source (pim-info--at-source at))
         (decl (pim-info--at-decl at))
         (name (or (plist-get decl :id) (plist-get decl :importing)))
         (place (plist-get decl :place))
         (id (pim-info--at-theory at))
         (def (pim-info--at-definition at)))
    (insert "\n")
    (when name
      (insert (propertize (concat id "." name) 'face 'pim-info-label) "  "))
    (insert (propertize
             (pim-info--location (buffer-file-name source)
                                 (if place (aref place 0) (pim-info--at-line at))
                                 (if place (aref place 1) (pim-info--at-column at)))
             'face 'shadow) "\n")
    (when-let* ((target (plist-get def :declname))
                (path (plist-get def :filename))
                (span (plist-get def :place)))
      (unless (and (equal target name) (equal id (plist-get def :theoryid))
                   (equal place span))
        (insert-text-button
         (format "↗ %s.%s  %s" (plist-get def :theoryid) target
                 (pim-info--location path (aref span 0) (aref span 1)))
         'follow-link t 'help-echo (or (plist-get def :decl-ppstring) "Go to definition")
         'action (lambda (_) (pim-info--jump path span)))
        (insert "\n")))
    (when decl
      (pim-info--insert-tccs
       (seq-find (lambda (th) (equal (plist-get th :id) id))
                 (buffer-local-value 'pim--theories source))
       decl))))

(defun pim-info--insert-file (formulas-only)
  (if-let* ((at pim-info--context)
            (source (pim-info--source))
            ((eq source (pim-info--at-source at))))
      (let ((status (pim-info--at-status at)))
        (if (and (not status) (not formulas-only) pim-info-cursor)
            (pim-info--insert-at-point at)
          (pim-info--heading
           (concat (buffer-name source) (cond (status "")
                                              (formulas-only " · Formulas")
                                              (t " · Declarations"))))
          (cond ((not status) (pim-info--insert-outline formulas-only))
                ((equal status (cdr (buffer-local-value 'pim--check-error source)))
                 (pim-info--insert-diagnostic status))
                (t (insert status "\n")))))
    (insert "\nVisit a saved .pvs file to see its declarations.\n")))


(defun pim-info--insert-inspect ()
  (pim-info--button (if pim-info-cursor "Cursor ✓" "Cursor")
                    #'pim-info-toggle-cursor pim-info-cursor)
  (pim-info--button "Typecheck" #'pim-info-typecheck)
  (if pim-info-cursor
      (pim-info--button "Prove" #'pim-info-prove)
    (pim-info--button "Fold all" #'pim-info-fold-file))
  (insert "\n")
  (pim-info--insert-file nil))

(defun pim-info--insert-proof ()
  (pim-info--button "Prove…" (lambda () (pim-info-prove t)))
  (when pim-sessions (pim-info--button "Switch…" #'pim-info-switch-proof))
  (pim-info--button "Fold all" #'pim-info-fold-file)
  (insert "\n")
  (when (and pim-info--session (buffer-live-p (pim-session-buffer pim-info--session))
             (pim-info--fold (list 'session (pim-session-buffer pim-info--session))
                             (format "Proof · %s" (or (pim-session-id pim-info--session)
                                                      "starting"))
                             (not (eq (pim-session-status pim-info--session) 'quit))))
    (dolist (item pim-info--actions)
      (let ((label (car item)))
        (when (equal label "Hidden") (insert "\n"))
        (pim-info--button label (lambda () (pim-info--action label)))))
    (insert "\n\n")
    (insert-buffer-substring (pim-session-buffer pim-info--session)))
  (pim-info--insert-file t))

(defun pim-info--render (&optional reset)
  (when-let ((buf (and pim-mode (get-buffer pim-info--name))))
    (with-current-buffer buf
      (let* ((inhibit-read-only t)
             (window (pim-info--window))
             (start (and window (window-start window)))
             (pos (if window (window-point window) (point))))
        (erase-buffer)
        (insert (propertize "PVS " 'face 'pim-info-title)
                (propertize (or pim-info--connection "Starting…") 'face 'shadow) "\n\n")
        (cl-loop for (page . label) in pim-info--pages for i from 1
                 do (let ((target page))
                      (pim-info--button (format "%d %s" i label)
                                        (lambda () (pim-info-page target))
                                        (eq page pim-info--page))))
        (insert "\n\n")
        (pcase pim-info--page
          ('inspect (pim-info--insert-inspect))
          ('proof (pim-info--insert-proof))
          ('messages
           (if-let ((log (get-buffer "*PIM log*")))
               (insert-buffer-substring log)
             (insert "No messages yet.\n")))
          ('requests
           (pim-info--button "Run method…" #'pim-info-request)
           (pim-info--button "Restart listener" #'pim-restart)
           (insert "\n\n" (or pim-info--request-result
                                "Choose a method and enter a JSON array of arguments.\n"))))
        (goto-char (cond ((eq pim-info--page 'messages) (point-max))
                         (reset (point-min))
                         (t (min pos (point-max)))))
        (when window
          (set-window-point window (point))
          (unless (eq pim-info--page 'messages)
            (set-window-start window (if reset (point-min) (min start (point-max))) t)))
        (set-buffer-modified-p nil)))))

(defun pim-info-page (page)
  (let ((old pim-info--page))
    (setq pim-info--page page)
    (when (and (not (eq page old)) (memq page '(inspect proof)))
      (pim-info--update t)))
  (pim-info--render t))

(defun pim-info--enter ()
  (interactive)
  (cond ((button-at (point)) (push-button))
        ((eq pim-info--page 'proof) (pim-info--action "Rule"))
        (t (forward-button 1 t t))))

(defvar pim-panel-mode-map
  (let ((map (make-sparse-keymap)))
    (cl-loop for (page . _) in pim-info--pages for i from 1
             do (let ((target page))
                  (define-key map (number-to-string i)
                              (lambda () (interactive) (pim-info-page target)))))
    (dolist (item pim-info--actions)
      (let ((label (car item)))
        (define-key map (kbd (cadr item)) (lambda () (interactive) (pim-info--action label)))))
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

(define-derived-mode pim-panel-mode special-mode "PIM panel"
  "Follow a PVS source and interact with its proofs.
\\{pim-panel-mode-map}"
  ;; Emacs normally truncates lines in windows narrower than 50 columns.
  (setq-local truncate-partial-width-windows nil)
  (setq-local truncate-lines nil)
  (setq-local word-wrap t)
  (setq-local mode-line-format '("  PIM   q source   ? help   c Cursor   f fold   p prove   a request")))

(defun pim-info--connection-changed (rpc reason)
  (setq pim-info--connection
        (if reason (concat reason " · M-x pim-restart")
          (format "%s  ·  %d methods" (pim-rpc-url rpc) (length pim--methods))))
  (setq pim-info--context nil)
  (pim-info--render)
  (when (and pim-mode (not reason)) (pim-info--update t)))

(defun pim-info--logged ()
  (when (eq pim-info--page 'messages) (pim-info--render)))

(defconst pim-info--hooks
  '((post-command-hook . pim-info--track)
    (after-save-hook . pim-info--changed)
    (after-revert-hook . pim-info--changed)
    (kill-buffer-hook . pim-info--killed)
    (pim-connection-hook . pim-info--connection-changed)
    (pim-log-hook . pim-info--logged)
    (pim-typecheck-hook . pim-info--checked)
    (pim-proof-update-hook . pim-info--session-update)))

(defun pim-info--start ()
  (pim-info--track)
  (pim-info--show)
  (pim-info--attach))

(defun pim-info--attach ()
  (dolist (entry pim-info--hooks) (add-hook (car entry) (cdr entry))))

(defun pim-info--detach ()
  (dolist (entry pim-info--hooks) (remove-hook (car entry) (cdr entry)))
  (when (timerp pim-info--timer) (cancel-timer pim-info--timer))
  (setq pim-info--timer nil))

(defun pim-info--stop ()
  (pim-info--detach)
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
