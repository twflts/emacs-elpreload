;;; elpreload-fixture.el --- Shared fixtures of the elpreload tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 twofaults

;; Author: twofaults <twofaults@example.invalid>
;; Assisted-by: Claude:claude-sonnet-5-5
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; This file is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this file.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Helpers shared by the integration tests.

;;; Code:

(defun elpreload-fixture-copy-dotfiles (source target)
  "Copy the configuration SOURCE to TARGET without any installed elpreload.
A copy installed in `mylisps/' would shadow the code under test and would
stay loaded after the tests uninstall elpreload."
  (copy-directory source target nil t t)
  (let ((mylisps (expand-file-name "mylisps/" target)))
    ;; Never delete through a link that leads out of the copy.
    (when (and (file-directory-p mylisps)
               (file-in-directory-p mylisps target))
      (dolist (file (directory-files mylisps t "\\`elpreload"))
        (if (and (file-directory-p file) (not (file-symlink-p file)))
            (delete-directory file t)
          (delete-file file))))))

(provide 'elpreload-fixture)
;;; elpreload-fixture.el ends here
