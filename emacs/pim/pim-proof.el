;;; pim-proof.el --- Independent PVS proof buffers -*- lexical-binding: t; -*-

(require 'pim-rpc)
(require 'pim-render)
(require 'seq)

(cl-defstruct pim-session
  buffer control rpc reference id (status 'opening) command problem steps)

(defvar pim-proof-update-hook nil
  "Functions called with the session after rendering a proof.")
(defvar pim-proof-display-function #'pop-to-buffer
  "Function used to display a new proof buffer.")

(defvar pim-sessions nil "Proof attempts known to this Emacs instance.")
(defvar-local pim-session nil "Session owned by this proof buffer.")
(defvar-local pim-proof--hidden nil)
(defvar-local pim-proof--transcript nil)
(defvar pim-proof-command-history nil)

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

(defun pim-proof--insert-side (formulas)
  (seq-doseq (formula formulas)
    (let ((changed (member (plist-get formula :changed) '(t "true"))))
      (insert (propertize
               (format (if changed "{%s}" "[%s]")
                       (mapconcat (lambda (x) (format "%s" x))
                                  (plist-get formula :labels) ", "))
               'face (if changed 'font-lock-keyword-face 'shadow))
              "  " (pim-render-pvs (plist-get formula :formula)) "\n"))))

(defun pim-proof--insert-state (state)
  (let* ((seq (plist-get state :sequent))
         (hidden-left (plist-get seq :hidden-antecedents))
         (hidden-right (plist-get seq :hidden-succedents))
         (count (+ (length hidden-left) (length hidden-right))))
    (insert (propertize (or (plist-get state :label) "Goal") 'face 'bold) "\n")
    (pim-proof--insert-side (plist-get seq :antecedents))
    (insert (propertize "  |-------\n" 'face 'shadow))
    (pim-proof--insert-side (plist-get seq :succedents))
    (when (> count 0)
      (insert (propertize (format "\nHidden formulas (%d)  [h]\n" count)
                          'face 'shadow))
      (when pim-proof--hidden
        (pim-proof--insert-side hidden-left)
        (pim-proof--insert-side hidden-right)))
    (seq-doseq (text (plist-get state :commentary))
      ;; PVS includes a plain-text copy of the sequent in commentary.
      (when (and (stringp text)
                 (or pim-proof--transcript (not (string-match-p "|-------" text))))
        (insert "\n" (propertize text 'face 'font-lock-comment-face) "\n")))))

(defun pim-proof--render (session)
  (when (buffer-live-p (pim-session-buffer session))
    (with-current-buffer (pim-session-buffer session)
      (let* ((inhibit-read-only t)
             (steps (pim-session-steps session))
             (status (pim-session-status session)))
        (erase-buffer)
        (insert (propertize (pim-session-reference session) 'face 'bold)
                "\n" (or (pim-session-id session) "Starting") "  ·  "
                (propertize (symbol-name status)
                            'face (pcase status ('proved 'success)
                                         ('lost 'error) (_ 'font-lock-type-face)))
                (if-let ((cmd (pim-session-command session))) (concat "  " cmd) "")
                "\n\n")
        (when-let ((problem (pim-session-problem session)))
          (insert (propertize problem 'face 'error) "\n\n"))
        (cond
         (pim-proof--transcript
          (dolist (step (reverse steps))
            (insert (propertize (concat "▶ " (car step) "\n") 'face 'bold))
            (seq-do #'pim-proof--insert-state (cdr step))
            (insert "\n")))
         (steps
          (insert (propertize (caar steps) 'face 'shadow) "\n\n")
          (pim-proof--insert-state (seq-elt (cdar steps) (1- (length (cdar steps)))))))
        (goto-char (point-min))
        (set-buffer-modified-p nil))))
  (run-hook-with-args 'pim-proof-update-hook session))

(defun pim-proof-toggle-hidden ()
  "Toggle hidden formulas in this view."
  (interactive)
  (setq pim-proof--hidden (not pim-proof--hidden))
  (pim-proof--render pim-session))

(defun pim-proof-toggle-transcript ()
  "Toggle all returned proof states and commentary."
  (interactive)
  (setq pim-proof--transcript (not pim-proof--transcript))
  (pim-proof--render pim-session))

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
      (unless (eq status 'active) (pim-rpc-close (pim-session-rpc session)))
      (pim-proof--render session))))

(defun pim-proof--receive (session states)
  (let ((id (and (vectorp states) (> (length states) 0)
                 (plist-get (aref states 0) :id))))
    (if (not (and (stringp id)
                  (or (null (pim-session-id session)) (equal id (pim-session-id session)))
                  (seq-every-p (lambda (s) (equal (plist-get s :id) id)) states)))
        (pim-proof--failed session "Missing or inconsistent proof session ID")
      (setf (pim-session-id session) id
            (pim-session-status session) 'checking)
      (push (cons (or (pim-session-command session) "Initial state") states)
            (pim-session-steps session))
      (pim-rpc-call (pim-session-rpc session) "prover-status" (vector id)
                    (apply-partially #'pim-proof--status session)
                    (apply-partially #'pim-proof--failed session)))))

(defun pim-proof-command (command)
  "Send COMMAND to this buffer's proof.  Only one step can be pending."
  (interactive (list (read-string "Rule? " nil 'pim-proof-command-history)))
  (unless (and pim-session (eq (pim-session-status pim-session) 'active))
    (user-error "This proof is not ready for a command"))
  (when (string-empty-p (string-trim command)) (user-error "Empty proof command"))
  (let ((session pim-session))
    (setq pim-proof--transcript nil)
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
    (define-key map (kbd "RET") #'pim-proof-command)
    (define-key map (kbd "u") (lambda () (interactive) (pim-proof-command "(undo)")))
    (define-key map (kbd "s") (lambda () (interactive) (pim-proof-command "(split)")))
    (define-key map (kbd "g") (lambda () (interactive) (pim-proof-command "(grind)")))
    (define-key map (kbd "h") #'pim-proof-toggle-hidden)
    (define-key map (kbd "l") #'pim-proof-toggle-transcript)
    (define-key map (kbd "b") #'pim-switch-proof)
    (define-key map (kbd "C-c C-c") #'pim-proof-interrupt)
    (define-key map (kbd "C-c C-q") #'pim-proof-quit)
    map))

(easy-menu-define pim-proof-menu pim-proof-mode-map "PVS proof commands"
  '("PVS Proof"
    ["Send command…" pim-proof-command (eq (pim-session-status pim-session) 'active)]
    ["Interrupt step" pim-proof-interrupt (eq (pim-session-status pim-session) 'running)]
    ["End proof" pim-proof-quit (eq (pim-session-status pim-session) 'active)]
    "---"
    ["Hidden formulas" pim-proof-toggle-hidden :style toggle :selected pim-proof--hidden]
    ["Full transcript" pim-proof-toggle-transcript :style toggle :selected pim-proof--transcript]
    ["Switch proof…" pim-switch-proof t]
    ["Event log" pim-show-log t]))

(define-derived-mode pim-proof-mode special-mode "PIM Proof"
  "Inspect one native PVS proof session and send commands with RET.
\\{pim-proof-mode-map}"
  (setq-local header-line-format
              " RET rule   s split   g grind   u undo   h hidden   l history   b proofs   C-c C-q end")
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
