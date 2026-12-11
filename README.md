# Dual Commander

A two-pane (Norton Commander–style) file manager for macOS, written in SwiftUI.
Each pane can browse the local disk, a remote host over SSH/SFTP, Amazon S3 (or an S3-compatible store), or an SMB share.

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
| ⏎ / double-click | Open folder / browse a zip or tar archive / open file with default app (remote files are downloaded to a temp dir first) |
| ⌫ / ⌘↑ | Parent folder |
| F2 | Rename (with several items marked/selected: Multi-Rename) |
| ⇧F2 | Multi-Rename the marked/selected items by mask, find/replace and case, with a preview |
| F3 | View the selected file (on a folder: open it) |
| F4 | Edit the selected text file (on a folder: open it) |
| ⇧F4 | Edit the selected file in another app; remote saves are uploaded back |
| ⌘Y | Quick Look the marked/selected items (remote files up to 50 MB are downloaded first, quarantined) |
| ⌥⌘C | Copy the full paths of the marked/selected items (also in the context menu) |
| ⌥⌘T | Open Terminal in the active pane's folder (SFTP panes: an ssh session there) |
| F5 | Copy selection to the other pane |
| F6 | Move selection to the other pane |
| F7 | New folder |
| F8 / ⌘⌫ | Delete (local: Trash or permanent; remote: permanent); the confirmation counts the files, folders and bytes it removes |
| ⌘R | Refresh |
| ⌘⇧. | Toggle hidden files |
| ⌘K | Connect active pane via SFTP |
| ⇧⌘K | Connect active pane to S3 |
| ⌥⌘K | Connect active pane to an SMB share |
| ⌘D | Bookmark the active pane's folder |
| ⌘T | New tab in the active pane, on the same folder and connection |
| ⌘W | Close the active pane's tab (the window when it has a single tab) |
| ⇧⌘] / ⇧⌘[ | Next / previous tab of the active pane |
| ⇧⌘F | Find files by name and/or contents in the active pane's folder and its subfolders |
| ⌘I | Get Info: permissions, owner/group, folder size, SHA-256 of the selected item |
| ⇧⌘C | Compare the two panes' folders (marks what differs) |
| ⌥⌘S | Synchronize the two panes' folders |
| Esc | Cancel the running copy/move/download |

On a laptop keyboard, F-keys need `fn` unless "Use F1, F2, etc. keys as standard function keys" is enabled.

## SSH / SFTP

Remote panes use the system OpenSSH client (`/usr/bin/ssh`, `/usr/bin/sftp`), so
`~/.ssh/config` aliases, keys, ssh-agent, ProxyJump etc. all work. One ControlMaster
connection per pane is opened and every listing/command/transfer is multiplexed over it.

- Auth: keys/agent by default; an optional password is passed to the master via `SSH_ASKPASS`; it stays in memory only, unless you choose to remember it in the Keychain for a saved connection.
- Identity file: an optional private key (`IdentityFile`), chosen with Choose… (starts in `~/.ssh`).
- Jump host: optional `[user@]host[:port]`; the connection is tunnelled through it with the app's own `ProxyCommand` (`ssh -W`), so the jump hop gets the same strict host-key checking. The jump hop uses keys/agent only (no password prompt); if its host key is not yet known, connect to the jump host directly once to trust it.
- Use sudo (FEAT-9b): every command runs as `sudo -n -- sh -c '…'` and file transfers use `sftp -s "sudo -n <sftp-server>"`, so the pane works as root. Only passwordless sudo (`NOPASSWD` in sudoers) is supported: the app never sends a password, and when `sudo -n` asks for one the connection fails at connect with a clear message. The sftp-server path is found at connect (common OpenSSH locations). A sudo connection is a separate endpoint (`ssh://user@host:port?sudo`) for saved connections, bookmarks and session restore; the title shows `(sudo)`. Open in Terminal still opens a normal (non-sudo) shell.
- Lost connection: when the SSH master ends after it worked (network drop, sleep, server restart), the pane shows "connection lost" with a Reconnect button. Nothing reconnects silently, so a new host-key prompt or login never appears in the middle of an operation.
- Unknown host keys are accepted on first connect (`StrictHostKeyChecking=accept-new`); changed keys are rejected.
- Listing uses GNU `find -printf`; hosts without it (macOS/BSD) fall back to `perl`.
- Copy/move between two different hosts is staged through a local temp directory.

## S3

Connect S3… (⇧⌘K, or the pane's source menu) points a pane at Amazon S3 or an S3-compatible
endpoint (MinIO and the like) through the `aws` CLI (`brew install awscli`).

- Credentials stay with the CLI: pick a profile from `~/.aws/config` / `~/.aws/credentials` (or leave
  it empty for the default chain: env, SSO, instance role). The app never asks for or stores keys.
- Region and Endpoint URL are optional (path-style endpoints, `http(s)://` only). Profile, region,
  bucket and endpoint are validated before they reach the CLI, so none can be read as an option.
- The root lists the buckets. When listing buckets is denied, give a Bucket and the pane opens there.
- Folders are key prefixes. New Folder writes a `name/` marker object, so empty folders survive;
  copies, moves and downloads keep the markers. Buckets are never created or deleted.
- F5/F6 between S3 and local or SFTP panes download/upload (remote ↔ remote is staged locally);
  between two S3 panes of the same profile/endpoint the copy stays server-side (`aws s3 cp/mv`).
- F3, F4, ⇧F4, Quick Look, rename, delete (permanent) and Multi-Rename work. Get Info, Find Files
  and Open in Terminal are not available on S3. The pane is restored with the session.

## SMB

Connect SMB… (⌥⌘K, or the pane's source menu) asks for server, share, and optionally user,
domain, port and password, then mounts `smb://[domain;]user@server[:port]/share` with NetFS into a
private folder (`$TMPDIR/dcmd-smb-<id>/<share>`, mode 0700) and opens it as a local pane, so every
local feature works on it.

- The password goes to macOS in memory only (never on a command line or in a file) and is not
  saved; leave it empty to let macOS show its own sign-in dialog (which can use the Keychain).
- A share that is already mounted (Finder, another app) is reused and never unmounted by the app.
- Disconnect SMB Share (menu or the pane's source menu) sends every tab inside the share to its
  home folder, unmounts it and removes the private folder. Owned shares are unmounted on quit.
- SMB panes are not reopened with the session (the temporary mount is gone); they fall back to home.

## Tabs

Each pane can hold several tabs (⌘T, or **+** in the tab bar). A tab bar appears above a pane
once it has more than one. Each tab keeps its own folder, selection, marks, sort and history.
A new tab on a remote pane reuses the same SSH connection; the connection closes when the last
tab using it closes or switches elsewhere. Tabs are saved in the session, and restored remote tabs
on the same server share one connection again.

## Compare and synchronize

- Compare Folders (⇧⌘C) matches the shown items of both panes by name. Each pane's marks are replaced
  with what it has that the other lacks or has older; F5 then copies the marks across. Times within
  2 s count as equal. A file on one side and a folder on the other, or equal times with different
  sizes, are reported but never marked. Folders on both sides are not compared by time.
- Synchronize Folders… (⌥⌘S) previews, then copies, the missing and newer items left → right,
  right → left or both ways, optionally into subfolders present on both sides. It never deletes an
  item that exists on only one side; an older item it replaces goes to the Trash when local. Hidden
  items take part only when both panes show them. Copies keep their modification times, so a second
  sync finds nothing to do. Works across local and remote panes.
- Both panes on the same folder, or one folder inside the other, are refused.

## Saved connections and bookmarks

Each pane's source menu (the title button in the pane header) lists bookmarks for the current location, saved connections, `~/.ssh/config` hosts, and a Remove submenu.

- Save a connection by turning on "Save connection" in the SFTP connect sheet (⌘K) and giving it a name. It is saved only after the connection succeeds, so typos never reach the menu. Saving the same user@host:port again updates the existing entry.
- "Remember password in Keychain" stores the password as a generic-password item (service `local.dualcommander`, one per connection). The password is never written to disk by the app.
- Bookmark This Folder (⌘D) bookmarks the active pane's folder. Bookmarks belong to one endpoint (local disk, or one user@host:port), so a pane only shows the bookmarks of where it is connected.
- Edit Connection › … changes a saved connection (name, host, user, port, start path, identity file, jump host, Use sudo, and keep / change / remove the Keychain password). Its bookmarks follow it when user@host:port changes; a user@host:port another saved connection already uses is refused.
- Remove › … deletes a bookmark or a saved connection; removing a connection also deletes its Keychain item.
- Everything is stored in `~/Library/Application Support/DualCommander/connections.json`. If that file is unreadable, the app starts empty and moves the file aside to `connections.json.bad`.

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

## Editor (F4)

F4 opens the selected file in a plain-text editor window; ⌘S saves it back, locally or over SFTP.

- The file is written in the encoding it was read in (UTF-8 with or without BOM, UTF-16 LE/BE, ISO Latin-1) and line endings are kept as typed. Text a Latin-1 file cannot store is refused with a message instead of being dropped.
- Binary files and files over 8 MB are refused; use F3 for those.
- Before saving, size and modification time are compared with what was read; if the file changed on disk or on the server you choose between Cancel (default) and Overwrite.
- Saving replaces the contents in place: permissions, owner and symlinks are kept. Remote saves stream into a temp file on the server, check the byte count, then copy over the target, so a dropped connection never leaves it half-written.
- Smart quotes, dashes, text replacement and autocorrect are off; undo and the find & replace bar (⌘F) work as usual.
- Closing a window with unsaved changes asks Save / Don't Save / Cancel; quitting with unsaved editors asks before discarding them.

## Edit externally (⇧F4)

⇧F4 (Commander › Edit Externally, or the context menu) opens the selected file in its default app.

- Remote files are downloaded into a private (owner-only, quarantined) temp folder. That folder is
  watched, and every save of the copy is uploaded back over the existing connection, through the
  same temp-file-and-verify write the F4 editor uses. The pane showing the folder reloads.
- Before each upload the server file's size and modification time are compared with the last
  download or upload. If it changed, nothing is uploaded: you choose Overwrite, Keep Server Copy
  (stops watching), or Later.
- The bottom bar lists the files being watched, with Stop Watching, Retry Upload and Overwrite.
  The connection stays open while a file is watched; the copies are removed when the app quits.
- Scripts and executables open in the default plain-text editor instead of their default app, so
  editing never runs them. Local files open in place (nothing to upload). Files over 50 MB are refused.

## Get Info (⌘I)

Commander › Get Info… (or the context menu) shows one item's kind, size, modification date, owner
and group; symlinks are followed.

- Permissions: a read/write/execute grid for owner, group and others, plus an octal field (press
  Return to apply it). Setuid, setgid and sticky bits are shown and kept.
- Owner and group are editable; Apply changes only what you edited. Unknown names are refused.
  Changing the owner usually needs root, so on most systems only the group (to one you belong to)
  can be changed.
- Folders: Calculate counts files, folders and bytes below it. Files: Compute shows the SHA-256.
- Remote panes run `stat`, `chmod`, `chown`/`chgrp` and `sha256sum` (or `shasum -a 256`) over the
  SSH connection; every name and path is quoted, never interpreted by the shell.

## Find files (⇧⌘F)

Commander › Find Files… searches the active pane's folder and everything below it.

- Name: case-insensitive; plain text matches anywhere in the name, `*`, `?` and `[…]` make it a glob
  (`*.log`). Empty matches every name.
- Containing (optional): only regular files that contain the text (ASCII letters ignore case) are
  listed; binary files (a NUL byte in the first 8 KB) are skipped.
- Hidden items, and everything inside hidden folders, are skipped unless "Include hidden" is on.
  Symlinks are never followed; local packages (apps, bundles) are matched by name but not entered.
- Remote panes run one `find` (plus `grep -lIF` for contents) over the existing SSH connection; the
  name and text are quoted, never interpreted by the shell. Stop terminates it.
- At most 2000 matches are listed. Double-click a match, or Show in Pane, to open its folder in the
  pane with the match selected.

## Archives

Return (or double-click) on a `.zip`, `.jar`, `.tar`, `.tgz`/`.tar.gz`, `.tbz`/`.tbz2`/`.tar.bz2` or
`.txz`/`.tar.xz` file browses it as a folder; the tab shows the archive's name and `..` (or ⌫) at its
root goes back to the folder it came from, with the archive selected.

- Archives are read-only: rename, delete, new folder, F4 and copying or moving into them are refused.
  Copy (F5) extracts the selected files or folders to the other pane, local or SFTP; moving out is
  refused (copy instead). F3, Quick Look, Get Info and opening a file work as usual.
- The index comes from `bsdtar`; member names containing `..` are left out and extraction keeps
  owners, ACLs, extended attributes and file flags off, so an archive cannot write outside its folder.
- An archive on an SFTP pane is downloaded first (up to 1 GB) to a private temp folder that is removed
  when you leave it. Files extracted from a downloaded or quarantined archive are quarantined.
- An archive inside an archive opens the same way (it is extracted to a private temp folder first).

## Multi-Rename (⇧F2)

Commander › Multi-Rename… (or F2 with several items marked/selected) renames them all by one rule
and shows every old → new name before anything changes.

- Mask: `[N]` name without extension, `[E]` extension with its dot (folders have none), `[C]` a
  counter (start, step, digits); other text is kept. The default `[N][E]` keeps the name.
- Find/replace is applied to the masked name: plain text, or a regular expression with `$1`
  groups; optionally ignoring case. Then the case change (lowercase, UPPERCASE, Title Case before
  the extension).
- Rename stays disabled while any new name is invalid, longer than 255 bytes, given to two items,
  or already used by another item in the folder (hidden ones included). Names are compared ignoring
  case, as macOS volumes do.
- Swaps (a ↔ b) and case-only changes go through a temporary name. Every step checks its target is
  free, so nothing is overwritten. If a rename fails, the ones already done are undone and the
  error is shown. Works the same on SFTP panes; archives are refused.

## Open in Terminal (⌥⌘T)

Commander › Open in Terminal (or the context menu) opens a Terminal window in the active pane's
folder; inside an archive it opens the folder that holds the archive.

- On an SFTP pane it starts `ssh -t` to the same server with the pane's user, port, key and jump
  host, enters the folder and runs your login shell. It is a new connection with the same host-key
  checking as the pane (an unknown key is refused), so it keeps running after the app quits; a
  password connection asks for the password in Terminal.
- The ssh command is written to a private, owner-only `.command` script that deletes itself when
  Terminal runs it. Every argument, and the remote folder, is single-quoted, never interpreted.

## Languages

The app is bilingual: English and Spanish. It follows the macOS language order, so it shows Spanish
when Spanish ranks above English and English otherwise (English is also the fallback).

- Pin one language for this app only: System Settings → General → Language & Region → Applications,
  or `defaults write local.dualcommander AppleLanguages '(en)'` (use `'(es)'` for Spanish;
  `defaults delete local.dualcommander AppleLanguages` follows the system again).
- One-off launch: `build/DualCommander.app/Contents/MacOS/DualCommander -AppleLanguages '(en)'`.
- `swift run` has no bundle, so it is always English.
- Translations live in `Localization/es.lproj/Localizable.strings`; the English source strings are
  the keys. `LocalizationTests` fails if a UI string has no Spanish entry or an entry is stale.

## Tests

```bash
swift test                                   # unit tests (SSH integration tests are skipped)
eval "$(scripts/test_sshd.sh start)"         # throwaway sshd on 127.0.0.1:2222 + temp agent
swift test                                   # now also runs the SSH integration tests
scripts/test_sshd.sh stop
```

The S3 tests run the real `aws` CLI against `scripts/fake_s3.py` (a standard-library fake on
127.0.0.1) with dummy credentials in a throwaway config; they are skipped when `aws` is not installed.
The SMB tests use a fake mounter (no real share is mounted); the only NetFS call targets
127.0.0.1:1, where nothing listens, to check that a failure is clean and shows no UI.

## Architecture

- `Model/FileSystemProvider.swift` — provider protocol + `Transfer` (copy/move with progress, polling, cancel cleanup)
- `Model/TransferProgress.swift` — thread-safe byte counter + UI snapshot (throughput, ETA)
- `Model/LocalCopier.swift` — `copyfile(3)`-based local copy/move with progress and cancel
- `Model/LocalProvider.swift` — FileManager-backed local disk
- `Model/FileDocumentLoader.swift` — viewer helpers: text/binary classification, decoding, hex dump, capped local read; `TextFormat` (encoding round-trip for the editor)
- `Model/EditorDocument.swift` — F4 document: load rules, dirty tracking, save with changed-on-disk check
- `Model/ConnectionStore.swift` — saved connections + bookmarks (`connections.json`), `KeychainStore` for remembered passwords
- `Model/ArchiveProvider.swift` — read-only zip/tar provider (bsdtar mtree index, safe extraction)
- `Model/BulkRename.swift` — Multi-Rename: rule (mask, find/replace, case), preview checks, two-phase rename with undo
- `Model/Terminal.swift` — Open in Terminal: quoting, remote `cd` command, self-deleting ssh script
- `Model/SSHProvider.swift` — SSH/SFTP provider (actor), process runner, `~/.ssh/config` host list
- `Model/S3Provider.swift` — S3 provider over the `aws` CLI (prefix folders, markers, server-side copies), profile list
- `Model/SMBMount.swift` — SMB share info/URL, mount table lookup, private mount point, NetFS mounter
- `Model/PaneModel.swift`, `Model/AppModel.swift` — pane state and file operations
- `Localization/` — Spanish table (`es.lproj`); English strings in the sources are the keys
- `Views/` — SwiftUI panes, function bar, SFTP connect sheet, `ViewerView` (F3 window), `EditorView` (F4 window, close guard)

## Drag and drop

- Drag rows to the other pane, or files from Finder onto a pane: they copy into the folder that pane shows (the same conflict sheet and progress as F5). Hold ⌘ when dropping to move instead.
- Local rows drag as plain file URLs, so Finder, Mail and other apps accept them too.
- Dropping onto the folder the items came from does nothing; a folder dropped into itself is refused.

## Known limitations

- SFTP progress is sampled, so it advances in steps; a cancelled remote directory transfer removes the whole partially copied directory.
- "Replace" on conflict replaces the whole item (no directory merge).
- Keyboard-interactive / 2FA auth is not supported (use keys or ssh-agent).
- The GNU `stat -c` path used by the editor's change check has only been exercised in code review (the BSD `stat -f` path is tested).
- The GNU `find` listing/size paths have only been exercised in code review, not against a live Linux host (the `perl` fallbacks are tested).
- Remote rows cannot be dragged out to Finder yet (no file promises); drop them on a local pane instead.
- Find Files collects every match before listing them, and unreadable remote folders are skipped silently. Remote content search ignores case the way the host's `grep -i` does, which may also fold non-ASCII letters.
- Error and status messages built by the model layer (for example failed transfers) are English in both languages.
- Multi-Rename compares names ignoring case even on case-sensitive servers, so `a` and `A` count as a collision there too.
- Open in Terminal always uses Terminal.app, and the remote `cd … || …; exec "$SHELL" -l` line needs a POSIX-like login shell on the server (fish or csh may not run it).
- Edit Externally watches only while the app runs; a save made after quitting, or after Stop Watching, is not uploaded. Two saves within the server's 1 s time resolution are told apart by the local copy, but a server-side change that keeps the size and the same second is not detected.
- Sync compares by size and time only (no checksums); if both directions of a sync have failures, the error sheet shows the right → left ones.
- S3 progress is sampled from the destination (like SFTP); a rename or move of an S3 folder copies then deletes every key, so it is not atomic and costs one request per object. No versioning, ACL, storage-class or multipart-resume controls.
- SMB panes are not restored with the session, and a share in use (open files) cannot be unmounted until they are closed.
- macOS asks for folder-access permission (Desktop, Documents, Downloads…) the first time a pane opens them.

## Roadmap ideas

- An in-app language picker (today the app follows the macOS language settings).
