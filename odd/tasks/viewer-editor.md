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
| VE-1 | Text/binary classification + decoding | unit tests: UTF-8, UTF-16 BOM, Latin-1 fallback, NUL → binary, empty file = text | todo |
| VE-2 | Hex dump | unit test: offset/hex/ASCII columns for a known 20-byte input | todo |
| VE-3 | Save round-trip keeps encoding | unit test: Latin-1 file edited and saved stays Latin-1 bytes | todo |
| VE-4 | `stat` on both providers + remote-changed check | unit test (local) + integration (temp sshd) | todo |
| VE-5 | Viewer window (F3) | manual: local + remote text file opens, ⌘F find works, binary shows hex | todo |
| VE-6 | Editor window (F4) with save + dirty prompt | manual + integration: remote edit saved, remote perms unchanged | todo |
| VE-7 | README update | keys table + behaviour documented | todo |

## TDD
- Mode: on for VE-1…VE-4; manual for VE-5/VE-6 windows.
- Runner: `swift test`; SSH integration via the temp `sshd` harness.

## Delivery forecast
- Slice 1 (~350 lines): VE-1…VE-4.
- Slice 2 (~350 lines): VE-5…VE-7.

## Evidence / progress / next step
- Progress: not started (after transfer-progress-cancel).
- Next step: VE-1.

## Log
- 2026-12-10: doc created.
