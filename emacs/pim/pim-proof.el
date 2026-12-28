;;; pim-proof.el --- Independent PVS proof buffers -*- lexical-binding: t; -*-

(require 'pim-rpc)
(require 'pim-render)
(require 'seq)
(require 'button)
(require 'lisp-mode)

(cl-defstruct pim-session
  buffer control rpc reference id (status 'opening) command problem steps)

(defvar pim-proof-update-hook nil
  "Functions called with the session after rendering a proof.")
(defvar pim-proof-finished-hook nil
  "Functions called with the session when PVS reports completion or quit.")
(defvar pim-proof-display-function #'pop-to-buffer
  "Function used to display a new proof buffer.")

(defvar pim-sessions nil "Proof attempts known to this Emacs instance.")
(defvar-local pim-session nil "Session owned by this proof buffer.")
(defvar-local pim-proof--hidden nil)
(defvar pim-proof-mode-map)

;; The proof buffer owns a session's view and input, even when the user
;; is editing the prompt in the side window.  Keep this out of the session
;; struct so that reloading PIM can retain already-running proofs.
(defvar pim--methods)
(defvar-local pim-proof--context nil)
(defvar-local pim-proof--view nil)
(defvar-local pim-proof--script nil)
(defvar-local pim-proof--script-pending nil)
(defvar-local pim-proof--script-error nil)
(defvar-local pim-proof--selection nil "Temporary preview of a recorded or neighboring goal.")
(defvar-local pim-proof--collapsed nil "Non-nil when the user has folded the current goal.")
(defvar-local pim-proof--show-commands nil "Show the chronological log under the proof tree.")
(defvar-local pim-proof--tree nil "Root display id and the index of reachable proof states.")
(defvar-local pim-proof--indexed-steps nil)
(defvar-local pim-proof--folds nil "Display ids of folded branches in this proof.")
(defvar-local pim-proof--draft "")
(defvar-local pim-proof--recall 0)
(defvar-local pim-proof--original nil)

;; Each display (panel or standalone) has its own editable region.
(defvar-local pim-proof--input-session nil)
(defvar-local pim-proof--input-start nil)
(defconst pim-proof--prompt "Rule? ")

(defun pim-proof--owner ()
  (or pim-proof--input-session pim-session (user-error "Select a proof first")))

(defun pim-proof--remember (&rest _)
  (when (and pim-proof--input-start
             (buffer-live-p (pim-session-buffer pim-proof--input-session)))
    (let ((draft (buffer-substring-no-properties pim-proof--input-start (point-max))))
      (with-current-buffer (pim-session-buffer pim-proof--input-session)
        (setq pim-proof--draft draft)))
    (set-buffer-modified-p nil)))

(defun pim-proof--reset-input (map)
  "Protect the display again, returning the caret offset within the draft."
  (prog1 (and pim-proof--input-start (>= (point) pim-proof--input-start)
              (- (point) pim-proof--input-start))
    ;; A normal undo must never replay an old transcript or an old prompt.
    (buffer-disable-undo)
    (remove-hook 'after-change-functions #'pim-proof--remember t)
    (setq pim-proof--input-start nil pim-proof--input-session nil
          buffer-read-only t)
    (use-local-map map)))

(defun pim-proof--start-input (session map offset)
  "Append a protected prompt and restore SESSION's editable draft."
  (insert (propertize pim-proof--prompt 'face 'font-lock-keyword-face))
  (add-text-properties (point-min) (point)
                       '(read-only t front-sticky (read-only) field output))
  (put-text-property (1- (point)) (point) 'rear-nonsticky t)
  (setq pim-proof--input-start (point) pim-proof--input-session session
        buffer-read-only nil)
  (use-local-map map)
  (insert (buffer-local-value 'pim-proof--draft (pim-session-buffer session)))
  (when offset (goto-char (min (point-max) (+ pim-proof--input-start offset))))
  (buffer-enable-undo)
  (add-hook 'after-change-functions #'pim-proof--remember nil t))

(defun pim-proof-recall (delta)
  "Recall a previous rule for this attempt.  DELTA moves back through time."
  (interactive "p")
  (unless pim-proof--input-start (user-error "No waiting proof"))
  (let* ((session (pim-proof--owner))
         (command
          (with-current-buffer (pim-session-buffer session)
            (let* ((steps (pim-session-steps session))
                   (n (+ pim-proof--recall delta)))
              (unless (and (>= n 0) (< n (length steps)))
                (user-error "No more rules in this direction"))
              (when (zerop pim-proof--recall) (setq pim-proof--original pim-proof--draft))
              (setq pim-proof--recall n)
              (if (zerop n) pim-proof--original (car (nth (1- n) steps)))))))
    (delete-region pim-proof--input-start (point-max))
    (goto-char (point-max))
    (insert command)))

(defun pim-proof--newline ()
  (interactive)
  (unless (and pim-proof--input-start (>= (point) pim-proof--input-start))
    (user-error "Move to the Rule? prompt"))
  (save-restriction
    (narrow-to-region pim-proof--input-start (point-max))
    (with-syntax-table emacs-lisp-mode-syntax-table
      (newline)
      (lisp-indent-line))))

(defun pim-proof-submit ()
  "Submit the current rule, or continue editing an incomplete Lisp form."
  (interactive)
  (cond
   ((button-at (point)) (push-button))
   ((not pim-proof--input-start) (user-error "No waiting proof"))
   ((< (point) pim-proof--input-start) (goto-char (point-max)))
   (t
    (let* ((start pim-proof--input-start)
           (command (string-trim (buffer-substring-no-properties start (point-max))))
           (state (with-syntax-table emacs-lisp-mode-syntax-table
                    (parse-partial-sexp start (point-max)))))
      (cond
       ((< (nth 6 state) 0) (user-error "Unmatched closing parenthesis"))
       ((or (> (car state) 0) (nth 3 state)) (pim-proof--newline))
       ((string-empty-p command) (user-error "Empty proof command"))
       (t
        (with-current-buffer (pim-session-buffer (pim-proof--owner))
          (setq pim-proof--draft "" pim-proof--recall 0)
          (pim-proof-command command))))))))

;; No single-letter shortcuts here.  Every printable character, including
;; digits and the panel's navigation keys, must be ordinary rule input.
(defvar pim-proof-input-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'pim-proof-submit)
    (define-key map (kbd "C-j") #'pim-proof--newline)
    (define-key map (kbd "M-p") #'pim-proof-recall)
    (define-key map (kbd "M-n") (lambda () (interactive) (pim-proof-recall -1)))
    (define-key map (kbd "C-c C-s") #'pim-proof-toggle-sequent)
    (define-key map (kbd "C-c C-h") #'pim-proof-toggle-hidden)
    (define-key map (kbd "C-c C-l") #'pim-proof-toggle-transcript)
    (define-key map (kbd "C-c C-p") #'pim-proof-toggle-script)
    (define-key map (kbd "C-c C-q") #'pim-proof-quit)
    (dolist (binding '(("s" . "(split)") ("g" . "(grind)") ("u" . "(undo)")))
      (let ((command (cdr binding)))
        (define-key map (kbd (concat "C-c " (car binding)))
                    (lambda () (interactive) (pim-proof-command command)))))
    (define-key map (kbd "C-c b") #'pim-switch-proof)
    (define-key map (kbd "C-c C-z") #'quit-window)
    (define-key map (kbd "TAB") #'forward-button)
    (define-key map (kbd "<backtab>") #'backward-button)
    map))

(defun pim-session-live-p (session)
  "Return non-nil if SESSION has a live or pending proof."
  (and session (memq (pim-session-status session) '(opening active running checking))))

(defun pim-switch-proof ()
  "Select a PIM proof buffer, including a completed attempt."
  (interactive)
  (let ((names (delq nil (mapcar (lambda (session)
                                   (buffer-name (pim-session-buffer session)))
                                 pim-sessions))))
    (unless names (user-error "No PIM proofs"))
    (pop-to-buffer (completing-read "Proof: " names nil t))))

(defun pim-proof--insert-side (formulas state &optional hidden)
  (seq-doseq (formula formulas)
    (let* ((changed (member (plist-get formula :changed) '(t "true")))
           (text (plist-get formula :formula))
           ;; Copied intact into the panel, including when previewing another goal.
           (origin (when (and pim-session (plist-get state :unique-ps-id))
                     (list (if hidden "hidden" "sequent") (pim-session-id pim-session)
                           nil (plist-get state :unique-ps-id)
                           (seq-elt (plist-get formula :labels) 0) text))))
      (insert (propertize
               (format (if changed "{%s}" "[%s]")
                       (mapconcat (lambda (x) (format "%s" x))
                                  (plist-get formula :labels) ", "))
               'face (if changed 'font-lock-keyword-face 'shadow))
              "  " (propertize (pim-render-pvs text) 'pim-expression origin) "\n"))))

(defun pim-proof--button (label action &optional face)
  ;; Text buttons are copied into the panel. Run the action at the owner
  ;; so switching the panel to another attempt cannot cross-wire commands.
  (let ((owner (current-buffer)))
    (insert-text-button label 'follow-link t 'face (or face 'link)
                        'action (lambda (_)
                                  (with-current-buffer owner (funcall action))))))

(defun pim-proof--latest (session)
  (when-let ((states (cdar (pim-session-steps session))))
    (seq-elt states (1- (length states)))))

(defun pim-proof--query (session method params callback)
  "Run a read-only query for this step, ignoring replies after a transition."
  (let ((steps (pim-session-steps session))
        (status (pim-session-status session)))
    (cl-labels ((deliver (value error)
                  (when (and (eq (pim-session-status session) status)
                             (eq steps (pim-session-steps session))
                             (buffer-live-p (pim-session-buffer session)))
                    (with-current-buffer (pim-session-buffer session)
                      (funcall callback value error)
                      (pim-proof--render session)))))
      ;; The proof socket closes at completion. Read the retained tree on
      ;; the control connection belonging to the same server.
      (pim-rpc-call (if (memq status '(proved quit))
                        (pim-session-control session) (pim-session-rpc session))
                    method params
                    (lambda (value) (deliver value nil))
                    (lambda (error) (deliver nil error))))))

(defun pim-proof--refresh-context (session)
  (when (and (eq (pim-session-status session) 'active)
             (seq-contains-p (bound-and-true-p pim--methods) "proof-context"))
    (pim-proof--query
     session "proof-context" (vector (pim-session-id session))
     (lambda (data error)
       (if error (pim-log "Proof context: %s" error)
         (setq pim-proof--context data))))))

(defun pim-proof--visible-state ()
  "Return the one sequent to display, or nil when explicitly folded."
  (or pim-proof--selection (unless pim-proof--collapsed 'current)))

(defun pim-proof--select (state)
  "Preview STATE or return to the live goal.  Fetch only a live neighbor."
  (when (and (listp state) (plist-get state :unique-ps-id)
             (not (plist-member state :sequent))
             (not (eq (pim-session-status pim-session) 'active)))
    (user-error "This branch can be inspected when the prover is waiting"))
  (if (eq state 'current)
      (setq pim-proof--collapsed (eq (pim-proof--visible-state) 'current)
            pim-proof--selection nil)
    (setq pim-proof--selection (unless (eq state pim-proof--selection) state)))
  (pim-proof--render pim-session)
  (when (and (eq state pim-proof--selection) (listp state)
             (plist-get state :unique-ps-id) (not (plist-member state :sequent))
             (eq (pim-session-status pim-session) 'active))
    (pim-proof--query
     pim-session "proof-context"
     (vector (pim-session-id pim-session) (plist-get state :unique-ps-id))
     (lambda (data error)
       (if error (progn (message "%s" error)
                        (when (eq state pim-proof--selection)
                          (setq pim-proof--selection nil)))
         (plist-put state :sequent (plist-get data :sequent)))))))

(defun pim-proof-toggle-sequent ()
  "Show or collapse the current goal, following it across commands."
  (interactive)
  (with-current-buffer (pim-session-buffer (pim-proof--owner))
    (pim-proof--select 'current)))

(defun pim-proof-toggle-hidden ()
  "Toggle hidden formulas in the displayed sequent."
  (interactive)
  (with-current-buffer (pim-session-buffer (pim-proof--owner))
    (unless pim-proof--selection (setq pim-proof--collapsed nil))
    (setq pim-proof--hidden (not pim-proof--hidden))
    (pim-proof--render pim-session)))

(defun pim-proof-toggle-transcript ()
  "Expand or collapse the chronological command log under the tree."
  (interactive)
  (with-current-buffer (pim-session-buffer (pim-proof--owner))
    (setq pim-proof--view nil pim-proof--selection nil
          pim-proof--show-commands (not pim-proof--show-commands))
    (pim-proof--render pim-session)))

(defun pim-proof--script-available-p ()
  (and (memq (pim-session-status pim-session) '(active proved quit))
       (or pim-proof--script
           (seq-contains-p (bound-and-true-p pim--methods) "show-current-proof"))))

(defun pim-proof--fetch-script ()
  "Fetch this attempt's script, retaining the final version in its buffer."
  (when (and (pim-proof--script-available-p)
             (not (or pim-proof--script pim-proof--script-pending)))
    (setq pim-proof--script-pending t pim-proof--script-error nil)
    (pim-proof--query
     pim-session "show-current-proof" (vector (pim-session-id pim-session))
     (lambda (data error)
       (setq pim-proof--script-pending nil
             pim-proof--script (plist-get (seq-first (plist-get data :documents)) :text)
             pim-proof--script-error
             (or error (unless pim-proof--script "No script available for this attempt.")))))))

(defun pim-proof-toggle-script ()
  "Switch between the tree and this attempt's partial or completed proof script."
  (interactive)
  (with-current-buffer (pim-session-buffer (pim-proof--owner))
    (unless (pim-proof--script-available-p)
      (user-error "This session has no available proof script"))
    (setq pim-proof--view (unless (eq pim-proof--view 'script) 'script)
          pim-proof--selection nil pim-proof--show-commands nil)
    (when pim-proof--view (pim-proof--fetch-script))
    (pim-proof--render pim-session)))

(defun pim-proof--insert-state (state)
  (let* ((seq (plist-get state :sequent))
         (hidden-left (plist-get seq :hidden-antecedents))
         (hidden-right (plist-get seq :hidden-succedents))
         (count (+ (length hidden-left) (length hidden-right))))
    (pim-proof--button (concat "▾ " (or (plist-get state :label) "Goal"))
                       (lambda () (pim-proof--select (pim-proof--visible-state))) 'bold)
    (when (> count 0)
      (insert "  ")
      (pim-proof--button (format "%s Hidden (%d)" (if pim-proof--hidden "▾" "▸") count)
                         #'pim-proof-toggle-hidden))
    (insert "\n")
    (pim-proof--insert-side (plist-get seq :antecedents) state)
    (when pim-proof--hidden (pim-proof--insert-side hidden-left state t))
    (insert (propertize "  |-------\n" 'face 'shadow))
    (pim-proof--insert-side (plist-get seq :succedents) state)
    (when pim-proof--hidden (pim-proof--insert-side hidden-right state t))))

(defun pim-proof--feedback (state)
  ;; Commentary may also contain copies of entire sequents.
  (seq-filter (lambda (line)
                (and (stringp line) (not (string-match-p "|-------" line))))
              (plist-get state :commentary)))

(defun pim-proof--insert-commands (steps)
  (cl-loop for (command . states) in (reverse steps) for n from 0 do
           (insert (propertize (format "%d  " n) 'face 'shadow) command "\n")
           (insert "   ")
           (seq-doseq (state states)
             (let ((node state))
               (unless (eq node (seq-first states)) (insert " → "))
               (pim-proof--button
                (concat (if (eq node pim-proof--selection) "▾ " "▸ ")
                        (or (plist-get node :label) "Goal"))
                (lambda () (pim-proof--select node)))))
           (insert "\n")))

(defun pim-proof--short-rule (rule)
  (truncate-string-to-width (replace-regexp-in-string "[\n\r\t]+" " " rule)
                            58 nil nil "…"))

(defun pim-proof--prune (nodes removed)
  "Forget detached descendants and their folds before PVS reuses their ids."
  (while removed
    (let ((id (pop removed)))
      (seq-doseq (child (plist-get (gethash id nodes) :children))
        (push child removed))
      (remhash id nodes)
      (setq pim-proof--folds (delete id pim-proof--folds)))))

(defun pim-proof--tree-index (steps)
  "Update the shared display tree with the new snapshots in STEPS.
An ordinary step only needs to update the nodes that PVS returned.
Rebuild from the chronological log when first opening a running proof."
  (unless (eq steps pim-proof--indexed-steps)
    (let* ((extend (and pim-proof--tree (eq (cdr steps) pim-proof--indexed-steps)))
           (nodes (if extend (cdr pim-proof--tree) (make-hash-table :test #'equal)))
           (root (and extend (car pim-proof--tree))))
      (unless extend (setq pim-proof--folds nil))
      (dolist (step (if extend (list (car steps)) (reverse steps)))
        (seq-doseq (state (cdr step))
          (when-let ((id (plist-get state :display-id)))
            (when (or (null root) (equal (plist-get state :parent-display-id) "None"))
              (setq root id))
            (let ((old (plist-get (gethash id nodes) :children))
                  (new (plist-get state :children)))
              (when (and old (not (equal old new)))
                (setq pim-proof--folds (delete id pim-proof--folds))
                (pim-proof--prune nodes (seq-difference (append old nil) (append new nil) #'equal))))
            (puthash id state nodes))))
      (setq pim-proof--indexed-steps steps
            pim-proof--tree (cons root nodes))))
  pim-proof--tree)

(defun pim-proof--ancestors (nodes current)
  "Index the ancestors of CURRENT so a folded branch can mark the active goal."
  (let ((path (make-hash-table :test #'equal)))
    (while current
      (let ((parent (plist-get (gethash current nodes) :parent-display-id)))
        (if (or (not (gethash parent nodes)) (gethash parent path))
            (setq current nil)
          (puthash parent t path)
          (setq current parent))))
    path))

(defun pim-proof--toggle-branch (id)
  (if (member id pim-proof--folds)
      (setq pim-proof--folds (delete id pim-proof--folds))
    (push id pim-proof--folds))
  (pim-proof--render pim-session))

(defun pim-proof--insert-fold (id folded)
  "Give the disclosure its own button so the goal label still previews a sequent."
  (let ((owner (current-buffer)))
    (insert "  ")
    (insert-text-button
     (if folded "▸" "▾") 'follow-link t 'face 'link 'pim-branch id
     'help-echo (if folded "Expand this branch" "Collapse this branch")
     'action (lambda (button)
               ;; The text through this button stays in place. When navigating
               ;; the tree with RET, leave point here to allow another RET.
               (let ((position (button-start button)))
                 (with-current-buffer owner (pim-proof--toggle-branch id))
                 (goto-char position))))))

(defun pim-proof--tree-row (id state peer current)
  "Render a single goal and return the rule shown, if any."
  (let* ((node (or state peer))
         (label (or (plist-get node :label)
                    ;; Unvisited branches may only have a PVS display id.
                    (and id (replace-regexp-in-string "-[0-9]+\\'" "" id))
                    "Goal"))
         (rule (or (plist-get state :curr-cmd) (plist-get peer :rule)))
         (status (cond (current "current")
                       ((equal (plist-get state :status) "!") "proved")
                       (peer (plist-get peer :status))
                       ((not (plist-get state :children)) "open"))))
    (when current (insert (propertize "▶ " 'face 'font-lock-keyword-face)))
    (cond (current (pim-proof--button label #'pim-proof-toggle-sequent 'bold))
          (node (pim-proof--button label (lambda () (pim-proof--select node))
                                   (if (eq node pim-proof--selection) 'highlight 'link)))
          (t (insert label)))
    (when rule (insert "  " (pim-proof--short-rule rule)))
    (when status
      (insert (propertize (concat "  " status)
                          'face (if (equal status "proved") 'success 'shadow))))
    rule))

(defun pim-proof--insert-tree (index latest)
  "Draw unfolded branches in PVS child order and return the visible rules."
  (let* ((nodes (cdr index))
         (current (and (pim-session-live-p pim-session) (plist-get latest :display-id)))
         (path (pim-proof--ancestors nodes current))
         (peers (make-hash-table :test #'equal))
         (visited (make-hash-table :test #'equal))
         (pending (list (list (car index) "" "" "")))
         rules)
    (seq-doseq (peer (plist-get pim-proof--context :siblings))
      (puthash (plist-get peer :unique-ps-id) peer peers))
    ;; Only indent at forks. Unary rules can form very long chains.
    (while pending
      (pcase-let* ((`(,id ,prefix ,edge ,indent) (pop pending))
                   (state (gethash id nodes))
                   (peer (gethash (or (plist-get state :unique-ps-id) id) peers))
                   (children (plist-get state :children))
                   (folded (member id pim-proof--folds)))
        (unless (gethash id visited)
          (puthash id t visited)
          (insert (propertize (concat prefix edge) 'face 'shadow))
          (when-let ((rule (pim-proof--tree-row id state peer (equal id current))))
            (push rule rules))
          (when (seq-first children)
            (pim-proof--insert-fold id folded)
            (when (and folded (gethash id path))
              (insert (propertize (concat "  ▶ " (plist-get latest :label))
                                  'face 'font-lock-keyword-face))))
          (insert "\n")
          (unless folded
            (if (= (length children) 1)
                (push (list (seq-first children) indent "│ " indent) pending)
              (cl-loop for i downfrom (1- (length children)) to 0
                       for last = (= i (1- (length children)))
                       do (push (list (seq-elt children i) indent (if last "└─ " "├─ ")
                                      (concat indent (if last "   " "│  ")))
                                pending)))))))
    rules))

(defun pim-proof--insert-branches (steps latest)
  (let* ((index (pim-proof--tree-index steps))
         (rules (when (car index) (pim-proof--insert-tree index latest))))
    (unless (car index)
      (pim-proof--tree-row nil latest nil (pim-session-live-p pim-session))
      (insert "\n"))
    ;; Keep a prompt line for commands outside the tree, e.g. undo or
    ;; an unsuccessful rule. Older servers may lack display ids entirely.
    (when (and (pim-session-live-p pim-session) (not pim-proof--show-commands))
      (dolist (step (reverse (seq-take steps (if (car index) 1 3))))
        (unless (or (equal (car step) "Initial state")
                    (seq-some (lambda (rule) (string-equal-ignore-case (car step) rule)) rules))
          (insert (propertize "Rule? " 'face 'shadow)
                  (pim-proof--short-rule (car step)) "\n"))))
    (when pim-proof--show-commands
      (insert "\n")
      (pim-proof--insert-commands steps))))

(defun pim-proof--insert-body (session)
  (let* ((steps (pim-session-steps session))
         (latest (pim-proof--latest session))
         (status (pim-session-status session))
         (active (eq status 'active)))
    (insert (propertize (replace-regexp-in-string
                         ".*#\\([^#]+\\)#\\([^#]+\\)\\'" "\\1.\\2"
                         (file-name-nondirectory (pim-session-reference session)))
                        'face 'bold)
            "  " (propertize (symbol-name status)
                             'face (pcase status ('proved 'success)
                                          ('lost 'error) (_ 'font-lock-type-face))) "\n")
    (when-let ((problem (pim-session-problem session)))
      (insert (propertize problem 'face 'error) "\n"))
    (when latest
      (pim-proof--button (if (eq (pim-proof--visible-state) 'current) "▾ Sequent" "▸ Sequent")
                         #'pim-proof-toggle-sequent)
      (insert "  ")
      (pim-proof--button (if pim-proof--show-commands "▾ Commands" "▸ Commands")
                         #'pim-proof-toggle-transcript)
      (when (pim-proof--script-available-p)
        (insert "  ")
        (pim-proof--button (if (eq pim-proof--view 'script) "▾ Script" "▸ Script")
                           #'pim-proof-toggle-script))
      (insert "\n\n")
      (if (eq pim-proof--view 'script)
          (insert (or pim-proof--script
                      (and pim-proof--script-error (propertize pim-proof--script-error 'face 'error))
                      "Loading script…") "\n")
        (pim-proof--insert-branches steps latest))
      (when (and active (cdr steps))
        (when-let ((line (seq-find (lambda (text)
                                     (string-match-p
                                      "error\\|failed\\|not found\\|not a \\|no change\\|illegal\\|unknown"
                                      text))
                                   (pim-proof--feedback latest))))
          (insert (propertize line 'face 'warning) "\n")))
      ;; Keep feedback above the sequent and the prompt immediately below it.
      (when-let ((visible (pim-proof--visible-state)))
        (let ((state (if (eq visible 'current) latest visible)))
          (insert "\n")
          (when (and pim-proof--show-commands (not (eq visible 'current)))
            (seq-doseq (line (pim-proof--feedback state))
              (insert (propertize line 'face 'font-lock-comment-face) "\n")))
          (if (plist-member state :sequent)
              (pim-proof--insert-state state)
            (insert "Loading sequent…\n")))))
    (when-let ((cmd (pim-session-command session)))
      (insert "Rule? " cmd "\n"))))

(defun pim-proof--render (session)
  (when (buffer-live-p (pim-session-buffer session))
    (with-current-buffer (pim-session-buffer session)
      (let ((inhibit-read-only t)
            (offset (pim-proof--reset-input pim-proof-mode-map)))
        (erase-buffer)
        (setq-local header-line-format
                    (if (eq (pim-session-status session) 'active)
                        " RET submit   M-p/M-n recall   C-c C-s sequent   C-c C-l commands   C-c C-q end"
                      " l commands   C-c C-p script   b proofs   q hide"))
        (pim-proof--insert-body session)
        (if (eq (pim-session-status session) 'active)
            (pim-proof--start-input session pim-proof-input-map offset)
          (goto-char (point-min)))
        (set-buffer-modified-p nil))))
  (run-hook-with-args 'pim-proof-update-hook session))

(defun pim-proof--failed (session reason)
  ;; The server may have executed a command before losing the reply.
  (when (pim-session-live-p session)
    (setf (pim-session-status session) 'lost
          (pim-session-problem session) reason)
    (pim-log "%s: %s" (pim-session-reference session) reason)
    (pim-rpc-close (pim-session-rpc session))
    (pim-proof--render session)))

(defun pim-proof--status (session rows)
  ;; Node flags such as "!" can refer to only one closed subgoal.
  (let* ((row (seq-find (lambda (item) (equal (plist-get item :proof-id)
                                             (pim-session-id session))) rows))
         (status (pcase (plist-get row :status)
                   ("active" 'active) ("proved" 'proved) ("quit" 'quit))))
    (if (not status)
        (pim-proof--failed session (format "Unknown session status: %S" rows))
      (setf (pim-session-status session) status
            (pim-session-command session) nil)
      (unless (eq status 'active)
        (when (buffer-live-p (pim-session-buffer session))
          (with-current-buffer (pim-session-buffer session)
            (setq pim-proof--collapsed t pim-proof--view nil)
            ;; Cache the terminal script while the originating server is
            ;; available. Another attempt may later prove the same formula.
            (pim-proof--fetch-script)))
        (pim-rpc-close (pim-session-rpc session))
        (run-hook-with-args 'pim-proof-finished-hook session))
      (pim-proof--render session)
      (pim-proof--refresh-context session))))

(defun pim-proof--receive (session states)
  (let ((id (and (vectorp states) (> (length states) 0)
                 (plist-get (aref states 0) :id))))
    (if (not (and (stringp id)
                  (or (null (pim-session-id session)) (equal id (pim-session-id session)))
                  (seq-every-p (lambda (s) (equal (plist-get s :id) id)) states)))
        (pim-proof--failed session "Missing or inconsistent proof session ID")
      ;; Retain the last known path while a long-running command is busy.
      ;; Invalidate it only when the worker returns a new set of states.
      (when (buffer-live-p (pim-session-buffer session))
        (with-current-buffer (pim-session-buffer session)
          (setq pim-proof--context nil pim-proof--selection nil)))
      (setf (pim-session-id session) id
            (pim-session-status session) 'checking)
      (push (cons (or (pim-session-command session) "Initial state") states)
            (pim-session-steps session))
      (pim-rpc-call (pim-session-rpc session) "prover-status" (vector id)
                    (apply-partially #'pim-proof--status session)
                    (apply-partially #'pim-proof--failed session)))))

(defun pim-proof-command (&optional command)
  "Send COMMAND to this proof or submit the editable rule interactively."
  (interactive)
  (if command
      (with-current-buffer (pim-session-buffer (pim-proof--owner))
        (pim-proof--send command))
    (pim-proof-submit)))

(defun pim-proof--send (command)
  (unless (and pim-session (eq (pim-session-status pim-session) 'active))
    (user-error "This proof is not ready for a command"))
  (when (string-empty-p (string-trim command)) (user-error "Empty proof command"))
  (let ((session pim-session))
    (when (eq pim-proof--view 'script) (setq pim-proof--view nil))
    (setq pim-proof--script nil pim-proof--script-pending nil pim-proof--script-error nil
          pim-proof--show-commands nil pim-proof--selection nil
          pim-proof--recall 0)
    (setf (pim-session-status session) 'running
          (pim-session-command session) command)
    (pim-proof--render session)
    (pim-rpc-call (pim-session-rpc session) "proof-command"
                  (vector (pim-session-id session) command)
                  (apply-partially #'pim-proof--receive session)
                  (apply-partially #'pim-proof--failed session))))

(defun pim-proof-interrupt ()
  "Request an interrupt for only this running proof.
The original command remains pending until PVS answers."
  (interactive)
  (unless (eq (pim-session-status pim-session) 'running)
    (user-error "No proof step running"))
  (pim-rpc-call (pim-session-control pim-session) "interrupt-proof"
                (vector (pim-session-id pim-session))
                (lambda (_) (message "Interrupt requested, waiting for PVS"))
                (lambda (why) (message "Interrupt request failed: %s" why))))

(defun pim-proof-quit ()
  "End this proof session, leaving the buffer available for review."
  (interactive)
  (pim-proof-command "(quit)"))

(defun pim-proof--allow-kill ()
  (cond
   ((not (pim-session-live-p pim-session)) t)
   ((eq (pim-session-status pim-session) 'active)
    (when (yes-or-no-p "Quit this PVS proof and kill its buffer? ")
      (pim-proof-quit)
      t))
   (t (message "PVS is busy. Use q to hide this buffer") nil)))

(defvar pim-proof-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'pim-proof-submit)
    (define-key map (kbd "u") (lambda () (interactive) (pim-proof-command "(undo)")))
    (define-key map (kbd "s") (lambda () (interactive) (pim-proof-command "(split)")))
    (define-key map (kbd "g") (lambda () (interactive) (pim-proof-command "(grind)")))
    (define-key map (kbd "h") #'pim-proof-toggle-hidden)
    (define-key map (kbd "l") #'pim-proof-toggle-transcript)
    (define-key map (kbd "b") #'pim-switch-proof)
    (define-key map (kbd "C-c C-c") #'pim-proof-interrupt)
    (define-key map (kbd "C-c C-q") #'pim-proof-quit)
    map))

;; Keep these controls available after the editable prompt goes away,
;; including in buffers that predate a hot reload.
(define-key pim-proof-mode-map (kbd "C-c C-p") #'pim-proof-toggle-script)
(define-key pim-proof-mode-map (kbd "C-c C-l") #'pim-proof-toggle-transcript)

(easy-menu-define pim-proof-menu pim-proof-mode-map "PVS proof commands"
  '("PVS Proof"
    ["Submit rule" pim-proof-submit (eq (pim-session-status pim-session) 'active)]
    ["Interrupt step" pim-proof-interrupt (eq (pim-session-status pim-session) 'running)]
    ["End proof" pim-proof-quit (eq (pim-session-status pim-session) 'active)]
    "---"
    ["Hidden formulas" pim-proof-toggle-hidden :style toggle :selected pim-proof--hidden]
    ["Commands" pim-proof-toggle-transcript :style toggle :selected pim-proof--show-commands]
    ["Script" pim-proof-toggle-script :enable (pim-proof--script-available-p)
     :style toggle :selected (eq pim-proof--view 'script)]
    ["Switch proof…" pim-switch-proof t]
    ["Event log" pim-show-log t]))

(define-derived-mode pim-proof-mode special-mode "PIM Proof"
  "Inspect one native PVS proof session and send commands with RET.
\\{pim-proof-mode-map}"
  (set-syntax-table emacs-lisp-mode-syntax-table)
  (setq-local truncate-lines nil)
  (setq-local truncate-partial-width-windows nil)
  (add-hook 'kill-buffer-query-functions #'pim-proof--allow-kill nil t)
  (add-hook 'kill-buffer-hook
            (lambda () (setq pim-sessions (delq pim-session pim-sessions))) nil t))

(defun pim-proof-open (control reference)
  "Start an independent proof of REFERENCE on CONTROL's server.
WebSocket requests block their server-side dispatcher, so each proof
gets a separate connection even when proving the same declaration."
  (let* ((buf (generate-new-buffer (format "*PIM %s*" (file-name-nondirectory reference))))
         (session (make-pim-session :buffer buf :control control :reference reference)))
    (with-current-buffer buf
      (pim-proof-mode)
      (setq pim-session session))
    (push session pim-sessions)
    (pim-proof--render session)
    (funcall pim-proof-display-function buf)
    (setf (pim-session-rpc session)
          (pim-rpc-open
           (pim-rpc-url control)
           (lambda (rpc)
             (setf (pim-session-rpc session) rpc)
             (pim-rpc-call rpc "prove-formula" (vector reference)
                           (apply-partially #'pim-proof--receive session)
                           (apply-partially #'pim-proof--failed session)))
           (lambda (_rpc why) (pim-proof--failed session why))))
    session))

(provide 'pim-proof)
;;; pim-proof.el ends here
