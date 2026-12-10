# Saved SFTP connections and folder bookmarks

## Objective
Save SFTP connections (optionally with the password in the Keychain) and folder bookmarks per endpoint, reachable from each pane's source menu.

## Problem
Every connection must be retyped, and there is no way to jump to frequently used folders.

## Why
Users work against the same handful of servers and paths every day.

## Scope
- In: connection store (name, host, user, port, start path); optional password in the macOS Keychain; bookmarks (name + path) scoped to an endpoint (local or a saved connection); add bookmark for the current folder (⌘D); remove connections/bookmarks from the menu.
- Out: import from other clients, sync between machines, groups/folders of connections, editing a saved connection in place (delete + re-save instead).

## Constraints
- Passwords never written to disk outside the Keychain.
- Store at `~/Library/Application Support/DualCommander/connections.json` (pretty-printed JSON, atomic write). A missing or corrupt file must not crash the app (corrupt file is backed up as `.bad`).

## Design
- `SavedConnection: Codable, Identifiable` (`id: UUID`, `name`, `host`, `user?`, `port?`, `initialPath?`, `hasPassword`).
- `Bookmark: Codable, Identifiable` (`id`, `name`, `path`, `endpoint`), where endpoint is `"local"` or the provider `endpointID`.
- `ConnectionStore` (pure file I/O, injectable directory) + `KeychainStore` (generic password, service `local.dualcommander`, account = connection id).
- Connect sheet: "Save as" toggle + name + "Remember password".
- Pane source menu: Saved connections section, Bookmarks section for the current endpoint, "Add bookmark…" and "Manage" submenus to remove items.

## Tasks
| ID | Task | Acceptance criteria | Status |
|----|------|---------------------|--------|
| SC-1 | `ConnectionStore` load/save | unit tests: round-trip, missing file → empty, corrupt file → empty + `.bad` backup | done (`44504e9`) |
| SC-2 | Bookmarks per endpoint | unit tests: filter by endpoint, dedupe same path, removal | done (`44504e9`) |
| SC-3 | Keychain password | manual/integration: save, read back, delete (test uses a unique account and cleans up) | done (`44504e9`), automated test against the real Keychain |
| SC-4 | Connect sheet save options | manual: saved connection appears in menu and reconnects (with stored password) | done (`28c53b8`); stored-password reconnect verified only for read-back, not real password auth |
| SC-5 | Pane menu: connections + bookmarks + ⌘D + remove | manual in the built app | done (`28c53b8`) |
| SC-6 | README update | documented | done (`367dc7c`) |

## TDD
- Mode: on for SC-1/SC-2; SC-3 via a test that touches the real Keychain with a throwaway account; manual for UI.
- Runner: `swift test`.

## Delivery forecast
- Slice 1 (~300 lines): SC-1…SC-3.
- Slice 2 (~300 lines): SC-4…SC-6.

## Evidence / progress / next step
- SC-1/SC-2/SC-3: RED observed ("cannot find type 'SavedState' in scope"); GREEN 62/62 with the temp sshd in 5.756 s. Commit `44504e9`.
  - Tests cover: round-trip; JSON has `hasPassword` but no `password` key; missing file gives an empty state; a corrupt file gives an empty state and its original bytes go to `.bad`; `info(password:)` and `endpointID` match `SSHProvider`; bookmarks filtered per endpoint; the same path is deduped (trailing slash normalized); removal; the same user@host:port is deduped with newer details winning.
  - The Keychain test uses service `local.dualcommander.tests` with a UUID account and covers save, read, update and delete. It ran without an access prompt.
- SC-4/SC-5 by hand in the built app (window captures only; test sshd on 127.0.0.1:2222):
  - Connect sheet with "Save connection" + name "Test box" + "Remember password":
    - `connections.json` has the connection with `hasPassword: true` and no password field.
    - The Keychain item `local.dualcommander` / account = connection id exists.
  - ⌘D (Commander › Bookmark This Folder) adds a bookmark with endpoint `ssh://user@127.0.0.1:2222` and path `/tmp/dcmd-sc`.
  - From `/tmp`, the pane menu's Bookmarks › dcmd-sc goes back to `/tmp/dcmd-sc`. "Bookmark This Folder" is disabled there (already bookmarked) and enabled in other folders.
  - After Disconnect, Saved connections › Test box reconnects and opens at the saved start path.
  - The Remove submenu lists "dcmd-sc — /tmp/dcmd-sc" and "Test box — user@127.0.0.1:2222". Removing both empties the JSON and deletes the Keychain item (checked with an attribute-only `security find-generic-password` query).
  - Test state cleaned up afterwards: the Application Support folder was removed, and the sshd was stopped.
- Suite at close: 62/62 pass in 7.0 s (12 s wall incl. build), 0 failures, with the temp sshd.
- Design deviations:
  - The bookmark endpoint is the live provider's `endpointID` (`ssh://user@host:port`). Bookmarks follow the server, not the saved connection entry, so they also show when connecting by hand or via `~/.ssh/config`.
  - Connections are deduped by user@host:port and keep their id, so a re-save updates in place.
  - The connection is saved only after a successful connect.
  - The "Manage" submenu is named "Remove"; the "Add bookmark…" item is "Bookmark This Folder" (⌘D, name = last path component, no prompt).
- Not verified:
  - Real password authentication with a stored password. The test sshd is key-only, so only Keychain storage and read-back are verified.
  - A local-disk bookmark in the UI. The `"local"` endpoint is covered only by unit tests.
  - The Keychain-failure path (connection re-saved with `hasPassword: false` plus an error message) was not exercised.
- Progress: all tasks done.

## Log
- 2026-12-10: doc created.
- 2026-12-10: SC-1…SC-3 (`44504e9`), SC-4/SC-5 (`28c53b8`), SC-6 (`367dc7c`). All tasks done.
