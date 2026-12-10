# Transfer progress and cancel

## Objective
Show byte-level progress for every copy/move (local↔local, local↔SFTP, SFTP↔SFTP) and let the user cancel a running transfer cleanly.

## Problem
Transfers today are a single opaque call (`FileManager.copyItem`, `sftp put/get -r`, `cp -Rp`). The UI only shows "Copying X (i/n)…" and there is no way to stop a multi-GB copy short of quitting the app.

## Why
Large copies to and from servers are the main remote use case. Without progress or cancel, the app feels hung and a wrong F5 cannot be undone.

## Scope
- In: progress model (bytes done/total, current item, throughput, ETA); local chunked copy; SFTP upload/download/staged progress by polling destination size; same-host remote `cp` progress; Cancel button + Esc; cleanup of the partially written item on cancel.
- Out: pause/resume, background transfer queue, parallel transfers, resume of interrupted transfers.

## Constraints
- No third-party dependencies; system `ssh`/`sftp` only (their progress meter needs a TTY, so progress comes from polling).
- Cancel must never delete anything that existed before the transfer started.
- Must keep working on hosts without GNU `find` (perl fallback).

## Design
- `TransferProgress` (`@Observable`, main actor): `totalBytes`, `doneBytes`, `currentName`, `itemIndex/itemCount`, `startedAt`, derived `fraction`, `bytesPerSecond`, `eta`.
- Total size: `LocalTree.size(path)` (enumerator, files only, symlinks not followed) / `SSHProvider.treeSize(path)` (GNU `find -printf '%s\n'` summed by `awk`, perl `File::Find` fallback).
- Local copy: own recursive copier (`LocalCopier`) writing 1 MiB chunks, recreating symlinks, preserving POSIX permissions + mtime; checks `Task.isCancelled` between chunks. Local move = `rename` when same volume, otherwise copy + delete.
- SFTP: `Shell.run` gains cancellation (task cancellation terminates the child process). While `sftp` runs, a poller samples the destination tree size every 0.5 s.
- Same-host remote `cp`: run as `sh -c 'echo $$ > pidfile; exec cp -Rp …'`; cancel runs `kill $(cat pidfile)`.
- On cancel: delete the destination of the item that was in flight (it is new by construction — conflicts were removed or skipped before starting), stop, report "Cancelled".

## Tasks
| ID | Task | Acceptance criteria | Status |
|----|------|---------------------|--------|
| TPC-1 | Add XCTest target + runner | `swift test` builds and runs at least one test | done |
| TPC-2 | `TransferProgress` math | fraction, throughput, ETA, formatting covered by unit tests (zero total, done>total clamp) | done |
| TPC-3 | `LocalCopier` with progress + cancel | unit tests: copies nested tree byte-identical, preserves perms/mtime/symlinks, reports bytes == tree size, cancel mid-copy throws `CancellationError` | done |
| TPC-4 | Local tree size | unit test matches sum of file sizes in a fixture tree | done |
| TPC-5 | Cancellable `Shell.run` | unit test: cancelling a `sleep 30` returns within 1 s | done |
| TPC-6 | Remote tree size + polled SFTP progress | integration (temp sshd): upload/download report final bytes == total; both find and perl paths | done |
| TPC-7 | Remote `cp` cancel via pidfile | integration: cancelling a large remote cp kills it, partial dest removed | done |
| TPC-8 | Wire into `AppModel` + UI (progress bar, bytes, speed, ETA, Cancel, Esc) | manual check in the built app: copy of a large file shows progress, Cancel stops it and removes the partial item | code done; manual check pending |
| TPC-9 | README update | progress/cancel documented, limitation removed | done |

## TDD
- Mode: on for TPC-2…TPC-5 (pure logic, local FS); integration harness for TPC-6/7 (temp user-level `sshd` on 127.0.0.1:2222); manual for TPC-8.
- Runner: `swift test` (XCTest target `DualCommanderTests`, `@testable import DualCommander`).

## Delivery forecast
- Slice 1 (~400 lines): TPC-1…TPC-5.
- Slice 2 (~300 lines): TPC-6…TPC-9.

## Evidence / progress / next step
- Code is in commit `273d3b2` (initial import, made after implementation; earlier evidence is the test output below).
- TDD cycle: RED observed (`swift build --build-tests`: "cannot find 'TransferProgress' in scope"), then GREEN.
- `swift test` (no sshd): 14 unit tests pass — TransferProgressTests 6, LocalCopierTests 6 (incl. mid-copy cancel of 256 MiB with clone off), ShellTests 2.
- `eval "$(scripts/test_sshd.sh start)"; swift test`: 18/18 pass (adds SSHTransferIntegrationTests 4: remote tree size, upload+download byte totals, cancel of a 512 MiB upload-move removes the partial and keeps the source, cancel of a 1 GiB remote cp kills `cp` and removes the partial). No stray sshd/agent/temp files afterwards.
- `./scripts/build_app.sh`: release build OK.
- Not verified: GNU `find -printf` size path (localhost is macOS → perl path ran); TPC-8 UI by hand.
- Next step: manual TPC-8 check in the app (large local copy + large SFTP upload, press Esc), then viewer-editor VE-1.

## Log
- 2026-12-10: doc created; design chosen (polling instead of sftp progress meter, which requires a TTY).
- 2026-12-10: slices 1+2 implemented. Local copy switched from FileManager.copyItem to copyfile(3) so progress/cancel work while keeping clones/xattrs. Cancelling Shell.run terminates the child; remote cp uses a pidfile. Suite cost: ~0.5 s unit, ~5.5 s with SSH integration.
- 2026-12-10: git repo initialized; all work so far is in `273d3b2`.
