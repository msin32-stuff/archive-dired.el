# archive-dired.el
Unified archive backend in dired style

`archive-dired.el` is a **standalone Dired-style major mode** for archive
browsing. The visible buffer is `archive-dired-mode`, with its own listing,
virtual-directory navigation, marking, sorting, and extraction commands. It
is not a minor-mode layer over either `archive-mode` or `tar-mode`.

The built-in Emacs archive and TAR readers are used only in a hidden backend
buffer to parse member metadata and extract member data. The user-facing
browser is implemented by `archive-dired-mode` itself.

## Install and open

Put `archive-dired.el` on your `load-path` and add:

```elisp
(require 'archive-dired)
```

Open an archive:

```text
M-x archive-dired RET /path/to/archive.zip RET
```

## Dired-style keys

| Key | Action |
|---|---|
| `RET` / `f` | Enter directory or visit member |
| `o` | Visit member in another window |
| `^` | Go to parent directory inside archive |
| `n` / `p` / `SPC` / `DEL` | Move through listing |
| `m` | Mark current entry and move down |
| `u` | Unmark current entry and move down |
| `t` | Toggle marks in current virtual directory |
| `U` / `M-DEL` | Unmark all entries |
| `* !` | Mark all supported entries in archive |
| `* ?` | Unmark all entries |
| `C` | Extract marks (or current entry) to a chosen directory |
| `X x` | Extract marks (or current entry) to `default-directory` |
| `X t` | Extract marks (or current entry) to a chosen directory |
| `X a` | Extract entire archive to `default-directory` |
| `X A` | Extract entire archive to a chosen directory |
| `g` | Re-read archive, retaining marks by member name |
| `s` | Cycle sorting by name, size, and time |
| `w` | Copy full member name to kill ring |
| `q` | Quit archive browser |

As in Dired, extraction commands use marked members or the current member
when no marks exist. Marking a directory selects all its descendants.
`X a` and `X A` always extract the whole archive, ignoring marks.

## Lisp commands

```elisp
(archive-dired-extract-marked)
(archive-dired-extract-to "/tmp/unpacked/")
(archive-dired-extract-all)
(archive-dired-extract-all-to "/tmp/unpacked/")
```

`archive-dired-overwrite-policy` controls existing files:

- `ask` (default): prompt before replacing each existing file.
- `overwrite`: replace existing regular files and links.
- `skip`: leave existing files untouched.

## Format support

TAR variants use Emacs' built-in `tar-mode` parser and `tar-copy` member
reader. Other archive formats recognized by Emacs' built-in `arc-mode`
handlers use `archive-mode` metadata and `archive-copy-file` for member data.
The available formats therefore follow the current Emacs build and the
helper programs required by its built-in handlers. This is not a promise of
support for every possible archive format.

Regular files and directories are supported. TAR symbolic links are shown as link information, and hard links are followed
to their regular-file source when visited. Other archive symlinks are interpreted from
the staged link payload when the archive metadata identifies them as Unix
symlinks. Device nodes, FIFOs, and unsupported special TAR entries are shown
but are not extractable.

## Extraction safety and limitations

Archive member paths are normalized and checked: absolute paths, drive paths,
leading `~`, NULs, and `..` components are rejected. Duplicate output names
and file/directory prefix conflicts are rejected. Existing symlinked parent
directories are rejected. File data is staged under unique temporary names
inside the destination before installation, so archive member names are never
used as staging paths. Regular files are installed before links; TAR symlinks
must resolve within the extraction root, and hard links must resolve to a
regular file there.

This is an initial implementation of a new major mode, not a byte-for-byte
replacement for every operation in Dired. It currently focuses on browsing,
marking, visiting, and extraction rather than modifying archive contents.

## Testing status

Requires Emacs 29.4 or later because it uses structured
`archive--file-desc` interface. This package has not been tested extensively.
