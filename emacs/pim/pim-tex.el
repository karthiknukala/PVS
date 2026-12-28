;;; pim-tex.el --- LaTeX export and source documentation in PIM -*- lexical-binding: t; -*-

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'pvs-interaction-mode)
(require 'image)

(defvar pim-info--point)
(defvar pim-info--page)
(defvar pim-info-cursor)
(declare-function pim-info--source "pim-panel" ())
(declare-function pim-info--checked-source-p "pim-panel" (source))
(declare-function pim-info--current-theory "pim-panel" (&optional theories))
(declare-function pim-info--declaration-at "pim-panel" (theory line column))
(declare-function pim-info--live-proof-p "pim-panel" ())
(declare-function pim-info--render "pim-panel" (&optional reset))
(declare-function pim-info--update "pim-panel" (&optional force))
(declare-function pim-info--window "pim-panel" ())
(declare-function pim-info--jump "pim-panel" (file place))
(declare-function pim-info--button "pim-panel" (label action &optional selected))
(declare-function pim-info--cursor-button "pim-panel" ())
(declare-function pim-info-typecheck "pim-panel" ())
(declare-function pim-info-return "pim-panel" ())

;; These are local to the specification.  Draft markers follow edits to
;; earlier declarations and distinguish overloads with the same spelling.
(defvar-local pim-tex--outline nil)
(defvar-local pim-tex--export nil)
(defvar-local pim-tex--pdf nil "Build and viewer state for the most recent export.")
(defvar-local pim-tex--drafts nil)
(cl-defstruct pim-tex--pdf path count (page 1) image view error cancel (zoom 1) (x 0))
(cl-defstruct pim-tex--draft marker label kind original text)

;; Keep the editor between a protected toolbar and an optional preview.
(defvar-local pim-tex--draft nil)
(defvar-local pim-tex--start nil)
(defvar-local pim-tex--end nil "Marker just before the read-only preview, if any.")
(defvar-local pim-tex--display nil)
(defvar-local pim-tex--page-width nil)
(defvar-local pim-tex--preview nil)

(defun pim-tex--export (source method theory)
  "Export a saved specification with the stock PVS METHOD."
  (unless (pim-info--checked-source-p source)
    (user-error "Save and typecheck this specification first"))
  (unless (seq-contains-p pim--methods method)
    (user-error "This PVS server does not provide %s" method))
  (with-current-buffer source
    (when (eq pim-tex--export 'pending) (user-error "Export in progress"))
    (let* ((file (pim--saved-source))
           (ref (if theory (concat file "#" theory) file))
           (finish
            (lambda (result)
              (when (buffer-live-p source)
                (with-current-buffer source
                  (setq pim-tex--export result)
                  (when (and (eq source (pim-info--source)) (eq pim-info--page 'presentation))
                    (pim-info--render)))))))
      (pim-tex--cancel-pdf)
      (setq pim-tex--export 'pending pim-tex--pdf nil)
      (pim-info--render)
      ;; The optional content argument of latex-pvs-file overwrites the file.
      (pim-rpc-call
       (pim--control) method (vector ref)
       (lambda (reply)
         (if-let ((path (plist-get reply :main-file)))
             (funcall finish (list :file (replace-regexp-in-string "/+" "/" path)))
           (funcall finish "PVS returned no LaTeX file.")))
       finish))))

(defun pim-tex--insert-export (source theory)
  (let ((result (buffer-local-value 'pim-tex--export source)))
    (insert (propertize "LaTeX export" 'face 'pim-info-label)
            "  " (file-name-nondirectory (buffer-file-name source))
            (if theory (concat "  ·  " theory) "") "\n")
    (when theory
      (pim-info--button "Theory" (lambda () (pim-tex--export source "latex-theory" theory))))
    (pim-info--button "File" (lambda () (pim-tex--export source "latex-pvs-file" nil)))
    (when theory
      (pim-info--button "Import chain"
                        (lambda () (pim-tex--export source "latex-importchain" theory))))
    (insert "\n")
    (cond ((eq result 'pending) (insert (propertize "Exporting…" 'face 'shadow) "\n"))
          ((stringp result) (insert (propertize result 'face 'error) "\n"))
          ((plist-get result :file)
           (let ((path (plist-get result :file)))
             (pim-info--button (concat "Open " (file-name-nondirectory path) " ↗")
                               (lambda () (pim-info--jump path [1 0])))
             (pim-tex--insert-build source path))))))

(defun pim-tex--position (place &optional end)
  "Translate a checked PVS PLACE into an absolute source position."
  (save-excursion
    (goto-char (point-min))
    (unless (zerop (forward-line (1- (aref place (if end 2 0)))))
      (user-error "Stale PVS line, recheck the source"))
    (let ((pos (+ (point) (aref place (if end 3 1)))))
      (when (> pos (line-end-position)) (user-error "Stale PVS column, recheck the source"))
      pos)))

(defun pim-tex--target (theory)
  "Identify the written declaration at point, or THEORY's name."
  (let* ((id (plist-get theory :id))
         (span (plist-get theory :place))
         (line (line-number-at-pos))
         (column (- (max (point) (save-excursion (back-to-indentation) (point)))
                    (line-beginning-position)))
         (decl (pim-info--declaration-at theory line column)))
    (cond (decl (list (pim-tex--position (plist-get decl :place))
                      'declaration (concat id " · " (plist-get decl :id))))
          ((and span (= line (aref span 0))
                (<= (aref span 1) column (+ (aref span 1) (length id))))
           (list (pim-tex--position span) 'theory (concat id " · theory"))))))

(defun pim-tex--after-begin (limit)
  "Find the first body line, skipping strings and PVS comments up to LIMIT."
  (let ((case-fold-search t) found)
    (while (and (not found)
                (re-search-forward "%[^\n]*\\|\"\\(?:\\\\.\\|[^\"\\\\]\\)*\"\\|\\_<BEGIN\\_>"
                                   limit t))
      (setq found (string-equal (upcase (match-string 0)) "BEGIN")))
    (unless found (user-error "Cannot locate the theory's BEGIN"))
    (skip-chars-forward " \t")
    (when (or (eolp) (eq (char-after) ?%)) (forward-line 1))))

;; All payload lines have a distinct prefix.  Even a TeX comment that
;; looks exactly like our end marker round-trips as ordinary text.
(defconst pim-tex--open "[ \t]*% @tex \\(theory\\|declaration\\)[ \t]*$")
(defconst pim-tex--line "[ \t]*% |\\(?: \\(.*\\)\\)?$")
(defconst pim-tex--close "[ \t]*% @endtex[ \t]*$")

(defun pim-tex--block (theory pos kind)
  "Return (START END INDENT INLINE TEXT) for the managed comment at POS.
Theory comments start after BEGIN.  Declaration comments end immediately
above their declaration.  Only replace a complete block of the right KIND."
  (save-excursion
    (goto-char pos)
    (let* ((case-fold-search nil)
           (is-theory (eq kind 'theory))
           (indent (buffer-substring-no-properties (line-beginning-position)
                                                   (progn (back-to-indentation) (point)))))
      (goto-char pos)
      (if is-theory
          (progn (pim-tex--after-begin (pim-tex--position (plist-get theory :place) t))
                 (setq indent (concat indent "  ")))
        (when (= pos (+ (line-beginning-position) (length indent))) (beginning-of-line)))
      (let ((anchor (point)) (inline (not (bolp))) lines)
        (when (and (not inline) (not is-theory)
                   (zerop (forward-line -1)) (looking-at pim-tex--close))
          (while (and (zerop (forward-line -1)) (looking-at pim-tex--line))))
        (if (and (not inline) (looking-at pim-tex--open)
                 (equal (match-string 1) (symbol-name kind)))
            (let ((start (point)))
              (forward-line 1)
              (while (looking-at pim-tex--line)
                (push (or (match-string-no-properties 1) "") lines)
                (forward-line 1))
              (unless (and (looking-at pim-tex--close) (zerop (forward-line 1))
                           (or is-theory (= anchor (point))))
                (user-error "Incomplete TeX block, check the source"))
              (list start (point) indent nil (string-join (nreverse lines) "\n")))
          (list anchor anchor indent inline ""))))))

(defun pim-tex--encode (kind indent text)
  (if (string-empty-p text) ""
    (concat indent "% @tex " (symbol-name kind) "\n"
            (mapconcat (lambda (line)
                         (concat indent "% |" (unless (string-empty-p line) (concat " " line))))
                       (split-string text "\n" nil) "\n")
            "\n" indent "% @endtex\n")))

(defun pim-tex--theory ()
  (when (vectorp pim-tex--outline)
    (let ((id (pim-info--current-theory pim-tex--outline)))
      (seq-find (lambda (row) (equal id (plist-get row :id))) pim-tex--outline))))

(defun pim-tex--find-draft (theory)
  (when-let ((target (pim-tex--target theory)))
    (pcase-let ((`(,pos ,kind ,label) target))
      (or (seq-find (lambda (draft)
                      (and (equal pos (marker-position (pim-tex--draft-marker draft)))
                           (eq kind (pim-tex--draft-kind draft))
                           (equal label (pim-tex--draft-label draft))))
                    pim-tex--drafts)
          (let ((text (nth 4 (pim-tex--block theory pos kind))))
            (make-pim-tex--draft :marker (copy-marker pos t) :kind kind
                                 :label label :original text :text text))))))

(defun pim-tex-save ()
  "Save the current draft as a PVS comment and refresh the source index."
  (interactive)
  (let* ((draft (or pim-tex--draft (user-error "No TeX editor here")))
         (source (marker-buffer (pim-tex--draft-marker draft)))
         (text (pim-tex--draft-text draft)))
    (unless (and pim-info-cursor (pim-info--checked-source-p source))
      (user-error "Source changed.  Save and typecheck it first"))
    (with-current-buffer source
      (pim--saved-source)
      (barf-if-buffer-read-only)
      (when (pim-info--live-proof-p) (user-error "Finish proofs of this file first"))
      (save-restriction
        (widen)
        (save-excursion
          (goto-char pim-info--point)
          (let* ((theory (pim-tex--theory))
                 (target (and theory (pim-tex--target theory)))
                 (kind (pim-tex--draft-kind draft))
                 (old-time (time-convert (visited-file-modtime) 'integer)))
            (unless (equal target (list (marker-position (pim-tex--draft-marker draft))
                                        kind (pim-tex--draft-label draft)))
              (user-error "Cursor moved.  Return to %s" (pim-tex--draft-label draft)))
            (pcase-let ((`(,beg ,end ,indent ,inline ,original)
                         (pim-tex--block theory (car target) kind)))
              (unless (equal original (pim-tex--draft-original draft))
                (user-error "Comment changed in source.  Revert the draft before saving"))
              (unless (equal text original)
                (atomic-change-group
                  (delete-region beg end)
                  (goto-char beg)
                  (insert-before-markers (if inline "\n" "")
                                         (pim-tex--encode kind indent text)
                                         (if inline indent ""))
                  (save-buffer)
                  (when (buffer-modified-p) (user-error "Source was not saved")))
                ;; PVS caches declaration spans by whole-second file date.
                ;; Two quick saves can otherwise attach a note to a later row.
                (setq pim--force-reparse (= old-time (time-convert (visited-file-modtime) 'integer))
                      pim-tex--drafts (delq draft pim-tex--drafts))
                (message "Saved TeX for %s" (pim-tex--draft-label draft)))))))
      (pim-info--update t))))

;;; Optional, local preview.  Never execute TeX on navigation or on save.

(defun pim-tex--program (name)
  (or (executable-find name)
      (cl-loop for dir in '("/Library/TeX/texbin" "/opt/homebrew/bin" "/usr/local/bin")
               for path = (expand-file-name name dir)
               when (file-executable-p path) return path)))

(defun pim-tex--document (text)
  "Wrap TEXT as a body fragment unless it supplies its own document."
  (if (string-match-p "^[ \t]*\\\\document\\(?:class\\|style\\)\\b" text)
      text
    (concat "\\documentclass[11pt]{article}\n\\usepackage{amsmath,amssymb}\n"
            "\\pagestyle{empty}\n\\setlength{\\textwidth}{26em}\n"
            "\\setlength{\\parindent}{0pt}\n\\setlength{\\parskip}{.5em}\n"
            "\\begin{document}\n" text "\n\\end{document}\n")))

(defun pim-tex--read-pages (directory)
  (let* ((files (directory-files directory t "\\`page-[0-9]+\\.png\\'"))
         (size 0))
    (unless files (error "TeX produced no pages"))
    (mapcar (lambda (file)
              (cl-incf size (file-attribute-size (file-attributes file)))
              (when (or (file-symlink-p file) (> size (* 32 1024 1024)))
                (error "Invalid or too large a preview"))
              (with-temp-buffer
                (set-buffer-multibyte nil)
                (insert-file-contents-literally file)
                (buffer-string)))
            (sort files #'string-version-lessp))))

(defun pim-tex--run (dir commands read-result done &optional project)
  "Run COMMANDS in order, then pass READ-RESULT's value or an error to DONE.
DIR is the disposable build directory.  Only exported documents need to
run in PROJECT to resolve relative inputs and the installed PVS stylesheet.
Return a function that cancels the job without invoking DONE."
  (let ((log (generate-new-buffer " *PIM TeX*"))
        proc timer)
    (cl-labels
        ((finish (result)
           (when (buffer-live-p log)
             (when timer (cancel-timer timer))
             (when (and proc (process-live-p proc))
               (set-process-sentinel proc #'ignore)
               (delete-process proc))
             (kill-buffer log)
             (delete-directory dir t)
             (when result (funcall done result))))
         (failure ()
           (with-current-buffer log
             (goto-char (point-min))
             (cond ((re-search-forward "^\\(?:.*\\.\\(?:tex\\|sty\\):[0-9]+:\\|!\\|dvipng:\\|Error:\\).*" nil t)
                    (match-string-no-properties 0))
                   ((zerop (buffer-size)) "TeX or page conversion failed")
                   (t (string-trim (buffer-substring-no-properties
                                    (max (point-min) (- (point-max) 250)) (point-max)))))))
         (run ()
           (let ((default-directory (file-name-as-directory (or project dir)))
                 (process-environment (copy-sequence process-environment)))
             (unless project (setenv "openin_any" "p"))
             (setenv "openout_any" "p")
             (setenv "shell_escape" "f")
             (setq proc
                   (make-process
                    :name "pim-tex" :buffer log :command (pop commands) :noquery t
                    :connection-type 'pipe
                    :sentinel
                    (lambda (child _event)
                      (when (memq (process-status child) '(exit signal))
                        (let ((result
                               (condition-case err
                                   (cond ((not (zerop (process-exit-status child))) (failure))
                                         (commands (run) nil)
                                         (t (funcall read-result dir)))
                                 (error (error-message-string err)))))
                          (when result (finish result))))))))))
      (condition-case err
          (progn
            (setq timer (run-at-time (if project 120 25) nil
                                     (lambda () (finish "TeX or page conversion timed out"))))
            (run))
        (error (finish nil) (signal (car err) (cdr err))))
      (lambda () (finish nil)))))

(defun pim-tex--compile (text latex dvipng done)
  "Render TEXT with LATEX then DVIPNG.  Call DONE with PNG data or an error."
  (let ((dir (make-temp-file "pim-tex-" t))
        (coding-system-for-write 'utf-8-unix))
    (condition-case err
        (with-temp-file (expand-file-name "preview.tex" dir)
          (insert (pim-tex--document text)))
      (error (delete-directory dir t) (signal (car err) (cdr err))))
    (pim-tex--run
     dir (list (list latex "-no-shell-escape" "-interaction=nonstopmode"
                     "-halt-on-error" "-file-line-error" "preview.tex")
               (list dvipng "--nogs" "--norawps" "-D" "150" "-T" "tight"
                     "-bg" "White" "-fg" "Black" "-o" "page-%d.png" "preview.dvi"))
     #'pim-tex--read-pages done)))

(defun pim-tex--images (pages)
  "Fit PAGES to the panel, slicing tall pages so Emacs can scroll them."
  (let* ((window (pim-info--window))
         (width (max 1 (- (window-body-width window t) 12))))
    (with-temp-buffer
      (dolist (png pages)
        (let* ((image (create-image png 'png t :max-width width :scale 1))
               (height (cdr (image-size image t (window-frame window)))))
          (insert-sliced-image image " " nil (max 1 (ceiling height 32)) 1)
          (insert "\n")))
      (buffer-string))))

(defvar-local pim-tex--cancel nil)

(defun pim-tex--cancel-preview ()
  (when pim-tex--cancel
    (funcall pim-tex--cancel)
    (setq pim-tex--cancel nil)))

(defun pim-tex--update-display ()
  ;; Real lines below the input let Emacs scroll through tall pages.  All
  ;; undo positions within the editor stay valid when the preview changes.
  (when (and pim-tex--draft (overlayp pim-tex--display))
    (let* ((text (pim-tex--draft-text pim-tex--draft))
           (dirty (not (equal text (pim-tex--draft-original pim-tex--draft))))
           (preview (and (equal text (car pim-tex--preview)) (cdr pim-tex--preview))))
      (overlay-put pim-tex--display 'before-string
                   (when dirty
                     (propertize (if (string-empty-p text) "Save to remove this comment.\n" "● ")
                                 'help-echo "Unsaved draft" 'face 'pim-info-label)))
      (when (or preview pim-tex--end)
        (with-silent-modifications
          (save-excursion
            (when pim-tex--end
              (delete-region pim-tex--end (point-max))
              (setq pim-tex--end nil))
            (when preview
              (let ((end (point-max)))
                (goto-char end)
                (insert "\n" preview)
                (add-text-properties end (point) '(read-only t field preview))
                (setq pim-tex--end (copy-marker end t))))))))))

(defun pim-tex-preview ()
  "Run local LaTeX explicitly on the current TeX draft and display it in PIM."
  (interactive)
  (unless pim-tex--draft (user-error "No TeX editor here"))
  (let* ((text (pim-tex--draft-text pim-tex--draft))
         (panel (current-buffer))
         (latex (pim-tex--program "latex"))
         (dvipng (pim-tex--program "dvipng"))
         (unavailable (cond ((not (and (display-images-p) (image-type-available-p 'png)))
                             "Preview needs graphical Emacs with PNG support.\n")
                            ((not (and latex dvipng)) "Preview needs latex and dvipng.\n"))))
    (when (string-blank-p text) (user-error "Enter some TeX first"))
    (pim-tex--cancel-preview)
    (goto-char (or pim-tex--end (point-max)))
    (setq pim-tex--preview (cons text (propertize (or unavailable "Rendering…\n") 'face 'shadow)))
    (pim-tex--update-display)
    (unless unavailable
      (setq pim-tex--cancel
            (pim-tex--compile
             text latex dvipng
             (lambda (result)
               (when (buffer-live-p panel)
                 (with-current-buffer panel
                   (setq pim-tex--cancel nil)
                   (setcdr pim-tex--preview
                           (condition-case err
                               (if (stringp result) (propertize (concat result "\n") 'face 'error)
                                 (pim-tex--images result))
                             (error (propertize (concat (error-message-string err) "\n")
                                                'face 'error))))
                   (pim-tex--update-display)))))))))

;;; Explicit builds of the most recent PVS export.

(defun pim-tex--build-pdf (tex engine pdf done)
  "Compile TEX twice for cross-references.  Publish PDF and report its page count."
  (when (file-directory-p pdf) (user-error "PDF output is a directory"))
  (let* ((project (file-name-directory tex))
         ;; A short relative output path works with TeX's restricted writes.
         ;; Keeping it on the same filesystem also makes publication atomic.
         (dir (make-temp-file (expand-file-name "pim-build-" project) t))
         (command (list engine "-no-shell-escape" "-interaction=nonstopmode"
                        "-halt-on-error" "-file-line-error" "-jobname=document"
                        (concat "-output-directory=" (file-name-nondirectory dir))
                        (concat "./" (file-name-nondirectory tex)))))
    (pim-tex--run
     dir (list command command)
     (lambda (build)
       (let ((output (expand-file-name "document.pdf" build)))
         (unless (and (file-regular-p output) (not (file-symlink-p output)))
           (error "LaTeX produced no PDF"))
         (with-temp-buffer
           (insert-file-contents (expand-file-name "document.log" build))
           (goto-char (point-max))
           (unless (re-search-backward "^Output written on .*document\\.pdf (\\([0-9]+\\) page" nil t)
             (error "Missing PDF page count in the LaTeX log"))
           (prog1 (string-to-number (match-string 1))
             (rename-file output pdf t)))))
     done project)))

(defun pim-tex--render-page (pdf page done)
  "Rasterize just PAGE of PDF.  Large import chains need only one page in memory."
  (unless (and (display-images-p) (image-type-available-p 'png))
    (user-error "Viewing a PDF needs graphical Emacs with PNG support"))
  (let* ((n (number-to-string page))
         (gs (pim-tex--program "gs"))
         (poppler (unless gs (pim-tex--program "pdftoppm")))
         (command
          (cond
           (gs
            (list gs "-q" "-dSAFER" "-dBATCH" "-dNOPAUSE"
                  "-sDEVICE=png16m" "-dTextAlphaBits=4" "-dGraphicsAlphaBits=4"
                  "-r160" (concat "-dFirstPage=" n) (concat "-dLastPage=" n)
                  "-sOutputFile=page-1.png" "-f" pdf))
           (poppler
            (list poppler "-png" "-singlefile" "-r" "160"
                  "-f" n "-l" n pdf "page-1"))
           (t (user-error "Viewing a PDF needs Ghostscript (gs) or pdftoppm")))))
    (pim-tex--run (make-temp-file "pim-page-" t) (list command)
                  #'pim-tex--read-pages done)))

(defun pim-tex--cancel-pdf ()
  "Stop this source's current build or page conversion."
  (when-let ((cancel (and pim-tex--pdf (pim-tex--pdf-cancel pim-tex--pdf))))
    (setf (pim-tex--pdf-cancel pim-tex--pdf) nil
          (pim-tex--pdf-view pim-tex--pdf) nil)
    (funcall cancel)))

(defun pim-tex--stop-pdfs ()
  "Stop outstanding jobs, including builds started in other specifications."
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'pim-tex--pdf buffer)
      (with-current-buffer buffer (pim-tex--cancel-pdf)))))

(defun pim-tex--pdf-refresh (source &optional reset)
  (when (and (eq source (pim-info--source)) (eq pim-info--page 'presentation))
    (pim-info--render reset)))

(defun pim-tex--pdf-job (source pdf start success)
  "Run START for SOURCE.  Only update the export that scheduled this job."
  (let ((finish
         (lambda (result)
           (when (and (buffer-live-p source) (eq pdf (buffer-local-value 'pim-tex--pdf source)))
             (setf (pim-tex--pdf-cancel pdf) nil)
             (if (stringp result)
                 (setf (pim-tex--pdf-error pdf) result (pim-tex--pdf-view pdf) nil)
               (funcall success result))
             (pim-tex--pdf-refresh source)))))
    (setf (pim-tex--pdf-error pdf) nil)
    (condition-case err
        (setf (pim-tex--pdf-cancel pdf) (funcall start finish))
      (error (funcall finish (error-message-string err))))))

(defun pim-tex--view-pdf (source pdf page)
  (with-current-buffer source (pim-tex--cancel-pdf))
  (setf (pim-tex--pdf-view pdf) t)
  (unless (and (pim-tex--pdf-image pdf) (= page (pim-tex--pdf-page pdf)))
    (setf (pim-tex--pdf-page pdf) page (pim-tex--pdf-image pdf) nil)
    (pim-tex--pdf-job
     source pdf (lambda (done) (pim-tex--render-page (pim-tex--pdf-path pdf) page done))
     (lambda (pages) (setf (pim-tex--pdf-image pdf) (car pages)))))
  (pim-tex--pdf-refresh source t))

(defun pim-tex--compile-pdf (source tex)
  "Build the exported main file TEX and open its first page in Presentation."
  (unless (and (file-name-absolute-p tex) (not (file-remote-p tex))
               (string-equal (file-name-extension tex) "tex")
               (file-regular-p tex) (file-readable-p tex))
    (user-error "Export LaTeX to a local file first"))
  (let ((engine (or (pim-tex--program "lualatex") (pim-tex--program "pdflatex")
                    (user-error "Compile PDF needs lualatex or pdflatex")))
        (pdf (make-pim-tex--pdf :path (concat (file-name-sans-extension tex) ".pdf"))))
    (with-current-buffer source
      (pim-tex--cancel-pdf)
      (setq pim-tex--pdf pdf)
      (add-hook 'kill-buffer-hook #'pim-tex--cancel-pdf nil t))
    (pim-tex--pdf-job
     source pdf (lambda (done) (pim-tex--build-pdf tex engine (pim-tex--pdf-path pdf) done))
     (lambda (count)
       (setf (pim-tex--pdf-count pdf) count)
       (when (and (eq source (pim-info--source)) (eq pim-info--page 'presentation))
         (pim-tex--view-pdf source pdf 1))))
    (pim-tex--pdf-refresh source)))

(defun pim-tex--insert-build (source tex)
  (let ((pdf (buffer-local-value 'pim-tex--pdf source)))
    (if (and pdf (pim-tex--pdf-cancel pdf))
        (progn
          (insert (propertize "Compiling… " 'face 'shadow))
          (pim-info--button "Cancel" (lambda ()
                                       (with-current-buffer source (pim-tex--cancel-pdf))
                                       (pim-info--render))))
      (pim-info--button "Compile PDF" (lambda () (pim-tex--compile-pdf source tex)))
      (when (and pdf (pim-tex--pdf-count pdf))
        (pim-info--button "View PDF"
                          (lambda () (pim-tex--view-pdf source pdf (pim-tex--pdf-page pdf))))))
    (insert "\n")
    (when (and pdf (pim-tex--pdf-error pdf))
      (when (pim-tex--pdf-count pdf)
        (insert "Saved " (file-name-nondirectory (pim-tex--pdf-path pdf)) "\n"))
      (insert (propertize (pim-tex--pdf-error pdf) 'face 'error) "\n"))))

(defun pim-tex--resize-pdf (frame)
  "Refit an open page when its PIM pane changes width."
  (when-let ((window (and (eq frame (selected-frame)) (pim-info--window))))
    (with-current-buffer (window-buffer window)
      (when (and pim-tex--page-width (/= pim-tex--page-width (window-body-width window t)))
        (pim-info--render)))))

(defun pim-tex--insert-pdf (source pdf)
  "Show one page with controls that stay in reach even when zoomed in."
  (let* ((page (pim-tex--pdf-page pdf))
         (count (pim-tex--pdf-count pdf))
         (map (make-sparse-keymap))
         (window (pim-info--window))
         (width (max 1 (- (window-body-width window t) 12)))
         (zoom (pim-tex--pdf-zoom pdf)))
    (set-keymap-parent map (current-local-map))
    (use-local-map map)
    (setq pim-tex--page-width (window-body-width window t))
    (cl-labels
        ((control (key label action)
           (define-key map (kbd key) (if action (lambda () (interactive) (funcall action)) #'ignore))
           (when action (pim-info--button label action)))
         (adjust (level x)
           (setf (pim-tex--pdf-zoom pdf) level (pim-tex--pdf-x pdf) x)
           (pim-info--render)))
      (control "b" "Back"
               (lambda ()
                 (with-current-buffer source (pim-tex--cancel-pdf))
                 (setf (pim-tex--pdf-view pdf) nil)
                 (pim-info--render t)))
      (insert (propertize (file-name-nondirectory (pim-tex--pdf-path pdf))
                          'face 'pim-info-label) "\n")
      (control "p" "‹ Prev" (when (> page 1)
                            (lambda () (pim-tex--view-pdf source pdf (1- page)))))
      (insert (format "Page %d / %d  " page count))
      (control "n" "Next ›" (when (< page count)
                            (lambda () (pim-tex--view-pdf source pdf (1+ page)))))
      (cond
       ((not (pim-tex--pdf-image pdf)) (insert (propertize "\nRendering…\n" 'face 'shadow)))
       ((not (display-images-p)) (insert "\nViewing this page needs graphical Emacs.\n"))
       (t
        (let* ((image (create-image (pim-tex--pdf-image pdf) 'png t
                                    :max-width (* width zoom) :scale 1))
               (size (image-size image t (window-frame window)))
               (limit (max 0 (- (car size) width)))
               (x (min limit (pim-tex--pdf-x pdf)))
               (step (max 1 (/ width 2))))
          (control "-" "−" (when (> zoom 1) (lambda () (adjust (1- zoom) 0))))
          (control "0" "Fit" (when (> zoom 1) (lambda () (adjust 1 0))))
          (control "+" "+" (when (and (< zoom 6) (>= (car size) (* width zoom)))
                             (lambda () (adjust (1+ zoom) 0))))
          (control "<left>" "←" (when (> x 0) (lambda () (adjust zoom (max 0 (- x step))))))
          (control "<right>" "→" (when (< x limit) (lambda () (adjust zoom (min limit (+ x step))))))
          (insert "\n")
          ;; Slice just the page, so panning never shifts the tabs or toolbar.
          (cl-loop for y from 0 below (cdr size) by 32
                   do (insert-image image " " nil (list x y (min width (car size))
                                                       (min 32 (- (cdr size) y))))
                   (insert (propertize "\n" 'line-height t)))))))))

;;; Inline input

(defun pim-tex--remember (&rest _)
  (when pim-tex--start
    (let* ((draft pim-tex--draft)
           (text (buffer-substring-no-properties pim-tex--start (or pim-tex--end (point-max))))
           (source (marker-buffer (pim-tex--draft-marker draft))))
      (setf (pim-tex--draft-text draft) text)
      (when (buffer-live-p source)
        (with-current-buffer source
          (if (equal text (pim-tex--draft-original draft))
              (setq pim-tex--drafts (delq draft pim-tex--drafts))
            (cl-pushnew draft pim-tex--drafts))))
      (pim-tex--update-display)
      (set-buffer-modified-p nil))))

(defun pim-tex-revert ()
  "Discard the current draft and read the saved documentation."
  (interactive)
  (let ((draft (or pim-tex--draft (user-error "No TeX editor here"))))
    (with-current-buffer (marker-buffer (pim-tex--draft-marker draft))
      (setq pim-tex--drafts (delq draft pim-tex--drafts)))
    (pim-info--render t)))

(defvar pim-tex--input-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") (lambda () (interactive)
                                   (if (button-at (point)) (push-button) (newline))))
    (define-key map (kbd "TAB") (lambda () (interactive)
                                   (if (< (point) pim-tex--start) (forward-button 1 t t)
                                     (insert "  "))))
    (define-key map (kbd "<backtab>") #'backward-button)
    (define-key map (kbd "C-c C-z") #'pim-info-return)
    (define-key map (kbd "C-c C-s") #'pim-tex-save)
    (define-key map (kbd "C-c C-c") #'pim-tex-preview)
    map))

(defun pim-tex--reset-input ()
  (remove-hook 'after-change-functions #'pim-tex--remember t)
  (when (overlayp pim-tex--display) (delete-overlay pim-tex--display))
  (setq pim-tex--start nil pim-tex--end nil pim-tex--draft nil pim-tex--display nil
        pim-tex--page-width nil))

(defun pim-tex--insert-editor (draft offset)
  (insert "\n" (propertize (pim-tex--draft-label draft) 'face 'pim-info-label)
          (propertize
           (format "  ·  L%d\n" (with-current-buffer (pim-info--source)
                                  (line-number-at-pos (pim-tex--draft-marker draft) t)))
           'face 'shadow))
  (pim-info--button "Preview" #'pim-tex-preview)
  (pim-info--button "Save comment" #'pim-tex-save)
  (pim-info--button "Revert" #'pim-tex-revert)
  (insert "\n")
  (let ((label (point)))
    (insert (propertize "TeX source" 'face 'pim-info-label)
            (propertize "  ·  $…$ or \\[…\\]\n" 'face 'shadow))
    (add-text-properties (point-min) (point)
                         '(read-only t front-sticky (read-only) field output))
    (put-text-property (1- (point)) (point) 'rear-nonsticky t)
    (setq pim-tex--display (make-overlay label (1+ label))
          pim-tex--draft draft pim-tex--start (point) buffer-read-only nil))
  (insert (pim-tex--draft-text draft))
  (goto-char (min (point-max) (+ pim-tex--start (or offset 0))))
  (use-local-map pim-tex--input-map)
  (buffer-enable-undo)
  (add-hook 'kill-buffer-hook #'pim-tex--cancel-preview nil t)
  (add-hook 'after-change-functions #'pim-tex--remember nil t)
  (pim-tex--update-display))

(defun pim-tex--selection ()
  "Return the export scope and optional draft at the last PVS point."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char pim-info--point)
      (let ((theory (pim-tex--theory)))
        (list (plist-get theory :id)
              (when (and pim-info-cursor theory)
                (condition-case err
                    (pim-tex--find-draft theory)
                  (user-error (error-message-string err)))))))))

(defun pim-tex--insert (status offset)
  "Insert Presentation controls and the selected documentation editor."
  (pim-info--cursor-button)
  (pim-info--button "Typecheck" #'pim-info-typecheck)
  (insert "\n")
  (let* ((source (pim-info--source))
         (pdf (and source (buffer-local-value 'pim-tex--pdf source))))
    (cond
     ((and pdf (pim-tex--pdf-view pdf)) (pim-tex--insert-pdf source pdf))
     ((not source) (insert "Visit a PVS specification to export LaTeX.\n"))
     (status (insert (propertize status 'face 'shadow) "\n"))
     ((not (pim-info--checked-source-p source)) (insert "Waiting for a checked source…\n"))
     (t
      (pcase-let ((`(,id ,draft) (with-current-buffer source (pim-tex--selection)))
                  (outline (buffer-local-value 'pim-tex--outline source)))
        (pim-tex--insert-export source id)
        (cond
         ((stringp outline) (insert (propertize outline 'face 'error) "\n"))
         ((not (seq-contains-p pim--methods "source-outline"))
          (insert "Reload the PVS methods for the source outline.\n"))
         ((not (vectorp outline)) (insert "Reading declarations…\n"))
         ((stringp draft) (insert (propertize draft 'face 'error) "\n"))
         (draft (pim-tex--insert-editor draft offset))
         (pim-info-cursor
          (insert (propertize "\nPoint at a declaration or theory name to edit TeX.\n"
                              'face 'shadow)))))))))

(provide 'pim-tex)
;;; pim-tex.el ends here
