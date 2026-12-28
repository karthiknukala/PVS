;;; pvs-interaction-mode.el --- Edit PVS and run threaded proofs -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "28.1") (websocket "1.16"))
;; Version: 0.1
;; Keywords: languages, tools

;;; Commentary:
;; Add emacs/pim to load-path and load this file.  In a saved specification
;; enable pvs-interaction-mode and use pim-start or pim-connect.  No ILISP or
;; automatic file associations are installed.

;;; Code:

(require 'pim-server)

(defvar-local pim--formulas nil "Qualified formula names and source ranges.")
(defvar-local pim--checked nil "Connection, file and text version of the index.")
(defvar-local pim--checking nil)
(defvar-local pim--force-reparse nil
  "Request fresh source positions when PVS cannot detect a same-second save.")
(defvar-local pim--theories nil "Last successful typecheck response.")
(defvar-local pim--check-error nil "Latest typecheck error for this source version.")
(defvar pim-typecheck-hook nil "Hook run in the source when a typecheck finishes.")

(defun pim--source-version ()
  (list pim--control buffer-file-name (buffer-chars-modified-tick)))

(defun pim--saved-source ()
  (unless (and buffer-file-name (not (file-remote-p buffer-file-name))
               (string-suffix-p ".pvs" buffer-file-name)
               (file-readable-p buffer-file-name))
    (user-error "Visit a local .pvs file first"))
  (when (buffer-modified-p) (user-error "Save the specification first"))
  (unless (verify-visited-file-modtime (current-buffer))
    (user-error "The file has changed on disk. Revert it first"))
  buffer-file-name)

(defun pim--formula-index (theories)
  "Collect provable declarations from the PVS typecheck result THEORIES."
  (let (index)
    (seq-doseq (theory theories)
      (seq-doseq (decl (plist-get theory :decls))
        (when (and (equal (plist-get decl :kind) "formula")
                   (eq (plist-get decl :provable) t))
          (push (cons (concat (plist-get theory :id) "#" (plist-get decl :id))
                      (plist-get decl :place))
                index))))
    (nreverse index)))

(defun pim--typecheck (continuation)
  (let ((rpc (pim--control))
        (file (pim--saved-source))
        (source (current-buffer))
        (version (pim--source-version)))
    (when pim--checking (user-error "Already typechecking this buffer"))
    (setq pim--checked nil pim--checking t pim--check-error nil pim--theories nil)
    (message "Typechecking %s…" (file-name-nondirectory file))
    ;; The optional second argument is written to disk by the PVS server.
    ;; A forced parse skips this slot with JSON null. Never upload buffer text.
    (pim-rpc-call
     rpc "typecheck" (if pim--force-reparse (vector file :null t) (vector file))
     (lambda (theories)
       (when (buffer-live-p source)
         (with-current-buffer source
           (setq pim--checking nil)
           (if (not (and (equal version (pim--source-version))
                         (verify-visited-file-modtime source)))
               (pim--report "Source changed. Discarded the typecheck result")
             (setq pim--formulas (pim--formula-index theories)
                   pim--theories theories pim--checked version pim--force-reparse nil)
             (message "Checked %s · %d theories · %d provable formulas"
                      (file-name-nondirectory file) (length theories) (length pim--formulas))
             (when continuation (funcall continuation)))
           (run-hooks 'pim-typecheck-hook))))
     (lambda (why)
       (when (buffer-live-p source)
         (with-current-buffer source
           (setq pim--checking nil)
           (when (equal version (pim--source-version))
             (setq pim--check-error (cons version why)))
           (run-hooks 'pim-typecheck-hook)))
       (pim--report why)))))

(defun pim-typecheck ()
  "Typecheck the saved file asynchronously and index its formulas."
  (interactive)
  (pim--typecheck nil))

(defun pim--formula-at (line column)
  "Find the declaration containing or following LINE and COLUMN."
  (car (seq-find
        (lambda (entry)
          (let ((place (cdr entry)))
            (and (vectorp place) (>= (length place) 4)
                 (or (> (aref place 2) line)
                     (and (= (aref place 2) line) (>= (aref place 3) column))))))
        pim--formulas)))

(defun pim--prove (line column choose)
  (unless pim--formulas (user-error "No provable formulas in this file"))
  (let* ((at-point (pim--formula-at line column))
         (name (if (or choose (not at-point))
                   (completing-read "Theory#formula: " pim--formulas nil t nil nil at-point)
                 at-point)))
    (pim-proof-open (pim--control) (concat (pim--saved-source) "#" name))))

(defun pim-prove (&optional choose)
  "Start a new proof of the formula at or after point.
With a prefix argument CHOOSE a formula from the typechecked declarations."
  (interactive "P")
  (pim--control)
  (pim--saved-source)
  (let ((line (line-number-at-pos nil t))
        (column (- (point) (line-beginning-position))))
    (if (equal pim--checked (pim--source-version))
        (pim--prove line column choose)
      (pim--typecheck
       (lambda ()
         ;; Do not take focus away from another buffer during a slow check.
         (if (eq (current-buffer) (window-buffer (selected-window)))
             (pim--prove line column choose)
           (message "PVS typecheck finished. Return to the source and invoke pim-prove")))))))

(defvar pvs-interaction-mode-syntax-table
  (let ((table (make-syntax-table)))
    (modify-syntax-entry ?% "<" table)
    (modify-syntax-entry ?\n ">" table)
    (modify-syntax-entry ?_ "w" table)
    (modify-syntax-entry ?? "w" table)
    table))

(defconst pim--keywords
  (list
   (cons (regexp-opt
          '("THEORY" "BEGIN" "END" "IMPORTING" "LIBRARY" "TYPE" "VAR" "FUNCTION"
            "RECURSIVE" "MEASURE" "INDUCTIVE" "DATATYPE" "CASES" "OF" "ENDCASES"
            "IF" "THEN" "ELSE" "ENDIF" "LET" "IN" "LAMBDA" "FORALL" "EXISTS"
            "AND" "OR" "NOT" "IMPLIES" "IFF" "AXIOM" "THEOREM" "LEMMA" "FORMULA"
            "COROLLARY" "CONJECTURE" "PROPOSITION" "JUDGEMENT" "TRUE" "FALSE")
          'symbols)
         'font-lock-keyword-face)
   '("^[ \t]*\\(\\sw+\\)[ \t]*:" 1 font-lock-function-name-face)))

(defvar pvs-interaction-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-t") #'pim-typecheck)
    (define-key map (kbd "C-c p") #'pim-prove)
    (define-key map (kbd "C-c C-p C-p") #'pim-prove)
    (define-key map (kbd "C-c b") #'pim-switch-proof)
    (define-key map (kbd "C-c C-s") #'pim-list-sessions)
    (define-key map (kbd "C-c C-l") #'pim-show-log)
    map))

(easy-menu-define pim-menu pvs-interaction-mode-map "PVS interaction"
  '("PVS"
    ["Start local PVS" pim-start (not (or pim--methods (process-live-p pim--server)))]
    ["Connect to server…" pim-connect (not pim--methods)]
    ["Disconnect" pim-disconnect pim--control]
    ["Stop local PVS" pim-stop (process-live-p pim--server)]
    "---"
    ["Typecheck file" pim-typecheck (and pim--methods (not pim--checking))]
    ["Prove at point" pim-prove (and pim--methods (not pim--checking))]
    ["Choose formula…" (pim-prove t) (and pim--methods (not pim--checking))]
    ["Switch proof…" pim-switch-proof pim-sessions]
    ["Server sessions" pim-list-sessions pim--methods]
    ["Event log" pim-show-log t]))

;;;###autoload
(define-derived-mode pvs-interaction-mode prog-mode "PVS Interaction"
  "Standalone PVS source mode for a JSON-RPC server.
Run `pim-start' or `pim-connect' before checking a file.
\\{pvs-interaction-mode-map}"
  (setq-local comment-start "% ")
  (setq-local comment-end "")
  (setq-local comment-start-skip "%+ *")
  (setq-local font-lock-defaults '(pim--keywords nil t))
  (setq-local electric-indent-inhibit t))

(provide 'pvs-interaction-mode)
;;; pvs-interaction-mode.el ends here
