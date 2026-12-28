;;; pim-render.el --- Fontify PVS fragments without activating source mode -*- lexical-binding: t; -*-

;;; Code:

(require 'font-lock)
(require 'subr-x)

(defvar pvs-font-lock-keywords)
(defvar pvs-mode-syntax-table)
(defvar pim--keywords)
(defvar pvs-interaction-mode-syntax-table)

(defconst pim-render--keywords
  (list
   (cons (regexp-opt '("bool" "boolean" "nat" "int" "integer" "real" "rat"
                       "number" "posnat" "nznum" "string") 'symbols)
         'font-lock-type-face)
   (cons (regexp-opt '("FORALL" "EXISTS" "IMPLIES" "IFF" "AND" "OR" "NOT"
                       "AXIOM" "OBLIGATION" "THEOREM" "LEMMA" "LAMBDA") 'symbols)
         'font-lock-keyword-face)
   '("\\_<[0-9]+\\_>" . font-lock-constant-face)
   '("\\(?:/=\\|[<>=+*/-]+\\)" . font-lock-builtin-face)))

(defun pim-render-pvs (text)
  "Return propertized PVS TEXT, keeping the original spelling and line breaks.
Use the host's font-lock rules without running any PVS file or mode hooks."
  (with-temp-buffer
    (set-syntax-table (or (bound-and-true-p pvs-mode-syntax-table)
                          (bound-and-true-p pvs-interaction-mode-syntax-table)
                          (standard-syntax-table)))
    (let ((rules (or (bound-and-true-p pvs-font-lock-keywords)
                     (bound-and-true-p pim--keywords))))
      (setq-local font-lock-defaults
                  (list (append rules pim-render--keywords) nil t)))
    (insert text)
    (font-lock-ensure)
    (buffer-string)))

(defun pim-render-block (text &optional origin)
  "Render PVS TEXT with optional ORIGIN for selection queries.
ORIGIN holds the kind, reference and optional source span.  Only the
actual PVS characters carry it, excluding display padding and controls."
  (unless (string-empty-p (or text ""))
    (let ((start (point)))
      (insert (pim-render-pvs (string-trim-right text)) "\n")
      (when origin (put-text-property start (1- (point)) 'pim-expression origin))
      (add-text-properties start (point) '(line-prefix "  " wrap-prefix "    ")))))

(provide 'pim-render)
;;; pim-render.el ends here
