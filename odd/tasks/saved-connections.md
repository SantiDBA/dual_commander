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
| SC-1 | `ConnectionStore` load/save | unit tests: round-trip, missing file → empty, corrupt file → empty + `.bad` backup | todo |
| SC-2 | Bookmarks per endpoint | unit tests: filter by endpoint, dedupe same path, removal | todo |
| SC-3 | Keychain password | manual/integration: save, read back, delete (test uses a unique account and cleans up) | todo |
| SC-4 | Connect sheet save options | manual: saved connection appears in menu and reconnects (with stored password) | todo |
| SC-5 | Pane menu: connections + bookmarks + ⌘D + remove | manual in the built app | todo |
| SC-6 | README update | documented | todo |

## TDD
- Mode: on for SC-1/SC-2; SC-3 via a test that touches the real Keychain with a throwaway account; manual for UI.
- Runner: `swift test`.

## Delivery forecast
- Slice 1 (~300 lines): SC-1…SC-3.
- Slice 2 (~300 lines): SC-4…SC-6.

## Evidence / progress / next step
- Progress: not started (after viewer-editor).
- Next step: SC-1.

## Log
- 2026-12-10: doc created.
