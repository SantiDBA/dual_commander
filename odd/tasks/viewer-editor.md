# F3 viewer and F4 quick editor

## Objective
F3 opens the selected file in a read-only viewer; F4 opens it in a quick text editor that saves back. Both work for local and remote (SFTP) files.

## Problem
Today the only way to look at a file is opening it in another app; for remote files that downloads a temp copy and edits are never written back.

## Why
Glancing at logs/configs on servers and making a quick edit is the core reason to have remote panes.

## Scope
- In: viewer window (monospaced, find bar, text or hex mode, size cap); editor window (dirty tracking, ⌘S save, close confirmation, keeps original encoding); remote save = upload over the original with a "changed on server" check.
- Out: syntax highlighting, multiple tabs per viewer, editing binary/hex, very large files (beyond the cap).

## Constraints
- Viewer reads at most 8 MiB; editor refuses files over 8 MiB or binary files.
- Remote save must not change the remote file's permissions.
- Text decoding: UTF-8, then UTF-16 (BOM), then ISO Latin-1 fallback; save in the same encoding.

## Design
- `FileDocumentLoader` (pure): `classify(data) -> .text(String, encoding) | .binary`, `hexDump(data, limit)`.
- `OpenedFile` model: provider, remote path, local working copy, encoding, original mtime/size, text, isDirty.
- AppModel keeps `openedFiles: [UUID: OpenedFile]`; windows are `WindowGroup(id: "file", for: UUID.self)`.
- Text view: `NSTextView` wrapper (`usesFindBar`, no smart quotes / auto-replacement).
- Remote: download to temp; on save, compare the current remote mtime/size with the originals → if changed, ask "Overwrite / Cancel"; then `sftp put` without `-p`.
- Provider additions: `stat(path)` (size + mtime) and `readFile` / `writeFile` helpers built on existing transfer code.

## Tasks
| ID | Task | Acceptance criteria | Status |
|----|------|---------------------|--------|
| VE-1 | Text/binary classification + decoding | unit tests: UTF-8, UTF-16 BOM, Latin-1 fallback, NUL → binary, empty file = text | done (`66744e9`) |
| VE-2 | Hex dump | unit test: offset/hex/ASCII columns for a known 20-byte input | done (`66744e9`) |
| VE-3 | Save round-trip keeps encoding | unit test: Latin-1 file edited and saved stays Latin-1 bytes | done (`27ea6e0`) |
| VE-4 | `stat` on both providers + remote-changed check | unit test (local) + integration (temp sshd) | done: `readPrefix` (`d1cc29e`), `fileStamp` + in-place `writeFile` (`c6b897a`), changed-on-disk check (`2c348f6`) |
| VE-5 | Viewer window (F3) | manual: local + remote text file opens, ⌘F find works, binary shows hex | done (`d1cc29e`); remote covered by integration test, not by hand |
| VE-6 | Editor window (F4) with save + dirty prompt | manual + integration: remote edit saved, remote perms unchanged | done (`2c348f6`, `4b8af61`); remote save covered by integration test, not by hand |
| VE-7 | README update | keys table + behaviour documented | done (`f641ab7`, `ccd520b`) |

## TDD
- Mode: on for VE-1…VE-4; manual for VE-5/VE-6 windows.
- Runner: `swift test`; SSH integration via the temp `sshd` harness.

## Delivery forecast
- Slice 1 (~350 lines): VE-1…VE-4.
- Slice 2 (~350 lines): VE-5…VE-7.

