# Product review improvements (security, performance, usability, features)

## Objective
Implement every improvement from the 2026-12-10 product review, security first.

User request (verbatim): "intentemos incluir todos... sobre todo fixea todo seguridad. ODD deberia implementar todas las mejoras sugeridas"

## Problem
The review found:
- A remote file opened by double-click runs locally without any Gatekeeper check (verified: downloads keep the exec bit and get no quarantine attribute).
- Weaker spots in the SSH plumbing: password in an environment variable, silent TOFU host keys, sockets in `/tmp`, a narrow delete guard, temp copies left behind.
- Performance and usability gaps listed in the tasks below.

## Why
- Remote panes point at servers the user does not fully control, so anything coming from them must be treated as untrusted.
- The remaining items are what separates a prototype from a daily-driver commander.

## Scope
- In: every task in the table below, in phase order SEC → PERF → USE → FEAT.
- Out: Developer ID notarization (needs the user's Apple account); a data-protection Keychain (needs a signed team ID with entitlements).

## Constraints
- No behaviour change for users who already trust their hosts, beyond the one-time fingerprint prompt for hosts missing from `known_hosts`.
- Integration tests only against the throwaway sshd (`scripts/test_sshd.sh`, 127.0.0.1:2222), never real servers.
- Docs and comments in English; no AI attribution; Conventional Commits.

## Design
- **SEC-1 quarantine:** set `com.apple.quarantine` (`0081;<hex epoch>;Dual Commander;`) on every item downloaded from a server, recursively. This covers both the open-from-server path and SFTP→local copy/move. Gatekeeper then checks apps and scripts on first launch.
- **SEC-2 risky-open confirmation:** a pure `OpenSafety` classifier, true for executables by extension or exec bit. Double-clicking such a remote file asks "View as text / Open anyway / Cancel", with Cancel as the default.
- **SEC-3 control characters:** `PathUtil.hasControlCharacters`.
  - `validName` rejects such names.
  - The sftp batch quoting throws instead of emitting a line break; sftp aborts on it today, but the guard should not depend on sftp's parser.
- **SEC-4 password via a one-shot FIFO:** `OneShotSecret` makes a FIFO (0600) inside the per-connection 0700 dir. A writer thread hands the password to the first reader, then the FIFO is unlinked. The askpass script `cat`s the FIFO, so the environment holds only its path.
- **SEC-5 host-key verification:**
  - The master runs with `StrictHostKeyChecking=yes`.
  - When the key is unknown, a probe connection captures it: no auth, `UserKnownHostsFile=<temp>`, `accept-new`, honouring `~/.ssh/config`.
  - The user sees the SHA256 fingerprint. Trust appends the captured line to the first `UserKnownHostsFile` from `ssh -G`, then the strict connect retries.
  - A changed key gives a dedicated error.
  - Tests inject a temp known_hosts file and a trust handler.
- **SEC-6 per-user paths:**
  - ControlPath and workdir live in `$TMPDIR/dcmd-<8hex>/`, mode 0700, socket path under 104 bytes.
  - The remote copy pidfile comes from remote `umask 077; mktemp` (created exclusively, 0600, unpredictable name) instead of a fixed `/tmp` name.
- **SEC-7 protected paths:** `PathUtil.isProtectedFromDelete(path, home:)` refuses `/`, top-level directories, home, home's parent, empty paths and raw `..` components. Both providers enforce it, which also covers Replace.
- **SEC-8 temp cleanup:** `TempFiles` owns the `DualCommander-open-*` and `-stage-*` dirs.
  - This instance's open dirs are removed on quit.
  - Leftovers older than 24 h are removed at launch.
- **SEC-9 store permissions:** `connections.json` is 0600 and its directory 0700.
- **USE-4 marks:** Space/Insert mark (Commander convention), so Quick Look (USE-11) moves to ⌘Y. ⌘A stays the table's native select-all; operations use the marks when any are shown, otherwise the selection.
- **USE-1 queue:** two job lanes. `files` (copy, move, delete, mkdir, rename, download) is serial; `connect` runs beside it. Queued jobs can be cancelled from the function bar menu; F-keys are never disabled while busy.
- **USE-2 conflicts:** the transfer job first plans every item (`ConflictPlan`): each existing name is asked about in a sheet (Replace, Skip, Keep Both = "name N.ext", Replace if Newer = strictly newer mtime), with "apply to all remaining". Nothing is written until all answers are in; cancelling a question cancels the job (no error). Replace still deletes first (Trash locally).
- **USE-3 report:** copy/move/delete record per-item failures and keep going (cancellation still stops the job). A summary sheet lists them with Retry Failed, which queues only those items (a replace whose old item is already gone just writes). Local deletes go path by path; remote deletes try one `rm -rf` batch and fall back to path by path only on error.
- **USE-6 history:** each pane keeps a back stack (max 100) and a forward stack. Only real path changes are recorded (reload and failed navigations are not); a new navigation clears forward; switching provider clears both. Going back to the parent re-selects the folder you came from.
- **USE-7 path bar:** `PathUtil.breadcrumbs` gives one crumb per folder, starting at `~` inside a non-root home. A crumb click selects the child you came from. The empty space after the crumbs (a real click) or ⌘L swaps in the text field; Enter navigates, Esc or losing focus goes back.
- **Launch arguments (5d01676):** `--left`/`--right <absolute path>` open the panes on given folders, so app checks run on throwaway folders, never the home folder.
- **USE-8 session (4397287):** `session.json` (0600, next to `connections.json`) keeps each pane's path, endpoint, sort column and direction, hidden toggle, plus the active side.
  - It is saved on every change once `start()` has restored, and again on quit.
  - Only endpoints that reconnect without typing are reopened (`RestorePlan`): saved connections and `~/.ssh/config` hosts, in the background and without stealing focus. Ad-hoc connections and missing folders fall back to the local home.
  - Any launch argument turns the session off (no load, no save).
- **USE-9 auto-refresh (ef058ac):** `DirectoryWatcher` runs one FSEvents stream per local pane on the shown folder (symlinks resolved, `WatchRoot`, 0.3 s latency). Only events for that folder, a rescan or a root change trigger a reload, so subfolder churn costs nothing.
- **USE-10 drag & drop (dc06e82):** local rows drag as file URLs, so Finder accepts them. Remote rows drag as an in-process `local.dualcommander.pane-item` payload (side, endpoint, path), declared in Info.plist. A drop copies into the pane's folder, or moves with ⌘ held, and goes through `startTransfer`, which F5/F6 now share. Items already in the target folder are dropped silently (local paths compared after `realpath`); a folder into itself is refused. A pane drop is refused if the source pane changed endpoint. Remote→Finder (file promises) is out of scope and listed in the README limitations.
  - `refreshIfIdle` never starts while a navigation is loading (it would win the generation race and keep the old folder). Events during its own reload set a pending flag for one more reload.
  - Remote folders cannot be watched; both remote panes are re-listed on `didBecomeActive`.
  - Off by default in `PaneModel` so model tests stay deterministic; `AppModel.start()` turns it on.
- **USE-11 Quick Look / Copy Path (15f03ad):** ⌘Y toggles `AppModel.quickLook` (URLs + current), shown via SwiftUI `.quickLookPreview` in ContentView; closing the panel clears the state. Local marked/selected items preview in place (folders too, like Finder). Remote: files only, up to `quickLookMaxRemoteBytes` (50 MB), downloaded through the Open path (private temp dir + quarantine). ⌥⌘C and a context-menu entry put the full paths on the pasteboard, one per line; the pasteboard is injectable for tests.
- **USE-12 edit connections / identity / jump host (ebe60d1):** `SSHConnectionInfo` and `SavedConnection` gain `identityFile` and `jumpHost` (old JSON still loads). The jump host goes through our own `ProxyCommand` running `/usr/bin/ssh` with ControlPath=none, BatchMode=yes, our host-key options and timeouts, `-W %h:%p`, not `-J`: ProxyJump would not pass our StrictHostKeyChecking / known_hosts override to the jump hop. Arguments are single-quoted for /bin/sh, and `%` is escaped for ssh's token expansion (twice for an IdentityFile inside the ProxyCommand). The route options are in `commonOptions`, so the trust probe and `ssh -G` use the jump too. `validate()` runs before any ssh: the host, user and jump host may not start with `-`, the jump host must be `[user@]host[:port]` (port 1–65535), and the identity file must be an existing file with no `"`, `\` or newline. `updateConnection(_:password: keep/set/remove)` keeps the id (so the Keychain account stays), refuses a user@host:port collision, names a blank entry after its display, and moves bookmarks to the new endpoint. The endpoint id does not include the jump host. UI: Identity file (Choose…) and Jump host fields in Connect, an Edit Connection submenu and sheet.
- **USE-13 lost connection (971a2f7):** once a master has worked, a dead master is no longer relaunched silently (that could raise a host-key prompt or re-auth mid-operation). `ensureMaster` throws `ConnectionLostError`, and so does a mux ssh/sftp exiting 255 with the master gone; `isConnectionLost` stays set until `reconnect()`, which drops the old master and connects with the same settings (a failed reconnect stays lost). `PaneModel.connectionLost` is set by a failed listing or a job failing with that error, cleared by a successful listing or a provider switch; the footer shows Reconnect. `AppModel.reconnect(side:)` runs on the connect lane and re-lists both panes on that endpoint. `close()` resets the state. A half-open connection is still detected only by ServerAlive (30 s × 4).
- **USE-14 delete totals (c683b48):** `requestDelete` starts a background `Transfer.summary` and the alert shows "Counting…" until it lands. Local is an `lstat` walk; remote is one command per batch of 400 paths (GNU `find -printf %y %s` + awk, else perl `File::Find`), the same probe as `treeSizes`. Non-directories count as files (symlinks are never followed, size 0); unreadable subtrees are skipped rather than failing. Cancel or confirm cancels the task, and a late result is dropped. The buttons do not wait for the count: a huge tree must not block a delete.
- **SEC-10 signing:** `build_app.sh` signs with the hardened runtime (`--options runtime`). It uses ad-hoc signing by default, or `SIGN_IDENTITY` when set, so a stable identity keeps Keychain ACLs across rebuilds.

- **FEAT-1 tabs (9a09e32):** `AppModel` keeps a `PaneModel` list per side; `left`/`right` are the current tabs, so existing code and tests are unchanged. A new tab copies sort/hidden and calls `setProvider` with the current provider, which shares the SSH connection. `PaneModel.isProviderShared` (asked of the app) stops `setProvider` from closing a provider another tab still shows; closing a tab detaches it (no watcher, no more listings) and closes its provider only when unused, after the running jobs. Job reloads, Reconnect and lost-connection checks cover background tabs; refresh-on-activate covers current tabs, and selecting a remote tab re-lists it. The session keeps `left`/`right` as the current tabs plus optional `leftTabs`/`leftTab`/`rightTabs`/`rightTab`, so older files still load. Restore connects tab by tab on the connect lane with `reuse`, so tabs on one server share a connection. `makeSSHProvider` is injectable so restore tests use the test sshd's known_hosts. ⌘W closes the tab only in the main window.
- **FEAT-2 compare & sync (e9d7072):** `FolderCompare.diff` is pure (name match; folders on both sides are listed as `commonFolders`, not timed; file vs folder and equal-time/different-size are `conflicts`). Compare uses the shown items and replaces marks with `PaneModel.setMarks(names:)`, so F5 and its conflict sheet do the copy. Sync builds a `SyncPlan` by walking both providers (into common folders when recursive), then runs one job through `performTransfer`, now generalized to a destination folder per item (pane touches grouped per folder). Replaced local items go to the Trash; `replaceToTrash` lets tests avoid the real Trash. The walk refuses same or nested folders on one endpoint (resolved paths locally). Copies keep mtimes (`copyfile`, `sftp -p`, `cp -Rp`), so the plan converges.
- **FEAT-3 external edit (b3e73e2):** ⇧F4 downloads a remote file through the Open path (owner-only temp dir, quarantined) and records the server `fileStamp`. An `ExternalEdit` watches the temp folder with `DirectoryWatcher` (editors save by rename, so the folder entry changes) and uploads when the local size or sub-second mtime differs from the last sync, via `writeFile` (temp + verify + copy over). Before each upload the server stamp must match, else the edit goes to `conflict` and nothing is written until Overwrite / Keep Server Copy / Later. Saves during an upload set `recheck`. Scripts and executables (`OpenSafety.isRisky`) open in the plain-text editor, never their default app. External edits keep their provider in use, so closing the tab does not close the connection; Stop Watching releases it. The opener is injectable for tests.
- **FEAT-4 recursive search (09c4aef):** `FileSearch` dispatches by provider. Local walks `FileManager.enumerator(atPath:)` (relative paths, lstat attributes, so `/tmp` vs `/private/tmp` never matters), matches names with `fnmatch(FNM_CASEFOLD)`, prunes dot-entries, skips package descendants, and reads contents in 1 MB chunks with an ASCII case fold and a carry of `needle-1` bytes (NUL in the first 8 KB = binary, like `grep -I`). Remote runs one POSIX `find -mindepth 1 [\( -name '.*' -prune \) -o] \( -iname PAT … \)` whose hits print as `d`/`f` + path + NUL through `printf` (`grep -lIFi --null` for contents), so it works on GNU and BSD alike and any name survives; the exit status is ignored because unreadable folders still yield the other hits. The search runs outside the job lanes (read-only, must not wait behind transfers) and a stale or cancelled task never writes its result.
- **FEAT-5 Get Info (ea8c96a):** one `FileInfo` value (mode incl. `0o7000` bits, uid/gid, names, size, mtime seconds, type) from both providers. Local uses `stat(2)`/`chmod(2)`/`chown(2)` with `getpwnam`/`getgrnam` checked first, so an unknown name fails before anything changes, and hashes with CryptoKit in 1 MB chunks off the main actor. Remote runs `stat -L -c` (GNU) falling back to `stat -L -f '%Mp%Lp …'` (BSD), `chmod -- MODE` (BSD needs `--` before the mode), `chown -- 'o[:g]'` / `chgrp -- 'g'`, and hashes through stdin (`sha256sum < P`, else `shasum -a 256 < P`) so odd names never appear in the output; the digest must be 64 hex chars. Protocol requirements have throwing defaults, so other providers just say "not available". `InfoPanel` owns its tasks and cancels them on close; folder size reuses `Transfer.summary`.
- **FEAT-6 Archives (afd6ba3):** `ArchiveProvider` indexes the archive once from `bsdtar -cf - --format=mtree @A` (works for zip and tar; vis-encoded `\ooo` names decoded), synthesizing missing parent folders. Member names containing `..` are dropped (counted in `skipped`), a leading `/` is stripped, and extraction uses `--no-same-owner --no-xattrs --no-mac-metadata --no-acls --no-fflags -- PATTERN` with glob characters escaped, then checks the target landed. It is `isRemote` (paths are not real files) and `isReadOnly` — a protocol requirement, since an extension-only property is statically dispatched on the existential. `PaneModel.archiveLevels` is a stack (provider, home, folder, back/forward) so nested archives and `..` restore the outer location; sessions and new tabs use `baseLocation`. Transfers from an archive extract to a stage and then move locally or upload; remote archives are downloaded to an owned stage removed on leave.
## Tasks
| ID | Task | Acceptance criteria | Status |
|----|------|---------------------|--------|
| SEC-1 | Quarantine downloads | unit: mark sets xattr on file + nested items; integration: SFTP download is quarantined | done (0bd89e2) |
| SEC-2 | Confirm risky remote open | unit: classifier (extensions, exec bit, folders/packages); manual: alert, Cancel default | done (0bd89e2); manual alert check pending |
| SEC-3 | Control chars in names | unit: validName + sftp quoting reject `\n`/`\r`/`\0`/DEL; integration: transfer of such a name fails with a clear error and runs nothing | done (0bd89e2) |
| SEC-4 | Password via one-shot FIFO | unit: first reader gets secret, second fails, finish() without reader returns and unlinks | done (b866e8a) |
| SEC-5 | Host-key fingerprint prompt | integration: unknown → handler gets fingerprint == `ssh-keygen -lf` of host key; reject → error, file unchanged; accept → saved, 2nd connect no prompt; changed key → "changed" error | done (13349f6) |
| SEC-6 | Per-user ControlPath; safe pidfile | integration: socket dir 0700 under $TMPDIR, path < 104 B; existing copy-cancel tests pass | done (e907ce3) |
| SEC-7 | Protected delete paths | unit: /, /etc, home, /Users, `..` refused; normal paths allowed; both providers enforce | done (0bd89e2) |
| SEC-8 | Temp copy cleanup | unit: stale (>24h) removed, fresh kept, instance dirs removed on quit | done (0bd89e2) |
| SEC-9 | Store permissions | unit: file 0600, dir 0700 | done (0bd89e2) |
| SEC-10 | Hardened-runtime signing | `codesign -dv` shows `flags=0x10000(runtime)`; app launches and connects | done (cd2c408); in-app authenticated connect not run (would write the real known_hosts) |
| PERF-1 | Navigation generation token | unit: slow earlier listing never overwrites a newer one; provider switch drops old results | done (c6c02fb) |
| PERF-2 | Batched remote exists/size | one remote command for N items (integration) | done (8350eac) |
| PERF-3 | Cheaper progress sampling | single-file uploads sample with `stat`; directory sampling backs off | done (f8ed14b) |
| PERF-4 | Direct remote↔remote stream | tar pipe between hosts, no local staging (integration on the test sshd as two endpoints) | done (4037cb7) |
| PERF-5 | Local list single lstat | unit: same results; one stat per entry | done (d23c190) |
| PERF-6 | Reload only affected panes | unit: ops reload panes on touched endpoint/dirs only | done (600b285) |
| PERF-7 | Non-blocking Shell.run | handlers instead of blocked GCD threads; suite green | done (a6f9ab0) |
| USE-1 | Operation queue | a copy started during another is queued and shown; connect/navigate not blocked | done (994d7c2); manual queue check in the app pending |
| USE-2 | Per-item conflicts | Replace / Skip / Keep both / Replace if newer, apply to all | done (17c37cc); manual sheet check in the app pending |
| USE-3 | Continue on error + summary | failed items listed at the end with Retry | done (921f4b5, fix 9bd45d2); manual sheet check in the app pending |
| USE-4 | Commander-style marking | Insert/Space mark, +/- by pattern, ⌘A, * invert | done (fdb24e5) |
| USE-5 | Type-ahead + quick filter | typing jumps; filter field narrows the list | done (e50fc5c) |
| USE-6 | Back/forward history | ⌘[ / ⌘] per pane | done (45290b5) |
| USE-7 | Breadcrumb path bar | clickable components | done (d095b86) |
| USE-8 | Restore session | panes reopen at last path/connection, sort kept | done (4397287); remote reconnect not run in the app (would write the real known_hosts) |
| USE-9 | Auto-refresh | FSEvents for local; refresh remote on app activation | done (ef058ac); remote activation refresh checked by unit test only |
| USE-10 | Drag & drop | between panes and with Finder | done (dc06e82); real drag in the app pending (screen was locked) |
| USE-11 | Quick Look + Copy Path | ⌘Y previews (Space is marks, see USE-4); context menu copies path | done (15f03ad); in-app panel check pending (screen locked) |
| USE-12 | Edit saved connections | edit sheet; identity file and jump host fields | done (ebe60d1); in-app sheet check pending (screen locked) |
| USE-13 | Connection lost + reconnect | dead master detected, Reconnect offered | done (971a2f7); in-app button check pending (screen locked) |
| USE-14 | Delete confirmation detail | recursive delete shows item count / size | done (c683b48); live alert update check pending (screen locked) |
| FEAT-1 | Tabs per pane | ⌘T/⌘W/⇧⌘[ ]; each tab keeps folder, selection, history; remote tabs share one SSH connection; tabs survive restart | done (9a09e32); tab bar, focus and ⌘W routing check pending (screen locked) |
| FEAT-2 | Compare & sync folders | Compare marks, per pane, items the other lacks or has older (name, size, mtime ±2 s); conflicts never marked; Sync previews then copies missing/newer one or both ways, optionally recursive, never deletes; same/nested folders refused; works local↔remote; a second sync is empty | done (e9d7072) |
| FEAT-3 | External edit with auto upload | ⇧F4 downloads to a private copy and opens it (scripts in a text editor); every save uploads back; a server change asks before overwriting; stop watching ends uploads; local files open in place; folders and >50 MB refused | done (b3e73e2) |
| FEAT-4 | Recursive search | ⇧⌘F searches the active folder recursively by case-insensitive name glob (plain text = substring) and optional contents; hidden items and their contents skipped unless asked; binary files skipped; local walk never follows symlinks or enters packages; remote = one quoted `find`/`grep` with the same results as local; capped at 2000; Stop cancels; a hit opens its folder with the item selected | done (09c4aef) |
| FEAT-5 | Info panel (chmod/chown, dir size, checksum) | ⌘I / context menu opens Get Info for exactly one item (none = nothing, several = error); kind, size, date, owner, group with symlinks followed, local and remote identical; rwx grid + octal field, setuid/setgid/sticky kept; owner/group editable, only changed parts applied, unknown names refused, shell-looking names quoted and never run; folder size (files/folders/bytes); SHA-256 for files, a backslash in the name not leaking into the digest; Apply refreshes the panel and the pane | done (ea8c96a) |
| FEAT-6 | Browse zip/tar | Return on zip/jar/tar/tgz/tbz2/txz enters it read-only; `..` at its root returns with the archive selected; F5 extracts files/folders to local or SFTP; move out, copy in, writes and F4 refused; `..` members never escape; remote archives downloaded (≤1 GB) and their files quarantined; nested archives work | done (afd6ba3) |
| FEAT-7 | Open terminal here | | todo |
| FEAT-8 | Bulk rename | | todo |
| FEAT-9 | More providers (S3, SMB, sudo) | | todo |
| FEAT-10 | Spanish localization | | todo |

## TDD
- Mode: on for model/provider units, manual for windows and alerts. This is the same mode as the previous Dual Commander plans, carried over from session practice.
- Runner: `eval "$(scripts/test_sshd.sh start)"; swift test; scripts/test_sshd.sh stop`

## Delivery forecast
- Slice 1 (~450 lines): SEC-1, SEC-2, SEC-3, SEC-7, SEC-8, SEC-9.
- Slice 2 (~400 lines): SEC-4, SEC-5, SEC-6, SEC-10.
- Slice 3 (~400 lines): PERF-1 to PERF-7.
- Slices 4 to 6 (~400 lines each): USE-1 to USE-14.
- Slices 7 to 12: FEAT-1 to FEAT-10.

## Evidence / progress / next step
- Review evidence (2026-12-10, test sshd):
  - sftp batch with a `\n!touch` name aborted with "Unterminated quoted argument", rc=1, nothing executed.
  - A `.command` fetched with `get -p` came back `-rwxr-xr-x` with no extended attributes.
- Slice 1 (0bd89e2), 2026-12-10:
  - RED: build failed on the missing `Quarantine`, `OpenSafety`, `TempFiles`, `hasControlCharacters` and `isProtectedFromDelete` APIs.
  - GREEN: `swift test` with the test sshd ran 73 tests, 0 failures, in about 6.7 s.
  - Integration checks: a downloaded tree is quarantined at every level; a `x\n!touch dcmd-pwned-*` name is refused and creates no marker; remote delete refuses home, `/tmp`, `/` and `..` paths.
  - Pending: manual check of the SEC-2 alert.
- Slice 2 (b866e8a, e907ce3, 13349f6, cd2c408), 2026-12-10:
  - SEC-4: the environment carries only the FIFO path; the secret is readable once, then the pipe is unlinked.
  - SEC-6: control socket, askpass and log live in a verified 0700 `$TMPDIR/dcmd-<8hex>/` dir; the socket path stays under 104 bytes.
  - SEC-5: RED was the build failing on the missing `HostKeyPrompt`/`trustHostKey` API. GREEN: unknown key → handler gets the `ssh-keygen -lf` fingerprint; reject or no handler → error and the file is unchanged; trust → saved and the 2nd connect has no prompt; changed key → "has changed" error.
  - SEC-5 manual (app + test sshd): the prompt shows the fingerprint and the target file; Cancel leaves `~/.ssh/known_hosts` with 0 `[127.0.0.1]:2222` entries and shows the error in the sheet. That error area used to collapse to zero height; it is fixed with a minimum height.
  - SEC-10: RED `flags=0x2(adhoc)` → GREEN `flags=0x10002(adhoc,runtime)`, `codesign --verify --strict` ok; the hardened app launches and spawns ssh/ssh-keygen (it reached the host-key prompt).
  - Suite: 83 tests, 0 failures, about 11.5 s.
- Security phase complete. Pending: manual check of the SEC-2 alert.
- Slice 3 (PERF-1 to PERF-7), 2026-12-10. Each task was RED (build failed on the missing API, or a failing assertion) before GREEN.
  - PERF-1: a generation token drops stale listings; a slow earlier listing never overwrites a newer one, and a provider switch drops old results.
  - PERF-2: `existing` and `treeSizes` run one remote command per batch of 400 names (`remoteCommandCount` checked). The test sshd is macOS, so only the perl `treeSizes` branch is exercised; the GNU `find -printf` branch is untested.
  - PERF-3: a single file samples with `stat`; remote directory sampling starts at 1 s and backs off ×1.5 to 5 s.
  - PERF-4: SSH→SSH copy/move streams `tar` between the hosts with no local staging (`stagesMade` stays 0). Odd names, permissions, symlinks and a `-dash` name are kept. It falls back to staging when a host lacks tar or the item is renamed.
  - PERF-5: same results as the old listing (oracle kept in the test); 1 `lstat` per plain entry. Warm timings, 5 runs: `/usr/bin` (924 entries) 7 ms vs 42 ms; `/System/Library/Frameworks` (305) 6 ms vs 11 ms.
  - PERF-6: `PaneTouch` records the listings and trees an op changes; only panes on that endpoint showing them reload, including after a failed or cancelled op.
  - PERF-7: `Shell.run` uses termination and readability handlers instead of blocking GCD threads.
  - Suite: 107 tests, 0 failures, about 14.5 s.
- Slice 4 (USE-1 to USE-5), 2026-12-10:
  - USE-4 (fdb24e5): RED = build failed on missing `toggleMark`/`mark(matching:)`/`invertMarks`. GREEN: 6 MarkingTests (toggle + cursor, parent never marked, patterns, invert/markAll, survives reload not navigation, hidden items not counted). App check: Space on 4 rows shows orange check rows and "4 of 42 marked". Suite: 113 tests, 0 failures, about 15.2 s.
  - USE-5 (e50fc5c): RED = build failed on missing `typeAhead`/`filterText`/`isTypeAheadKey`. GREEN: 8 TypeAheadFilterTests (prefix jump, case-insensitive growing buffer, reset after a pause, no-match fallback, parent never picked, filter keeps the parent and reads "(filtered)", filter drops hidden selection, survives reload but clears on navigate, key classifier). App check: "do" jumped to the first `do…` folder, "mo" to Models; ⌘F + "log" showed "5 items (filtered)"; Esc clears the filter and keeps the pane active. Fix found in the app: `.onExitCommand` on the field neither cleared it nor kept focus, replaced by `.onKeyPress(.escape)`. Suite: 121 tests, 0 failures, about 14.9 s.
  - USE-1 (994d7c2): RED = build failed on missing `enqueue`/`queuedJobs`/`cancelJob`. GREEN: 6 JobQueueTests (serial order, cancel queued drops it unrun, cancel running starts next with no error, connect lane not blocked, failure reported and queue continues, F7 available while busy). Manual queue check not run: local APFS copies finish instantly, and a remote one needs an in-app connect that would write the real known_hosts. Suite: 127 tests, 0 failures, about 15.4 s.
  - USE-2 (17c37cc): RED = build failed on missing `ConflictAnswer`/`ConflictPlan`/`conflictResolver`. GREEN: 5 ConflictTests (keep-both names incl. folders, dot-files and `a.tar.gz`; action table; each conflict asked separately with c.txt copied; apply-to-all asks once; cancelling the question copies nothing). Suite: 132 tests, 0 failures, about 14.9 s.
  - USE-3 (921f4b5): RED = build failed on missing `report`/`retryFailed`/`dismissReport`. GREEN: 3 OperationReportTests (copy past an unreadable folder, then Retry copies only it; delete past a folder whose child cannot be removed; a clean run has no report). Deletes in the tests are permanent, so the real Trash is never used.
  - Bug found while testing (9bd45d2): the copyfile status callback returned `COPYFILE_CONTINUE` on `COPYFILE_ERR`, so a local copy skipped unreadable entries inside a tree and reported success. It now stops, names the entry, and removes the partial destination only when this copy created it. An unreadable *file* still copies through an APFS clone (metadata only), which is correct.
  - Suite: 135 tests, 0 failures, about 14.5 s.
  - Manual checks of the conflict and report sheets not done. Driving the panes by keyboard from the home folder landed in a real user folder, so the check was stopped before any F5/Enter (nothing was changed). A safe way needs a way to open the panes at given paths (e.g. a debug launch argument); proposed as a follow-up.
- Slice 4 complete. Pending manual checks: SEC-2 alert, USE-1 queue, USE-2/USE-3 sheets.
- Slice 5 (USE-6 onwards), 2026-12-10:
  - USE-6 (45290b5): RED = build failed on missing `canGoBack`/`canGoForward`/`goBack`. GREEN: 5 HistoryTests (back and forward, new navigation clears forward, reload and failed paths not recorded, goUp recorded, provider switch clears). ⌘[ / ⌘] in the Go menu and chevrons in the pane header. Suite: 140 tests, 0 failures, about 14.7 s.
  - Launch arguments (5d01676): 1 LaunchOptionsTests (no RED step; a test tool, not a review item).
  - USE-7 (d095b86): RED = build failed on missing `PathUtil.breadcrumbs`. GREEN: 3 BreadcrumbTests (root and absolute, `~` for home but not a `/Users/meow` sibling or home's parent, root home, messy paths). App check on `/tmp/dcmd-ui/deep/nested/folder` and `/usr/local/bin`: crumbs render, clicking `deep` opens it with `nested` selected and Back enabled; ⌘L shows the field with the path selected; typing `/tmp/dcmd-ui` + Enter navigates; Esc returns to the crumbs.
  - Found while checking: the tap on the empty space was swallowed by the scroll view, fixed with a full-width filler inside the scroll content. System Events `click at` sends an accessibility press, which never reaches a tap gesture; a real `CGEvent` click is needed for such checks.
  - Suite: 144 tests, 0 failures, about 14.9 s.
  - USE-8 (4397287): RED = build failed on missing `AppSession`/`PaneSession`/`RestorePlan` and the `launch:` init. GREEN: 8 SessionRestoreTests (round trip and 0600/0700, corrupt file loads nil, pane state captures sort and hidden, start restores paths/sort/hidden/active, save writes current state, launch arguments win and do not save, missing folder falls back to home, restore plan for local/saved/ssh-config/unknown). App check: a seeded `session.json` reopened both `/tmp/dcmd-ui` panes with Size descending, hidden shown and the right pane active; navigating via ⌘L updated the file at once and again on quit, mode 0600. The seeded file was removed afterwards (the folder did not exist before). Suite: 152 tests, 0 failures, about 15.1 s.
  - USE-9 (ef058ac): RED = build failed on missing `DirectoryWatcher`/`autoRefresh`/`refreshIfIdle`/`refreshRemotePanes`. GREEN: 7 AutoRefreshTests (fires for the folder, ignores subfolders, a pane shows an external add and remove keeping the selection, the watcher follows navigation and stops when off, remote panes are not watched, a watcher refresh never cancels a navigation, activation re-lists remote panes only). 5 extra runs of these tests, all green (about 1.6 s each). App check on `/tmp/dcmd-ui`: a file and a folder created from the shell appeared in both panes with no refresh; that launch, with arguments, wrote no `session.json`. Suite: 159 tests, 0 failures, about 16.4 s.
  - USE-10 (dc06e82): RED = build failed on missing `DragDrop`/`PaneDragPayload`/`dropLocalFiles`/`dropFromPane`/`LocalProvider.item(atPath:)`. GREEN: 10 DragDropTests (a Finder drop copies files and folders and the pane shows them; ⌘ moves; a drop on the source folder is a no-op, also through a symlinked path; a folder into itself is refused; non-file URLs and vanished files are skipped; a pane drop copies; a stale or own-pane payload is refused; item providers round-trip URL and payload; `item(atPath:)`). F5/F6 regressions (Conflict/OperationReport) green. The app check could not drive a real drag: `CGSSessionScreenIsLocked = 1`. The app launched with the `rows:` Table rendering normally. Suite: 169 tests, 0 failures, about 16.5 s.
  - USE-11 (15f03ad): RED = build failed on missing `quickLook`/`toggleQuickLook`/`quickLookMaxRemoteBytes`/`copyPaths`. GREEN: 8 QuickLookCopyPathTests (Copy Path in listing order, marks win and the parent entry is skipped, nothing selected leaves the pasteboard, explicit items; local Quick Look and toggle off, nothing selected is a no-op; remote via the test sshd downloads quarantined copies into `DualCommander-open-*` and skips folders and over-limit files; folders only gives an error). Screen still locked, so no panel check. Suite: 177 tests, 0 failures, about 17.3 s.
  - USE-12 (ebe60d1): RED = build failed on missing `identityFile`/`jumpHost`, `routeOptions`, `validate`, `updateConnection`. GREEN: 13 ConnectionEditTests (fields carried and old JSON loads; save keeps them; jump host and identity validation incl. option-injection strings; exact ProxyCommand/IdentityFile quoting and `%` escaping; connect refuses a bad jump host before ssh; edit keeps id and moves bookmarks; password keep/set/remove; collision/invalid/blank host refused with the store unchanged; blank name; via the test sshd: jump through `user@127.0.0.1:port` connects, an unreachable jump fails, an identity file connects). Suite: 190 tests, 0 failures, about 19.0 s.
  - USE-13 (971a2f7): RED = build failed on missing `ConnectionLostError`, `masterProcessIdentifier`, `isConnectionLost`, `SSHProvider.reconnect`, `PaneModel.connectionLost`, `AppModel.reconnect(side:)`. GREEN: 6 ConnectionLostTests against the test sshd (master SIGKILLed: listing fails as lost with no new master, reconnect gets a new master; a first-connect failure is not "lost"; pane refresh marks lost, keeps its folder, Reconnect restores it; a failing mkdir job marks the pane; provider switch and local errors clear it; Reconnect on a local pane is a no-op). Suite: 196 tests, 0 failures, about 20.7 s.
  - USE-14 (c683b48): RED = build failed on missing `TreeSummary`. GREEN: 7 DeleteSummaryTests (local walk counts symlinks as files without following them, also a top-level symlink to a folder; remote via the test sshd matches local, with a quoted `it's here` missing path adding nothing; text with plurals and locale formatting; the confirmation shows "Counting…" then "In total: …"; remote message; a cancelled request's late result never overwrites a newer one; confirming still deletes and resets). The test sshd is macOS, so only the perl branch of `treeSummary` runs; the GNU `find -printf` branch is untested, as for `treeSizes`. Suite: 203 tests, 0 failures, about 21.3 s.
- Slice 5 complete (USE-6 to USE-14). USE phase complete.
- Pending manual checks: SEC-2 alert, USE-1 queue, USE-2/USE-3 sheets, USE-10 real drag (pane↔pane and from Finder, ⌘ move), USE-11 Quick Look panel, USE-12 edit sheet and Choose… panel, USE-13 Reconnect button after a real network drop, USE-14 alert text updating from "Counting…" while open.
- FEAT-1 (9a09e32): RED = build failed on the missing tab API (`tabs`, `newTab`, `closeTab`, `selectTab`, `AppSession.leftTabs`, …). GREEN: 12 TabsTests (one tab and the last can't close; new tab on the same folder, copying sort/hidden, each tab keeping folder and selection; insert after current and close selecting the neighbour; next/previous wrap on the active side; selecting a tab activates its side; closing stops the watcher; titles; job reloads reach background tabs; session round trip and a pre-tabs session.json; ⌘W closes a tab before the window; remote tabs share the SSH master, which survives switching or closing one tab and dies with the last; restored tabs on one server share one provider). Suite: 215 tests, 0 failures, about 22.6 s.
- Pending manual checks add: FEAT-1 tab bar, focus after a tab switch, ⌘W in viewer/editor windows still closing them.
- FEAT-2 (e9d7072): RED = build failed on missing `compareFolders`/`compareMessage`/`requestSync`/`setSyncOptions`/`confirmSync`/`cancelSync`/`syncRequest`/`replaceToTrash`. GREEN: 8 CompareTests (diff classes incl. 2 s tolerance, conflicts, parent entry and common folders; compare marks and replaces old marks, hidden excluded; compare then F5 copies; plan recursive with replace flags, conflicts skipped, one-way and hidden; sync both ways converges and reloads panes; changing options recomputes and cancel copies nothing; same and nested folders refused; local↔remote sync via the test sshd converges). Suite: 223 tests, 0 failures, about 23.5 s.
- Pending manual checks add: FEAT-2 sync sheet and compare alert.
- FEAT-3 (b3e73e2): RED = build failed on the missing `ExternalEdit` / `editExternally` API. GREEN: 9 ExternalEditTests against the test sshd with a stub opener (private 0700 copy opened; each save uploaded and the pane reloads; server change → conflict, no write, Overwrite uploads; Keep Server Copy stops; stopped edits no longer upload; same file reuses the copy; scripts open as text, local too; local files open in place; folders and over-limit files refused). Suite: 232 tests, 0 failures, about 30.8 s.
- Pending manual checks add: FEAT-3 with a real editor (TextEdit / VS Code save → upload), conflict alert, bottom-bar menu.
- FEAT-4 (09c4aef): RED = build failed on the missing `SearchResult` / `FileSearch` / search API. GREEN: 8 SearchTests (pattern rules; local recursive name search skipping hidden and package contents, hidden included on request; content search case-insensitive and skipping binary; match across read chunks; result cap; remote results equal local for four queries, including a quote in the name and a shell-looking text; model search and go-to-hit selects the item; cancel reports nothing). The first GREEN run failed once: `navigate(select:)` takes the item id (full path), not the name. Suite: 240 tests, 0 failures, about 31.0 s.
- Pending manual checks add: FEAT-4 sheet (Return starts a search, double-click opens the hit, Stop).
- FEAT-5 (ea8c96a): RED = build failed on the missing `FileInfo` / `fileInfo` / `setPermissions` / `setOwner` / `checksum` / `InfoPanel` API (the first draft named the method `info`, which clashes with `SSHProvider.info`). GREEN: 8 InfoPanelTests (mode text/octal parsing; local and remote info equal for a file and a folder; chmod local and remote; group change local and remote, unknown user/group refused, `x; touch …` owner refused and never run; SHA-256 local and remote with a backslash in the name; model loads, sizes and hashes local and remote; Apply changes the mode and reloads the pane, a bad owner sets the error; one item only). The first GREEN run failed twice on BSD `chmod 751 -- P` (`--` must precede the mode). Suite: 248 tests, 0 failures, about 33.7 s.
- Pending manual checks add: FEAT-5 sheet (grid ↔ octal sync, Apply enablement, Calculate / Compute).
- FEAT-6 (afd6ba3): RED was the missing `ArchiveProvider`, `isReadOnly` and `localCopy` (build errors); then the move-refusal test failed with "no error" because `isReadOnly` lived only in the protocol extension — fixed by making it a requirement. GREEN: ArchiveTests 14/14 (zip+tgz listing, glob names, truncation, hostile tar, enter/leave, nested, new tab, copy to local/SSH, quarantine, refusals, F4 refusal, remote download + cleanup); full suite 262 tests, 0 failures, 37.2 s.
- Pending manual checks add: FEAT-6 browsing a real zip/tar in the UI (tab title, ⌫ at the root, F5 out, Quick Look on an entry).
- Next step: FEAT-7 (open terminal here).

## Log
- 2026-12-10: doc created from the product review.
- 2026-12-10: slice 1 done (SEC-1, 2, 3, 7, 8, 9) in 0bd89e2.
- 2026-12-10: slice 2 done (SEC-4 b866e8a, SEC-6 e907ce3, SEC-5 13349f6, SEC-10 cd2c408).
- 2026-12-10: slice 3 done (PERF-1 c6c02fb, PERF-2 8350eac, PERF-3 f8ed14b, PERF-4 4037cb7, PERF-5 d23c190, PERF-6 600b285, PERF-7 a6f9ab0).
- 2026-12-10: slice 4 done (USE-4 fdb24e5, USE-5 e50fc5c, USE-1 994d7c2, USE-2 17c37cc, USE-3 921f4b5; copy fix 9bd45d2).
- 2026-12-10: USE-12 done (ebe60d1): edit saved connections, identity file, jump host via own ProxyCommand.
- 2026-12-10: USE-13 done (971a2f7): lost connection detected, explicit Reconnect.
- 2026-12-10: USE-14 done (c683b48): delete confirmation counts files, folders and bytes in the background. USE phase complete.
- 2026-12-10: FEAT-1 done (9a09e32): tabs per pane, shared connections, saved in the session.
- 2026-12-10: FEAT-2 done (e9d7072): compare marks and folder synchronize.
- 2026-12-10: FEAT-3 done (b3e73e2): edit externally with auto upload and server-change check.
- 2026-12-10: FEAT-4 done (09c4aef): recursive find by name and contents, local and remote.
- 2026-12-10: FEAT-5 done (ea8c96a): Get Info with chmod/chown, folder size and SHA-256, local and remote.
- 2026-12-10: FEAT-6 done (afd6ba3): read-only zip/tar browsing, extract-on-copy, remote and nested archives.
