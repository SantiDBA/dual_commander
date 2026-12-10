# Dual Commander

A two-pane (Norton Commander–style) file manager for macOS, written in SwiftUI.
Each pane can browse the local disk or a remote host over SSH/SFTP.

## Build & run

```bash
./scripts/build_app.sh          # builds build/DualCommander.app (release, ad-hoc signed)
open build/DualCommander.app
# or, for development:
swift run
```

Requires macOS 14+ and the Xcode command-line tools. No third-party dependencies.

## Keys

| Key | Action |
|-----|--------|
| Tab / ⌃Tab | Switch active pane |
| ⏎ / double-click | Open folder / open file with default app (remote files are downloaded to a temp dir first) |
| ⌫ / ⌘↑ | Parent folder |
| F2 | Rename |
| F3 | View the selected file (on a folder: open it) |
| F5 | Copy selection to the other pane |
| F6 | Move selection to the other pane |
| F7 | New folder |
| F8 / ⌘⌫ | Delete (local: Trash or permanent; remote: permanent) |
| ⌘R | Refresh |
| ⌘⇧. | Toggle hidden files |
| ⌘K | Connect active pane via SFTP |
| Esc | Cancel the running copy/move/download |

On a laptop keyboard, F-keys need `fn` unless "Use F1, F2, etc. keys as standard function keys" is enabled.

## SSH / SFTP

Remote panes use the system OpenSSH client (`/usr/bin/ssh`, `/usr/bin/sftp`), so
`~/.ssh/config` aliases, keys, ssh-agent, ProxyJump etc. all work. One ControlMaster
connection per pane is opened and every listing/command/transfer is multiplexed over it.

- Auth: keys/agent by default; an optional password is passed to the master via `SSH_ASKPASS` and kept only in memory.
- Unknown host keys are accepted on first connect (`StrictHostKeyChecking=accept-new`); changed keys are rejected.
- Listing uses GNU `find -printf`; hosts without it (macOS/BSD) fall back to `perl`.
- Copy/move between two different hosts is staged through a local temp directory.

## Transfer progress and cancel

Copies and moves show bytes done/total, throughput and ETA in the bottom bar, with a Cancel button (Esc).

- Local ↔ local uses `copyfile(3)` (APFS clones, xattrs/ACLs/permissions preserved like Finder); same-volume moves are plain renames.
- SFTP progress is sampled from the destination size (every 0.5 s locally, 1 s remotely), because `sftp` only prints its progress meter on a TTY.
- Cancel terminates the `sftp`/`ssh` client (a same-host remote `cp` is killed through a pidfile) and removes the partially written destination item. Items finished before the cancel are kept; the source of a move is never deleted unless that item finished.

## Viewer (F3)

F3 opens the selected file in its own window, read-only. Local and remote files work the same way.

- Text mode detects UTF-8 (BOM stripped), UTF-16 (BOM) and falls back to ISO Latin-1; a NUL byte marks the file as binary, which opens in Hex mode (`hexdump -C` layout).
- Reads at most the first 8 MB (remote: `head -c` over the existing SSH connection); hex mode renders the first 1 MB. The header says when the view is truncated.
- ⌘F opens the find bar; Wrap toggles line wrapping; Esc or ⌘W closes the window.
- Only regular files open: sockets, FIFOs and devices are refused instead of blocking the read.

## Tests

```bash
swift test                                   # unit tests (SSH integration tests are skipped)
eval "$(scripts/test_sshd.sh start)"         # throwaway sshd on 127.0.0.1:2222 + temp agent
swift test                                   # now also runs the SSH integration tests
scripts/test_sshd.sh stop
```

## Architecture

- `Model/FileSystemProvider.swift` — provider protocol + `Transfer` (copy/move with progress, polling, cancel cleanup)
- `Model/TransferProgress.swift` — thread-safe byte counter + UI snapshot (throughput, ETA)
- `Model/LocalCopier.swift` — `copyfile(3)`-based local copy/move with progress and cancel
- `Model/LocalProvider.swift` — FileManager-backed local disk
- `Model/FileDocumentLoader.swift` — viewer helpers: text/binary classification, decoding, hex dump, capped local read
- `Model/SSHProvider.swift` — SSH/SFTP provider (actor), process runner, `~/.ssh/config` host list
- `Model/PaneModel.swift`, `Model/AppModel.swift` — pane state and file operations
- `Views/` — SwiftUI panes, function bar, SFTP connect sheet, `ViewerView` (F3 window)

## Known limitations

- SFTP progress is sampled, so it advances in steps; a cancelled remote directory transfer removes the whole partially copied directory.
- "Replace" on conflict replaces the whole item (no directory merge).
- Keyboard-interactive / 2FA auth is not supported (use keys or ssh-agent).
- The GNU `find` listing/size paths have only been exercised in code review, not against a live Linux host (the `perl` fallbacks are tested).
- UI is English-only (no localization yet).
- macOS asks for folder-access permission (Desktop, Documents, Downloads…) the first time a pane opens them.

## Roadmap ideas

- Multiple tabs per pane
- Quick editor (F4)
- Search / filter in the current folder
- Permissions (chmod) / owner editor, file info panel
- Bookmarks / favorite locations, saved SSH connections
- Folder compare / sync between panes
- Directory size calculation
- Spanish localization