## Evidence / progress / next step
- VE-1/VE-2: RED observed ("cannot find 'FileDocumentLoader' in scope"), GREEN 11/11 — commit `66744e9`.
- VE-4 (readPrefix part): RED observed ("value of type 'SSHProvider' has no member 'readPrefix'"); integration test checks a byte-exact 1 MiB read, truncation at 1000 bytes, and a path with a quote.
- Non-regular files: RED observed (the local FIFO test hung on open and had to be killed); fixed with an `O_NONBLOCK` open plus an `fstat` S_IFREG check, and a remote `[ -f ]` guard; local and remote FIFO tests pass.
- VE-5 by hand in the built app (window captures only):
  - a.txt shows UTF-8 "café ✓"; ⌘F finds "line" (1 match, highlighted)
  - b.bin opens straight in Hex with the `cafebabe` header and the label "binary"
  - a socket gives "Cannot open"; F3 on a folder enters it
  - Esc closes the viewer
  - File › New Viewer Window is replaced by Close Window (⌘W)
- Suite: `eval "$(scripts/test_sshd.sh start)"; swift test` → 32/32 pass in ~5.9 s (~9.7 s wall incl. build); no stray sshd.
- Design deviation: the viewer reads its prefix directly (`readPrefix`) and uses `WindowGroup(id: "viewer")` + `AppModel.viewers`; `OpenedFile` / `id: "file"` remain the plan for the F4 editor.
- Not verified by hand: viewing a remote file in the UI (covered only by the integration test).
- VE-3: TextFormat decode/encode tests (Latin-1 stays Latin-1, UTF-8 BOM kept, UTF-16 LE/BE byte order kept, unencodable Latin-1 → nil); written test-first, GREEN — commit `27ea6e0`. Exact RED messages for VE-3/VE-4/VE-6 were not recorded.
- VE-4: `fileStamp` (local via FileManager; remote `stat -L -c` with BSD `stat -f` fallback) and in-place `writeFile` (local: atomic write of the symlink target, mode restored; remote: `mktemp` + byte-count check + `cat >` over the target, so inode/mode/owner/symlinks are kept) — commit `c6b897a`. Integration tests use the temp sshd on macOS, so only the BSD `stat -f` path is exercised; GNU `stat -c` is untested.
- VE-6 model: `EditorDocument` (7 tests: load, binary / over-8 MiB refused, save keeps encoding, changed-on-disk detected, overwrite, unencodable Latin-1 error) — commit `2c348f6`.
- VE-6 UI by hand in the built app (window captures only, Latin-1 file, mode 0640):
  - F4 opens the editor showing "ISO Latin-1"; typed `"q" -- x` stays straight quotes and a double hyphen
  - "Edited" label and close-button dot appear; ⌘S saves with byte `e9` intact and mode `-rw-r-----` kept; Save disables afterwards; the pane refreshes to the new size
  - external append, then ⌘S → "changed on disk" alert; Cancel (the default) leaves the file untouched, Overwrite replaces it
  - close button → Save / Cancel / Don't Save; Save saves and then closes
  - ⌘Q with unsaved changes → "“latin.txt” has unsaved changes." with Cancel / Quit Anyway
- Fixes found while testing: the conflict alert first defaulted to Overwrite (Return would overwrite) → reordered to Cancel-first; windows restored after a relaunch showed "This file is no longer open" → viewer and editor windows without a document now dismiss themselves.
- Suite: 52/52 pass in ~5.85 s (~16 s wall incl. build), 0 skipped, with the temp sshd.
- Design deviations: the editor uses `EditorDocument` + `WindowGroup(id: "editor")` + `AppModel.editors` instead of `OpenedFile` / `id: "file"`; it reads the file directly (no local working copy); remote save is a `cat >` script over the mux connection instead of `sftp put`.
- Not verified by hand: editing a remote file in the UI (covered by integration tests); typing non-ASCII (osascript cannot type it).
- Next step: saved connections (SC-1…SC-6, `odd/tasks/saved-connections.md`).

## Log
- 2026-12-10: doc created.
- 2026-12-10: VE-1/VE-2 (`66744e9`); viewer F3 VE-5 + readPrefix (`d1cc29e`). FIFO hang found during review and fixed with tests.
- 2026-12-10: F4 editor — VE-3 (`27ea6e0`), VE-4 (`c6b897a`), VE-6 (`2c348f6`, `4b8af61`), VE-7 (`ccd520b`). All tasks done.
