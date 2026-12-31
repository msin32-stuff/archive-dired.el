;;; archive-dired.el --- Unified Dired-style archive browser -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; Version: 0.6.0
;; Package-Requires: ((emacs "29.4"))
;; Keywords: files, archives, convenience
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; `archive-dired' is a standalone Dired-style major mode for browsing and
;; extracting archive members.  The visible buffer is always
;; `archive-dired-mode'.  It has its own listing, virtual-directory
;; navigation, marks, movement, sorting, and extraction commands.
;;
;; Emacs' built-in `archive-mode' and `tar-mode' are used only as hidden
;; format readers.  They never become the user's displayed browser.  Member
;; data is obtained with `archive-copy-file' or `tar-copy'.
;;
;; Open an archive with:
;;   M-x archive-dired RET /path/to/archive.zip RET
;;
;; Dired-style selection:
;;   m / u   mark / unmark and move down
;;   t       toggle marks in the current listing
;;   U       unmark all
;;   * !     mark all supported members in the archive
;;   * ?     unmark all
;;
;; Extraction:
;;   C       extract marked entries (or current entry) to a prompted directory
;;   X x     extract marked entries (or current entry) to `default-directory'
;;   X t     extract marked entries (or current entry) to a prompted directory
;;   X a     extract the entire archive to `default-directory'
;;   X A     extract the entire archive to a prompted directory
;;
;; Marking a directory selects its descendants, as copying a directory in
;; Dired does.  The extraction commands use the current entry when no marks
;; are set.  The archive-wide commands ignore marks.
;;
;; Extraction validates member paths, stages regular file data using safe
;; temporary names, rejects symlinked destination parent directories, and
;; creates archive links only after regular files have been installed.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'simple)
(require 'dired)
(require 'arc-mode)
(require 'tar-mode)

(defgroup archive-dired nil
  "Dired-style browser for archive files."
  :group 'files)

(defcustom archive-dired-overwrite-policy 'ask
  "What to do when extraction would replace an existing file.

`ask' prompts for each file, `overwrite' replaces it, and `skip' leaves
it untouched.  Existing directories are reused."
  :type '(choice (const :tag "Ask" ask)
                 (const :tag "Overwrite" overwrite)
                 (const :tag "Skip" skip))
  :group 'archive-dired)

(defface archive-dired-unsafe-face
  '((t :inherit warning))
  "Face used for archive members whose names are unsafe."
  :group 'archive-dired)

(cl-defstruct (archive-dired--entry
               (:constructor archive-dired--make-entry))
  name source-name kind size mode time link-name index marked synthetic)

(defvar-local archive-dired--archive-file nil)
(defvar-local archive-dired--backend-buffer nil)
(defvar-local archive-dired--backend-kind nil)
(defvar-local archive-dired--entries nil)
(defvar-local archive-dired--subdir "")
(defvar-local archive-dired--sort-order 'name)
(defvar-local archive-dired--rendering nil)

(defvar archive-dired-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    ;; Dired-style movement.
    (define-key map (kbd "n") #'archive-dired-next-line)
    (define-key map (kbd "p") #'archive-dired-previous-line)
    (define-key map (kbd "SPC") #'archive-dired-next-line)
    (define-key map (kbd "DEL") #'archive-dired-unmark-backward)
    (define-key map (kbd "<down>") #'archive-dired-next-line)
    (define-key map (kbd "<up>") #'archive-dired-previous-line)
    ;; Navigation and visiting.
    (define-key map (kbd "RET") #'archive-dired-find-file)
    (define-key map (kbd "f") #'archive-dired-find-file)
    (define-key map (kbd "o") #'archive-dired-find-file-other-window)
    (define-key map (kbd "^") #'archive-dired-up-directory)
    (define-key map [mouse-2] #'archive-dired-mouse-find-file)
    ;; Dired-style marks.
    (define-key map (kbd "m") #'archive-dired-mark)
    (define-key map (kbd "u") #'archive-dired-unmark)
    (define-key map (kbd "t") #'archive-dired-toggle-marks)
    (define-key map (kbd "U") #'archive-dired-unmark-all)
    (define-key map (kbd "M-DEL") #'archive-dired-unmark-all)
    (define-key map (kbd "*") (make-sparse-keymap "Mark"))
    (define-key map (kbd "* !") #'archive-dired-mark-all)
    (define-key map (kbd "* ?") #'archive-dired-unmark-all)
    (define-key map (kbd "* t") #'archive-dired-toggle-marks)
    ;; Extraction commands.
    (define-key map (kbd "C") #'archive-dired-extract-to)
    (define-key map (kbd "X") (make-sparse-keymap "Extract"))
    (define-key map (kbd "X x") #'archive-dired-extract-marked)
    (define-key map (kbd "X t") #'archive-dired-extract-to)
    (define-key map (kbd "X a") #'archive-dired-extract-all)
    (define-key map (kbd "X A") #'archive-dired-extract-all-to)
    ;; Other useful Dired-like commands.
    (define-key map (kbd "g") #'archive-dired-revert)
    (define-key map (kbd "s") #'archive-dired-sort)
    (define-key map (kbd "w") #'archive-dired-copy-name)
    (define-key map (kbd "q") #'quit-window)
    map)
  "Keymap for `archive-dired-mode'.")

;;;###autoload
(define-derived-mode archive-dired-mode special-mode "Archive-Dired"
  "Major mode for browsing archive files with Dired-style behavior.

This is a standalone major mode.  Its listing and commands do not use the
user-visible `archive-mode' or `tar-mode' interfaces.  Those modes are used
only in a hidden buffer to parse archive metadata and read member contents."
  (setq-local truncate-lines t)
  (setq-local buffer-read-only t)
  (setq-local revert-buffer-function #'archive-dired-revert)
  (setq-local page-delimiter "\n\n"))

(defun archive-dired--display-string (string)
  "Return STRING escaped for a one-line listing."
  (replace-regexp-in-string
   "[[:cntrl:]]"
   (lambda (match) (format "\\x%02X" (aref match 0)))
   string t t))

(defun archive-dired--normalize-name (name)
  "Return safe relative member NAME, or nil if NAME is unsafe.

Leading `./' and duplicate separators are normalized away."
  (when (and (stringp name) (not (string-empty-p name)))
    (let* ((portable (subst-char-in-string ?\\ ?/ name))
           (parts (split-string portable "/+" t)))
      (when (and (not (string-prefix-p "/" portable))
                 (not (string-prefix-p "~" portable))
                 (not (string-match-p "\\`[[:alpha:]]:" portable))
                 (not (memq 0 (string-to-list portable)))
                 (not (member ".." parts)))
        (setq parts (cl-remove-if (lambda (part) (equal part ".")) parts))
        (mapconcat #'identity parts "/")))))

(defun archive-dired--directory-name-p (name)
  "Return non-nil if archive member NAME has a directory spelling."
  (and (stringp name)
       (or (string-suffix-p "/" name)
           (string-suffix-p "\\" name))))

(defun archive-dired--tar-header-p ()
  "Return non-nil if the current buffer starts with a valid classic TAR header."
  (and (>= (buffer-size) 512)
       (let* ((header (buffer-substring-no-properties (point-min)
                                                       (+ (point-min) 512)))
              (checksum-field (substring header 148 156))
              (checksum-text (string-trim checksum-field "[ \0]+" "[ \0]+"))
              (checksum (and (string-match-p "\\`[0-7]+\\'" checksum-text)
                             (string-to-number checksum-text 8)))
              (sum 0))
         (when checksum
           (dotimes (index 512)
             (setq sum (+ sum (if (and (>= index 148) (< index 156))
                                  32
                                (aref header index)))))
           (= sum checksum)))))

(defun archive-dired--tar-p (file buffer)
  "Return non-nil if FILE or BUFFER appears to contain a TAR archive."
  (or (string-match-p
       "\\.\\(?:tar\\|tgz\\|tbz2?\\|txz\\|tzst\\|taz\\)\\(?:\\.\\(?:gz\\|bz2\\|xz\\|lzma\\|zst\\|lz\\|lz4\\|z\\|br\\)\\)?\\'"
       (downcase file))
      (with-current-buffer buffer
        (save-excursion
          (goto-char (point-min))
          (or (and (>= (buffer-size) 262)
                   (progn (goto-char (+ (point-min) 257))
                          (looking-at "ustar")))
              (archive-dired--tar-header-p))))))

(defun archive-dired--make-backend (file)
  "Create and return a hidden Emacs archive reader for FILE."
  (let ((buffer (generate-new-buffer
                 (format " *archive-dired:%s*" (file-name-nondirectory file)))))
    (condition-case err
        (progn
          (with-current-buffer buffer
            (setq-local buffer-file-name file)
            (setq-local default-directory (file-name-directory file))
            (set-buffer-multibyte nil)
            (let ((coding-system-for-read 'no-conversion))
              (insert-file-contents file))
            ;; `insert-file-contents' runs the normal file-name handlers, so
            ;; transparent compressed archives are decompressed here.
            (if (archive-dired--tar-p file buffer)
                (tar-mode)
              (let ((archive-visit-single-files nil))
                (archive-mode t)))
            (setq-local default-directory (file-name-directory file)))
          buffer)
      (error
       (when (buffer-live-p buffer) (kill-buffer buffer))
       (signal (car err) (cdr err))))))

(defun archive-dired--arc-kind (descriptor name)
  "Return normalized type for archive DESCRIPTOR named NAME."
  (let* ((mode (archive--file-desc-mode descriptor))
         (type (if (integerp mode) (logand mode #o170000) 0)))
    (cond
     ((= type #o120000) 'symlink)
     ((= type #o040000) 'directory)
     ((or (= type 0) (= type #o100000))
      (if (archive-dired--directory-name-p name) 'directory 'file))
     (t 'special))))

(defun archive-dired--tar-kind (descriptor name)
  "Return normalized type for TAR DESCRIPTOR named NAME."
  ;; tar-mode stores typeflag 5 for directories, 1 for hard links and 2 for
  ;; symbolic links.  NUL and '0' regular-file typeflags normalize to nil.
  (pcase (tar-header-link-type descriptor)
    (nil (if (archive-dired--directory-name-p name) 'directory 'file))
    (5 'directory)
    (1 'hardlink)
    (2 'symlink)
    (_ 'special)))

(defun archive-dired--collect-entries (backend kind)
  "Read normalized entries from hidden BACKEND of KIND (`tar' or `archive')."
  (with-current-buffer backend
    (let (entries)
      (if (eq kind 'tar)
          (cl-loop for descriptor in tar-parse-info
                   for index from 0
                   for source = (tar-header-name descriptor)
                   for name = (archive-dired--normalize-name source)
                   for type = (archive-dired--tar-kind descriptor source)
                   when (and (stringp source) (not (string-empty-p source))
                             (not (and name (string-empty-p name)
                                       (eq type 'directory))))
                   do
                   (push (archive-dired--make-entry
                          :name (if (and name (not (string-empty-p name)))
                                    name source)
                          :source-name source
                          :kind (if (and name (not (string-empty-p name)))
                                    type 'unsafe)
                          :size (tar-header-size descriptor)
                          :mode (tar-header-mode descriptor)
                          :time (tar-header-date descriptor)
                          :link-name (tar-header-link-name descriptor)
                          :index index)
                         entries))
        (cl-loop for descriptor across archive-files
                 for index from 0
                 when (archive--file-desc-p descriptor)
                 do
                 (let* ((source (archive--file-desc-ext-file-name descriptor))
                        (name (archive-dired--normalize-name source))
                        (type (and (stringp source)
                                   (archive-dired--arc-kind descriptor source)))
                        (valid (and name (not (string-empty-p name)))))
                   (when (and (stringp source) (not (string-empty-p source))
                              (not (and name (string-empty-p name)
                                        (eq type 'directory))))
                     (push (archive-dired--make-entry
                            :name (if valid name source)
                            :source-name source
                            :kind (if valid type 'unsafe)
                            :size (archive--file-desc-size descriptor)
                            :mode (archive--file-desc-mode descriptor)
                            :time (archive--file-desc-time descriptor)
                            :index index)
                           entries))))
      (archive-dired--add-implicit-directories (nreverse entries))))))

(defun archive-dired--add-implicit-directories (entries)
  "Add missing parent directories to ENTRIES and flag path conflicts unsafe."
  (let ((counts (make-hash-table :test #'equal))
        (known (make-hash-table :test #'equal))
        bad-prefixes synthetic)
    (dolist (entry entries)
      (let ((name (archive-dired--entry-name entry)))
        (puthash name (1+ (gethash name counts 0)) counts)))
    (dolist (entry entries)
      (let ((name (archive-dired--entry-name entry)))
        (when (or (> (gethash name counts 0) 1)
                  (and (not (eq (archive-dired--entry-kind entry) 'directory))
                       (cl-some (lambda (other)
                                  (and (not (eq entry other))
                                       (string-prefix-p
                                        (concat name "/")
                                        (archive-dired--entry-name other))))
                                entries)))
          (push name bad-prefixes))))
    (dolist (entry entries)
      (let ((name (archive-dired--entry-name entry)))
        (when (cl-some (lambda (prefix)
                         (or (equal name prefix)
                             (string-prefix-p (concat prefix "/") name)))
                       bad-prefixes)
          (setf (archive-dired--entry-kind entry) 'unsafe))))
    (dolist (entry entries)
      (when (eq (archive-dired--entry-kind entry) 'directory)
        (puthash (archive-dired--entry-name entry) t known)))
    (dolist (entry entries)
      (unless (eq (archive-dired--entry-kind entry) 'unsafe)
        (let ((parts (butlast (split-string (archive-dired--entry-name entry)
                                            "/" t)))
              (prefix ""))
          (dolist (part parts)
            (setq prefix (if (string-empty-p prefix)
                             part (concat prefix "/" part)))
            (unless (gethash prefix known)
              (puthash prefix t known)
              (push (archive-dired--make-entry
                     :name prefix :kind 'directory :mode #o040755 :synthetic t)
                    synthetic))))))
    (append entries (nreverse synthetic))))

;;;###autoload
(defun archive-dired (file)
  "Open archive FILE in the unified `archive-dired-mode' browser."
  (interactive (list (read-file-name "Browse archive: " nil nil t)))
  (setq file (expand-file-name file))
  (unless (file-regular-p file)
    (user-error "Not a regular archive file: %s" file))
  (let ((existing
         (cl-find-if
          (lambda (buffer)
            (with-current-buffer buffer
              (and (derived-mode-p 'archive-dired-mode)
                   (equal archive-dired--archive-file file))))
          (buffer-list))))
    (if existing
        (pop-to-buffer existing)
      (let (backend buffer success)
        (unwind-protect
            (progn
              (setq backend (archive-dired--make-backend file))
              (let* ((kind (with-current-buffer backend
                             (if (eq major-mode 'tar-mode) 'tar 'archive)))
                     (entries (archive-dired--collect-entries backend kind)))
                (setq buffer
                      (generate-new-buffer
                       (format "*Archive-Dired: %s*"
                               (file-name-nondirectory file))))
                (with-current-buffer buffer
                  (archive-dired-mode)
                  (setq-local archive-dired--archive-file file)
                  (setq-local archive-dired--backend-buffer backend)
                  (setq-local archive-dired--backend-kind kind)
                  (setq-local archive-dired--entries entries)
                  (setq-local default-directory (file-name-directory file))
                  (setq-local list-buffers-directory default-directory)
                  (add-hook 'kill-buffer-hook #'archive-dired--kill-backend nil t)
                  (archive-dired--render))
                (pop-to-buffer buffer)
                (setq success t)))
          (unless success
            (when (buffer-live-p buffer) (kill-buffer buffer))
            (when (buffer-live-p backend) (kill-buffer backend))))))))

(defun archive-dired--kill-backend ()
  "Kill the hidden archive reader when this browser buffer is killed."
  (when (buffer-live-p archive-dired--backend-buffer)
    (kill-buffer archive-dired--backend-buffer)))

(defun archive-dired--display-name (entry)
  "Return one-line display name for ENTRY."
  (let* ((kind (archive-dired--entry-kind entry))
         (name (archive-dired--entry-name entry))
         (base (car (last (split-string (or name "") "/" t))))
         (display (concat (cond ((eq kind 'parent) "..")
                                ((eq kind 'unsafe)
                                 (archive-dired--entry-source-name entry))
                                (t (or base name "")))
                          (if (memq kind '(directory parent)) "/" "")
                          (if (archive-dired--entry-link-name entry)
                              (concat " -> " (archive-dired--entry-link-name entry))
                            ""))))
    (archive-dired--display-string display)))

(defun archive-dired--mode-string (entry)
  "Return a Dired-like mode string for ENTRY."
  (let* ((kind (archive-dired--entry-kind entry))
         (mode (if (integerp (archive-dired--entry-mode entry))
                   (archive-dired--entry-mode entry)
                 (if (memq kind '(directory parent)) #o755
                   (if (eq kind 'symlink) #o777 #o644))))
         (type-char (pcase kind
                      ((or 'directory 'parent) ?d)
                      ('symlink ?l) ('hardlink ?h)
                      ('unsafe ?!) ('special ??) (_ ?-))))
    (concat (string type-char)
            (mapconcat (lambda (pair)
                         (if (/= 0 (logand mode (car pair)))
                             (string (cdr pair)) "-"))
                       '((#o400 . ?r) (#o200 . ?w) (#o100 . ?x)
                         (#o040 . ?r) (#o020 . ?w) (#o010 . ?x)
                         (#o004 . ?r) (#o002 . ?w) (#o001 . ?x))
                       ""))))

(defun archive-dired--size-string (size)
  "Format archive member SIZE for display."
  (cond ((numberp size) (file-size-human-readable size))
        ((stringp size) size)
        (t "-")))

(defun archive-dired--time-string (time)
  "Format archive member TIME for display."
  (cond ((null time) "-")
        ((stringp time) (if (string-empty-p time) "-" time))
        (t (condition-case nil
               (format-time-string "%Y-%m-%d %H:%M" time)
             (error (format "%s" time))))))

(defun archive-dired--entry-extractable-p (entry)
  "Return non-nil if ENTRY is supported by the extraction commands."
  (memq (archive-dired--entry-kind entry)
        '(file directory symlink hardlink)))

(defun archive-dired--time-newer-p (left right)
  "Return non-nil if LEFT is newer than RIGHT, handling TAR times and strings."
  (let ((a (archive-dired--entry-time left))
        (b (archive-dired--entry-time right)))
    (cond
     ((and (stringp a) (stringp b)) (string> a b))
     ((and a b) (condition-case nil (time-less-p b a)
                 (error (string> (format "%s" a) (format "%s" b)))))
     (a t)
     (t nil))))

(defun archive-dired--entry-less-p (left right)
  "Return non-nil if LEFT sorts before RIGHT under current sort order."
  (let ((ld (eq (archive-dired--entry-kind left) 'directory))
        (rd (eq (archive-dired--entry-kind right) 'directory)))
    (cond ((and ld (not rd)) t)
          ((and rd (not ld)) nil)
          ((eq archive-dired--sort-order 'size)
           (> (if (numberp (archive-dired--entry-size left))
                  (archive-dired--entry-size left) 0)
              (if (numberp (archive-dired--entry-size right))
                  (archive-dired--entry-size right) 0)))
          ((eq archive-dired--sort-order 'time)
           (archive-dired--time-newer-p left right))
          (t (string-lessp (downcase (archive-dired--entry-name left))
                           (downcase (archive-dired--entry-name right)))))))

(defun archive-dired--visible-entries ()
  "Return entries immediately inside the current virtual directory."
  (let ((prefix archive-dired--subdir) result)
    (dolist (entry archive-dired--entries)
      (let ((name (archive-dired--entry-name entry)))
        (if (eq (archive-dired--entry-kind entry) 'unsafe)
            (when (string-empty-p prefix) (push entry result))
          (when (string-prefix-p prefix name)
            (let ((tail (substring name (length prefix))))
              (when (and (not (string-empty-p tail))
                         (not (string-match-p "/" tail)))
                (push entry result)))))))
    (sort result #'archive-dired--entry-less-p)))

(defun archive-dired--entry-at-point ()
  "Return the entry represented by the current line, or nil."
  (get-text-property (line-beginning-position) 'archive-dired-entry))

(defun archive-dired--parent-entry ()
  "Create the virtual `..' entry for the current directory."
  (archive-dired--make-entry :name ".." :kind 'parent :mode #o040755))

(defun archive-dired--insert-entry (entry)
  "Insert one Dired-style row for ENTRY."
  (let ((start (point))
        (mark (if (archive-dired--entry-marked entry) "*" " "))
        (kind (archive-dired--entry-kind entry)))
    (insert mark " " (archive-dired--mode-string entry) " "
            (format "%10s" (archive-dired--size-string
                              (archive-dired--entry-size entry))) " "
            (format "%-17s" (archive-dired--time-string
                               (archive-dired--entry-time entry))) "  ")
    (let ((name-start (point)))
      (insert (archive-dired--display-name entry))
      (put-text-property
       name-start (point) 'face
       (pcase kind
         ((or 'directory 'parent) 'dired-directory)
         ('symlink 'dired-symlink)
         ('unsafe 'archive-dired-unsafe-face)
         ('special 'shadow)
         (_ 'default))))
    (insert "\n")
    (add-text-properties start (1- (point))
                         (list 'archive-dired-entry entry 'mouse-face 'highlight
                               'help-echo (format "%s — RET to open"
                                                  (archive-dired--entry-name entry))))))

(defun archive-dired--render ()
  "Render the current virtual directory."
  (let ((inhibit-read-only t)
        (old-name (let ((entry (archive-dired--entry-at-point)))
                    (and entry (archive-dired--entry-name entry)))))
    (erase-buffer)
    (insert (propertize (format "Archive: %s\n"
                                (archive-dired--display-string
                                 archive-dired--archive-file))
                        'face 'dired-header))
    (insert (propertize (format "Directory: /%s\n"
                                (archive-dired--display-string archive-dired--subdir))
                        'face 'dired-header))
    (insert (propertize "  Mode       Size      Modified           Name\n"
                        'face 'header-line))
    (when (not (string-empty-p archive-dired--subdir))
      (archive-dired--insert-entry (archive-dired--parent-entry)))
    (let ((visible (archive-dired--visible-entries)))
      (dolist (entry visible) (archive-dired--insert-entry entry))
      (unless visible (insert (propertize "  [empty directory]\n" 'face 'shadow))))
    (goto-char (point-min))
    (forward-line 3)
    (when old-name
      (let ((entry (cl-find old-name archive-dired--entries
                            :key #'archive-dired--entry-name :test #'equal)))
        (when entry (archive-dired--goto-entry entry))))))

(defun archive-dired--goto-entry (entry)
  "Move point to visible ENTRY."
  (let ((position (text-property-any (point-min) (point-max)
                                     'archive-dired-entry entry)))
    (when position (goto-char position))))

(defun archive-dired--move (count)
  "Move COUNT entry rows, skipping headers and empty lines."
  (let ((direction (if (< count 0) -1 1)))
    (dotimes (_ (abs count))
      (let ((origin (point)) found)
        (while (and (not found)
                    (if (> direction 0) (< (line-beginning-position) (point-max))
                      (> (line-beginning-position) (point-min))))
          (forward-line direction)
          (when (archive-dired--entry-at-point) (setq found t)))
        (unless found (goto-char origin))))))

(defun archive-dired-next-line (&optional count)
  "Move down COUNT archive entries."
  (interactive "p")
  (archive-dired--move (or count 1)))

(defun archive-dired-previous-line (&optional count)
  "Move up COUNT archive entries."
  (interactive "p")
  (archive-dired--move (- (or count 1))))

(defun archive-dired--set-mark (entry marked)
  "Set ENTRY mark state to MARKED and update its mark column."
  (setf (archive-dired--entry-marked entry) marked)
  (let ((position (text-property-any (point-min) (point-max)
                                     'archive-dired-entry entry))
        (inhibit-read-only t))
    (when position
      (subst-char-in-region position (1+ position)
                            (char-after position) (if marked ?* ?\s) t))))

(defun archive-dired-mark (&optional count)
  "Mark current entry and move down, following Dired's convention."
  (interactive "p")
  (let ((n (or count 1)) (direction (if (< (or count 1) 0) -1 1)))
    (dotimes (_ (abs n))
      (let ((entry (archive-dired--entry-at-point)))
        (when (and entry (archive-dired--entry-extractable-p entry))
          (archive-dired--set-mark entry t)))
      (archive-dired--move direction))))

(defun archive-dired-unmark (&optional count)
  "Unmark current entry and move down, following Dired's convention."
  (interactive "p")
  (let ((n (or count 1)) (direction (if (< (or count 1) 0) -1 1)))
    (dotimes (_ (abs n))
      (let ((entry (archive-dired--entry-at-point)))
        (when entry (archive-dired--set-mark entry nil)))
      (archive-dired--move direction))))

(defun archive-dired-unmark-backward (&optional count)
  "Move backward and unmark COUNT entries, as Dired does."
  (interactive "p")
  (let ((n (or count 1)))
    (archive-dired--move (- n))
    (archive-dired-unmark n)))

(defun archive-dired-toggle-marks ()
  "Toggle marks on entries visible in the current virtual directory."
  (interactive)
  (dolist (entry (archive-dired--visible-entries))
    (when (archive-dired--entry-extractable-p entry)
      (archive-dired--set-mark entry (not (archive-dired--entry-marked entry)))))
  (message "Toggled archive marks in /%s" archive-dired--subdir))

(defun archive-dired-mark-all ()
  "Mark every extractable archive member, including nested members."
  (interactive)
  (dolist (entry archive-dired--entries)
    (when (archive-dired--entry-extractable-p entry)
      (setf (archive-dired--entry-marked entry) t)))
  (archive-dired--render)
  (message "Marked %d archive members"
           (cl-count-if #'archive-dired--entry-marked archive-dired--entries)))

(defun archive-dired-unmark-all ()
  "Unmark all archive members."
  (interactive)
  (dolist (entry archive-dired--entries)
    (setf (archive-dired--entry-marked entry) nil))
  (archive-dired--render)
  (message "Cleared archive marks"))

(defun archive-dired-up-directory ()
  "Move to the parent virtual directory in the archive."
  (interactive)
  (if (string-empty-p archive-dired--subdir)
      (user-error "Already at archive root")
    (setq archive-dired--subdir
          (or (file-name-directory (directory-file-name archive-dired--subdir)) ""))
    (archive-dired--render)))

(defun archive-dired--resolve-hardlink (entry)
  "Follow TAR hard links from ENTRY to their ultimate regular-file member."
  (let ((cursor entry) seen)
    (while (eq (archive-dired--entry-kind cursor) 'hardlink)
      (when (memq cursor seen)
        (user-error "Cyclic TAR hard link involving %s"
                    (archive-dired--entry-name cursor)))
      (push cursor seen)
      (let* ((name (archive-dired--normalize-name
                    (archive-dired--entry-link-name cursor)))
             (source (and name
                          (cl-find name archive-dired--entries
                                   :key #'archive-dired--entry-name
                                   :test #'equal))))
        (unless source
          (user-error "TAR hard-link target is missing: %s"
                      (archive-dired--entry-link-name cursor)))
        (setq cursor source)))
    (unless (eq (archive-dired--entry-kind cursor) 'file)
      (user-error "TAR hard link does not resolve to a regular file: %s"
                  (archive-dired--entry-name entry)))
    cursor))

(defun archive-dired--show-link-info (entry &optional other-window)
  "Display ENTRY's link target in a read-only buffer."
  (let ((buffer (get-buffer-create "*Archive Link*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Member: %s\n\nTarget: %s\n"
                        (archive-dired--entry-name entry)
                        (archive-dired--entry-link-name entry)))
        (goto-char (point-min)))
      (special-mode))
    (if other-window
        (display-buffer buffer)
      (pop-to-buffer buffer))))

(defun archive-dired--visit-entry (entry &optional other-window)
  "Visit ENTRY using the hidden archive reader."
  (let ((backend archive-dired--backend-buffer)
        (kind archive-dired--backend-kind)
        (index (archive-dired--entry-index entry))
        (type (archive-dired--entry-kind entry)))
    (unless (buffer-live-p backend)
      (user-error "Archive reader buffer no longer exists"))
    (cond
     ((eq type 'symlink)
      (archive-dired--show-link-info entry other-window))
     ((and (eq kind 'tar) (eq type 'hardlink))
      (archive-dired--visit-entry (archive-dired--resolve-hardlink entry)
                                  other-window))
     ((eq kind 'tar)
      (with-current-buffer backend
        (goto-char (point-min))
        (forward-line index)
        (if other-window (tar-extract t) (tar-extract))))
     (t
      (with-current-buffer backend
        (unless (archive-goto-file (archive-dired--entry-source-name entry))
          (user-error "Archive member disappeared: %s"
                      (archive-dired--entry-source-name entry)))
        (if other-window (archive-extract t) (archive-extract)))))))

(defun archive-dired-find-file ()
  "Enter directory at point or visit the current archive member."
  (interactive)
  (let ((entry (archive-dired--entry-at-point)))
    (unless entry (user-error "No archive member on this line"))
    (pcase (archive-dired--entry-kind entry)
      ('parent (archive-dired-up-directory))
      ('directory
       (setq archive-dired--subdir (concat (archive-dired--entry-name entry) "/"))
       (archive-dired--render))
      ((or 'file 'symlink 'hardlink)
       (archive-dired--visit-entry entry))
      (_ (user-error "This archive member cannot be visited")))))

(defun archive-dired-find-file-other-window ()
  "Visit the current file in another window."
  (interactive)
  (let ((entry (archive-dired--entry-at-point)))
    (unless (and entry (memq (archive-dired--entry-kind entry)
                             '(file symlink hardlink)))
      (user-error "No visitable archive member at point"))
    (archive-dired--visit-entry entry t)))

(defun archive-dired-mouse-find-file (event)
  "Visit the archive member clicked in EVENT."
  (interactive "e")
  (mouse-set-point event)
  (archive-dired-find-file))

(defun archive-dired-copy-name ()
  "Copy full archive member name at point to the kill ring."
  (interactive)
  (let ((entry (archive-dired--entry-at-point)))
    (unless entry (user-error "No archive member at point"))
    (kill-new (archive-dired--entry-name entry))
    (message "Copied %s" (archive-dired--entry-name entry))))

(defun archive-dired-sort ()
  "Cycle listing sort order by name, size, and time."
  (interactive)
  (setq archive-dired--sort-order
        (pcase archive-dired--sort-order
          ('name 'size) ('size 'time) (_ 'name)))
  (archive-dired--render)
  (message "Sorted archive by %s" archive-dired--sort-order))

(defun archive-dired-revert (&rest _ignore)
  "Re-read archive and retain marks for members that still exist."
  (interactive)
  (let ((old archive-dired--backend-buffer)
        (marks (mapcar #'archive-dired--entry-name
                       (cl-remove-if-not #'archive-dired--entry-marked
                                         archive-dired--entries)))
        new success)
    (unwind-protect
        (progn
          (setq new (archive-dired--make-backend archive-dired--archive-file))
          (let* ((kind (with-current-buffer new
                         (if (eq major-mode 'tar-mode) 'tar 'archive)))
                 (entries (archive-dired--collect-entries new kind)))
            (dolist (entry entries)
              (when (member (archive-dired--entry-name entry) marks)
                (setf (archive-dired--entry-marked entry) t)))
            (setq archive-dired--backend-buffer new
                  archive-dired--backend-kind kind
                  archive-dired--entries entries
                  new nil)
            (when (buffer-live-p old) (kill-buffer old))
            (archive-dired--render)
            (message "Re-read %s" archive-dired--archive-file)
            (setq success t)))
      (when (and (not success) (buffer-live-p new))
        (kill-buffer new)))))

;;; Extraction helpers

(defun archive-dired--safe-name (name)
  "Return NAME normalized for output, or signal if unsafe."
  (let ((normalized (archive-dired--normalize-name name)))
    (if (and normalized (not (string-empty-p normalized)))
        normalized
      (user-error "Unsafe archive member path: %s" name))))

(defun archive-dired--inside-p (path root)
  "Return non-nil if PATH is ROOT or is lexically beneath ROOT."
  (let ((path (expand-file-name path))
        (root (directory-file-name (expand-file-name root))))
    (or (equal path root)
        (string-prefix-p (file-name-as-directory root) path))))

(defun archive-dired--check-parents (root relative)
  "Reject symlinked or non-directory parent components for RELATIVE."
  (let ((parent root))
    (dolist (component (butlast (split-string relative "/" t)))
      (setq parent (expand-file-name component parent))
      (when (file-symlink-p parent)
        (user-error "Refusing to extract through symlink directory %s" parent))
      (when (and (file-exists-p parent) (not (file-directory-p parent)))
        (user-error "Destination path component is not a directory: %s" parent)))))

(defun archive-dired--link-target (entry root)
  "Return validated absolute target for symbolic-link ENTRY."
  (let* ((raw (archive-dired--entry-link-name entry))
         (portable (and (stringp raw) (subst-char-in-string ?\\ ?/ raw)))
         (link-path (expand-file-name
                     (archive-dired--safe-name (archive-dired--entry-name entry))
                     root))
         (target (and portable (not (string-empty-p portable))
                      (not (string-prefix-p "/" portable))
                      (not (string-prefix-p "~" portable))
                      (not (string-match-p "\\`[[:alpha:]]:" portable))
                      (not (memq 0 (string-to-list portable)))
                      (expand-file-name portable (file-name-directory link-path)))))
    (unless (and target (not (equal target link-path))
                 (archive-dired--inside-p target root))
      (user-error "Unsafe symbolic-link target in archive: %s" raw))
    (archive-dired--check-parents root (file-relative-name target root))
    (when (or (file-exists-p target) (file-symlink-p target))
      (let ((true-target (file-truename target)))
        (unless (archive-dired--inside-p true-target root)
          (user-error "Archive link resolves outside extraction root: %s" raw))))
    portable))

(defun archive-dired--root (directory)
  "Create DIRECTORY if necessary and return canonical root directory."
  (let ((directory (expand-file-name directory)))
    (unless (file-directory-p directory) (make-directory directory t))
    (file-name-as-directory (file-truename directory))))

(defun archive-dired--preflight (entries directory)
  "Validate ENTRIES against DIRECTORY and return (APPROVED ROOT)."
  (let* ((root (archive-dired--root directory))
         (case-fold (and (fboundp 'file-name-case-insensitive-p)
                         (file-name-case-insensitive-p root)))
         (seen (make-hash-table :test #'equal))
         normalized approved)
    (dolist (entry entries)
      (unless (archive-dired--entry-extractable-p entry)
        (user-error "Unsupported archive entry: %s" (archive-dired--entry-name entry)))
      (let* ((name (archive-dired--safe-name (archive-dired--entry-name entry)))
             (key (if case-fold (downcase name) name))
             (target (expand-file-name name root))
             (kind (archive-dired--entry-kind entry)))
        (unless (archive-dired--inside-p target root)
          (user-error "Archive member escapes extraction directory: %s" name))
        (when (gethash key seen)
          (user-error "Duplicate archive destination: %s" name))
        (puthash key t seen)
        (archive-dired--check-parents root name)
        (when (and (or (file-exists-p target) (file-symlink-p target))
                   (if (eq kind 'directory)
                       (or (file-symlink-p target) (not (file-directory-p target)))
                     (file-directory-p target)))
          (user-error "Destination type conflict: %s" target))
        (when (and (file-exists-p target) (not (file-symlink-p target))
                   (not (eq kind 'directory)) (not (file-regular-p target)))
          (user-error "Refusing to replace non-regular file: %s" target))
        (push (list entry name target kind) normalized)))
    ;; A non-directory member cannot also be the parent of another member.
    (dolist (item normalized)
      (let* ((entry (nth 0 item))
             (name (nth 1 item))
             (key (if case-fold (downcase name) name))
             (prefix (concat key "/")))
        (unless (eq (nth 3 item) 'directory)
          (when (cl-some (lambda (other)
                           (let ((other-name (nth 1 other)))
                             (and (not (eq item other))
                                  (string-prefix-p
                                   prefix (if case-fold (downcase other-name)
                                            other-name)))))
                         normalized)
            (user-error "Archive path conflict: %s is also a parent directory" name)))))
    ;; Validate link destinations and hard-link source names before writing.
    (dolist (entry entries)
      (pcase (archive-dired--entry-kind entry)
        ('symlink (when (eq archive-dired--backend-kind 'tar)
                    (archive-dired--link-target entry root)))
        ('hardlink
         (let ((source (archive-dired--safe-name
                        (archive-dired--entry-link-name entry))))
           (unless (archive-dired--inside-p (expand-file-name source root) root)
             (user-error "Unsafe hard-link target: %s" source))
           (archive-dired--check-parents root source)))))
    ;; Ask once per conflict, before staging.
    (dolist (item (nreverse normalized))
      (let* ((entry (nth 0 item)) (target (nth 2 item)) (kind (nth 3 item))
             (exists (or (file-exists-p target) (file-symlink-p target))))
        (cond ((or (eq kind 'directory) (not exists)) (push entry approved))
              ((eq archive-dired-overwrite-policy 'overwrite) (push entry approved))
              ((eq archive-dired-overwrite-policy 'skip) nil)
              ((eq archive-dired-overwrite-policy 'ask)
               (when (yes-or-no-p (format "Overwrite %s? " target))
                 (push entry approved)))
              (t (error "Invalid `archive-dired-overwrite-policy': %S"
                        archive-dired-overwrite-policy)))))
    (list (nreverse approved) root)))

(defun archive-dired--entry-target (entry root)
  "Return destination path for ENTRY under ROOT."
  (expand-file-name (archive-dired--safe-name (archive-dired--entry-name entry))
                    root))

(defun archive-dired--ensure-parent (entry root)
  "Create ENTRY's parent directory under ROOT, after checking it."
  (let* ((name (archive-dired--safe-name (archive-dired--entry-name entry)))
         (target (expand-file-name name root))
         (parent (file-name-directory target)))
    (archive-dired--check-parents root name)
    (when (and parent (not (file-directory-p parent)))
      (make-directory parent t))))

(defun archive-dired--path-depth (name)
  "Return number of components in NAME."
  (length (split-string name "/" t)))

(defun archive-dired--make-staging-directory (entries root)
  "Create private staging directory under ROOT without colliding with ENTRIES."
  (let (stage)
    (dotimes (_ 30)
      (unless stage
        (let* ((candidate (make-temp-file
                           (expand-file-name ".archive-dired-stage-" root) t))
               (relative (file-relative-name candidate root))
               (case-fold (and (fboundp 'file-name-case-insensitive-p)
                               (file-name-case-insensitive-p root)))
               (stage-key (if case-fold (downcase relative) relative))
               (collision
                (cl-some (lambda (entry)
                           (let* ((name (archive-dired--safe-name
                                         (archive-dired--entry-name entry)))
                                  (name-key (if case-fold (downcase name) name)))
                             (or (equal name-key stage-key)
                                 (string-prefix-p (concat stage-key "/") name-key)
                                 (string-prefix-p (concat name-key "/") stage-key))))
                         entries)))
          (if collision (delete-directory candidate t)
            (setq stage candidate))))
    (or stage (error "Could not allocate private archive staging directory")))))

(defun archive-dired--copy-arc-member (entry target)
  "Extract archive-mode ENTRY to TARGET using Emacs' native archive handler."
  (with-current-buffer archive-dired--backend-buffer
    (unless (archive-goto-file (archive-dired--entry-source-name entry))
      (user-error "Archive member no longer exists: %s"
                  (archive-dired--entry-source-name entry)))
    (archive-copy-file (list (archive-dired--entry-source-name entry)) target)))

(defun archive-dired--copy-tar-member (entry target)
  "Extract TAR ENTRY to TARGET using `tar-copy'."
  (with-current-buffer archive-dired--backend-buffer
    (goto-char (point-min))
    (forward-line (archive-dired--entry-index entry))
    (tar-copy target)))

(defun archive-dired--read-link-payload (file)
  "Read symlink target bytes stored in FILE."
  (let ((bytes (with-temp-buffer
                 (set-buffer-multibyte nil)
                 (insert-file-contents-literally file)
                 (buffer-string))))
    (when (string-suffix-p "\0" bytes)
      (setq bytes (substring bytes 0 -1)))
    (when (string-empty-p bytes)
      (user-error "Archive contains an empty symbolic-link target"))
    (decode-coding-string
     bytes (with-current-buffer archive-dired--backend-buffer
             (or (and (boundp 'archive-file-name-coding-system)
                      archive-file-name-coding-system)
                 'utf-8)))))

(defun archive-dired--stage-file (entry staging index)
  "Extract regular file ENTRY to a safe staging name; return staging path."
  (let ((target (expand-file-name (format "member-%d" index) staging)))
    (if (eq archive-dired--backend-kind 'tar)
        (archive-dired--copy-tar-member entry target)
      (archive-dired--copy-arc-member entry target))
    (unless (or (file-exists-p target) (file-symlink-p target))
      (user-error "Archive reader did not create staged member %s"
                  (archive-dired--entry-name entry)))
    target))

(defun archive-dired--extract-hardlinks (entries root)
  "Create hard links described by ENTRIES under ROOT."
  (let ((pending (copy-sequence entries)) (progress t))
    (while (and pending progress)
      (setq progress nil)
      (let (remaining)
        (dolist (entry pending)
          (let* ((source-name (archive-dired--safe-name
                               (archive-dired--entry-link-name entry)))
                 (source (expand-file-name source-name root))
                 (target (archive-dired--entry-target entry root)))
            (archive-dired--check-parents root source-name)
            (if (and (file-regular-p source) (not (file-symlink-p source)))
                (progn
                  (archive-dired--ensure-parent entry root)
                  (add-name-to-file source target)
                  (setq progress t))
              (push entry remaining))))
        (setq pending (nreverse remaining))))
    (when pending
      (user-error "Could not resolve hard links: %s"
                  (mapconcat #'archive-dired--entry-name pending ", ")))))

(defun archive-dired--expand-hardlink-sources (entries)
  "Include regular members needed by selected TAR hard links."
  (let ((result (copy-sequence entries)) (changed t))
    (while changed
      (setq changed nil)
      (dolist (entry (copy-sequence result))
        (when (eq (archive-dired--entry-kind entry) 'hardlink)
          (let* ((name (archive-dired--normalize-name
                        (archive-dired--entry-link-name entry)))
                 (source (and name
                              (cl-find name archive-dired--entries
                                       :key #'archive-dired--entry-name
                                       :test #'equal))))
            (unless (and source
                         (memq (archive-dired--entry-kind source) '(file hardlink)))
              (user-error "Invalid hard-link source for %s"
                          (archive-dired--entry-name entry)))
            (unless (memq source result)
              (push source result)
              (setq changed t))))))
    (dolist (entry result)
      (when (eq (archive-dired--entry-kind entry) 'hardlink)
        (let ((cursor entry) seen)
          (while (eq (archive-dired--entry-kind cursor) 'hardlink)
            (when (memq cursor seen)
              (user-error "Cyclic TAR hard-link chain at %s"
                          (archive-dired--entry-name cursor)))
            (push cursor seen)
            (let* ((source-name (archive-dired--normalize-name
                                 (archive-dired--entry-link-name cursor)))
                   (source (and source-name
                                (cl-find source-name archive-dired--entries
                                         :key #'archive-dired--entry-name
                                         :test #'equal))))
              (unless (and source
                           (memq (archive-dired--entry-kind source)
                                 '(file hardlink)))
                (user-error "Invalid TAR hard-link dependency: %s" source-name))
              (setq cursor source))))))
    (nreverse result)))

(defun archive-dired--extract-entries (entries directory)
  "Extract ENTRIES to DIRECTORY.  Return number of extracted members."
  (unless entries (user-error "No archive members selected"))
  (when (eq archive-dired--backend-kind 'tar)
    (setq entries (archive-dired--expand-hardlink-sources entries)))
  (pcase-let* ((`(,approved ,root)
                (archive-dired--preflight entries directory)))
    (if (null approved)
        (progn (message "Nothing extracted (all existing files were skipped)") 0)
      (let ((stage (archive-dired--make-staging-directory approved root))
            staged links created-dirs)
        (unwind-protect
            (progn
              ;; Stage regular data before replacing any destination file.
              (let ((index 0) (link-index 100000))
                (dolist (entry approved)
                  (pcase (archive-dired--entry-kind entry)
                    ('file
                     (push (cons entry
                                 (archive-dired--stage-file entry stage index))
                           staged)
                     (setq index (1+ index)))
                    ('symlink
                     (let* ((raw-link
                             (if (eq archive-dired--backend-kind 'tar)
                                 (archive-dired--entry-link-name entry)
                               (let ((link-file
                                      (archive-dired--stage-file
                                       entry stage link-index)))
                                 (setq link-index (1+ link-index))
                                 (unwind-protect
                                     (if (file-symlink-p link-file)
                                         (file-symlink-p link-file)
                                       (archive-dired--read-link-payload link-file))
                                   (when (or (file-exists-p link-file)
                                             (file-symlink-p link-file))
                                     (delete-file link-file))))))
                            (link-record
                             (archive-dired--make-entry
                              :name (archive-dired--entry-name entry)
                              :link-name raw-link))
                            (safe-link (archive-dired--link-target link-record root)))
                       (push (cons entry safe-link) links)))))
              (setq staged (nreverse staged)
                    links (nreverse links))
              ;; Create all implicit and explicit directories, shallow first.
              (let ((dirs (cl-remove-if-not
                           (lambda (entry)
                             (eq (archive-dired--entry-kind entry) 'directory))
                           approved)))
                (dolist (entry (sort (copy-sequence dirs)
                                     (lambda (a b)
                                       (< (archive-dired--path-depth
                                           (archive-dired--entry-name a))
                                          (archive-dired--path-depth
                                           (archive-dired--entry-name b))))))
                  (let ((target (archive-dired--entry-target entry root)))
                    (archive-dired--ensure-parent entry root)
                    (unless (file-directory-p target)
                      (make-directory target t)
                      (push entry created-dirs)))))
              ;; Remove approved existing targets only after staging succeeded.
              (dolist (entry approved)
                (unless (eq (archive-dired--entry-kind entry) 'directory)
                  (let ((target (archive-dired--entry-target entry root)))
                    (when (or (file-exists-p target) (file-symlink-p target))
                      (delete-file target)))))
              ;; Install regular files first.
              (dolist (item staged)
                (let* ((entry (car item)) (source (cdr item))
                       (target (archive-dired--entry-target entry root)))
                  (archive-dired--ensure-parent entry root)
                  (rename-file source target t)
                  (when (integerp (archive-dired--entry-mode entry))
                    (set-file-modes target
                                    (logand (archive-dired--entry-mode entry) #o777)))
                  (when (archive-dired--entry-time entry)
                    (ignore-errors
                      (set-file-times target (archive-dired--entry-time entry))))))
              ;; Create validated symlinks only after regular files are in place.
              (dolist (item links)
                (let ((entry (car item))
                      (link-name (cdr item)))
                  (archive-dired--ensure-parent entry root)
                  (make-symbolic-link link-name
                                      (archive-dired--entry-target entry root))))
              ;; TAR hard links are installed after their regular sources.
              (when (eq archive-dired--backend-kind 'tar)
                (archive-dired--extract-hardlinks
                 (cl-remove-if-not (lambda (entry)
                                     (eq (archive-dired--entry-kind entry) 'hardlink))
                                   approved)
                 root))
              ;; Apply directory modes deepest first, only to directories we made.
              (dolist (entry (sort created-dirs
                                   (lambda (a b)
                                     (> (archive-dired--path-depth
                                         (archive-dired--entry-name a))
                                        (archive-dired--path-depth
                                         (archive-dired--entry-name b))))))
                (when (integerp (archive-dired--entry-mode entry))
                  (set-file-modes (archive-dired--entry-target entry root)
                                  (logand (archive-dired--entry-mode entry) #o777))))
              (message "Extracted %d archive entr%s to %s"
                       (length approved)
                       (if (= (length approved) 1) "y" "ies") root)
              (length approved))
          (when (file-directory-p stage) (delete-directory stage t))))))))

(defun archive-dired--expand-directory-selection (entries)
  "Expand selected directory entries to all their descendants."
  (let ((result (copy-sequence entries)))
    (dolist (entry entries)
      (when (eq (archive-dired--entry-kind entry) 'directory)
        (let ((prefix (concat (archive-dired--entry-name entry) "/")))
          (dolist (candidate archive-dired--entries)
            (when (and (archive-dired--entry-extractable-p candidate)
                       (string-prefix-p prefix (archive-dired--entry-name candidate))
                       (not (memq candidate result)))
              (push candidate result))))))
    (nreverse result)))

(defun archive-dired--selected-entries ()
  "Return marks or current entry, expanding directories and hard-link sources."
  (let ((marked (cl-remove-if-not #'archive-dired--entry-marked
                                  archive-dired--entries)))
    (archive-dired--expand-hardlink-sources
     (archive-dired--expand-directory-selection
      (or marked
          (let ((current (archive-dired--entry-at-point)))
            (if (and current (archive-dired--entry-extractable-p current))
                (list current)
              (user-error "No extractable archive member at point"))))))))

(defun archive-dired-extract-marked ()
  "Extract marked members (or current entry) to `default-directory'."
  (interactive)
  (archive-dired--extract-entries (archive-dired--selected-entries) default-directory))

(defun archive-dired-extract-to (directory)
  "Extract marked members (or current entry) to DIRECTORY."
  (interactive
   (list (read-directory-name "Extract to directory: " default-directory nil nil)))
  (archive-dired--extract-entries (archive-dired--selected-entries) directory))

(defun archive-dired-extract-all ()
  "Extract every supported member in the archive to `default-directory'."
  (interactive)
  (archive-dired--extract-entries
   (archive-dired--expand-hardlink-sources
    (cl-remove-if-not #'archive-dired--entry-extractable-p archive-dired--entries))
   default-directory))

(defun archive-dired-extract-all-to (directory)
  "Extract every supported member in the archive to DIRECTORY."
  (interactive
   (list (read-directory-name "Extract entire archive to directory: "
                              default-directory nil nil)))
  (archive-dired--extract-entries
   (archive-dired--expand-hardlink-sources
    (cl-remove-if-not #'archive-dired--entry-extractable-p archive-dired--entries))
   directory))

(provide 'archive-dired)

;;; archive-dired.el ends here
