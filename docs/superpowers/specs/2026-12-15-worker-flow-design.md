# Worker flow: nudges, exclusive runs, worktree delegation, task-addressed messages

Four changes to how linkC runs delegated work, from problems seen on 2026-12-15 (PRs #167, #168). Each part is its own branch and pull request.

## 1. A silent turn nudges the worker first (branch `feat/turn-end-nudge`)

Today `relayTurnEnd` (AppCoordinator+Relay.swift) tells the delegator "turn ended without a report" the first time an assignee's turn ends while its task is `delivered` or `started`. On 2026-12-15 this fired on all three linkC tasks while the worker was still mid-work, and each time the delegator had to read git to see where things stood.

- **First silent turn:** linkC types one line into the **worker's** session, the way it delivers a task: `[linkC task <short id>] Your turn ended with this task still open. If it is done, report with linkc_complete_task. If not, keep going.` The delegator is not told. The task records that it was nudged (a new field beside `unreportedTurnEndNotified`).
- **Second silent turn (after the nudge):** the delegator is told, as today. The line adds what changed since the task started, so the delegator need not look: the commits made in the worker's folder since `startedAt` (at most 5, `<sha7> <subject>`, then `+n more`), or `no commits since it started`. The commits are read with git in the worker session's working folder; a git error is named in the line, not hidden.
- A report (`linkc_complete_task`) at any point ends this as today.
- Not changed: the limit-hold skips, `expireTasks`, dead-assignee handling, the desktop notification (it fires on the second silent turn only).

## 2. Exclusive runs per repository (branch `feat/exclusive-runs`)

Two full `swift test` runs at once in two worktrees of one repository exhausted PTYs ("the process never spawned", then a crash) and cost two verification runs.

- **`linkc exclusive [--] <command> [args…]`** (linkc-cli). It takes an exclusive lock for the repository of the current folder (the root from `git rev-parse --git-common-dir`, so every worktree shares it), runs the command with its arguments (no shell), passes its stdio through, and exits with its exit code. A signal is forwarded to the child. The lock is a `flock` on `~/Library/Application Support/linkC/locks/<sha256 of the root, hex>.lock`; it goes away with the process, so a crashed holder never leaves it stuck.
- While it waits it prints once to stderr: `linkc exclusive: waiting for <pid> (<command>) in <root>`. The holder writes its pid and command line into the lock file.
- Outside a git repository it fails with a message, exit 2. A command that cannot start fails with the reason, exit 127.
- linkC's own verification runs (`VerificationRunner`'s gate and verify) take the same lock, so a verified task never runs at the same time as a worker's full suite.
- The brief linkC adds to delegated tasks (where it tells workers how to report) says: run full test suites and other repository-wide heavy commands through `linkc exclusive --`.
- **Test robustness:** a test whose agent fails to spawn must fail, not crash the run. Find tests that index into captured output or arrays after a launch without checking the launch worked (the crash on 2026-12-15 was `Index out of range` after "the process never spawned") and make them fail with a message instead.

## 3. Delegating into a worktree (branch `feat/delegate-worktree`)

`linkc_delegate_task` has no way to say where the worker works. Briefs said "work ONLY in .worktrees/x"; a worker that missed that line would edit the main checkout.

- New optional argument **`worktree`**: a branch name. linkC finds the git worktree that has the branch checked out; if there is none, it creates `<main worktree>/.worktrees/<branch with / as ->` with `git worktree add -b <branch> <path> <base>` when the branch does not exist, or `git worktree add <path> <branch>` when it does. The main worktree is the repository's first (the first entry of `git worktree list --porcelain`), so a worker that is itself in a worktree puts new ones beside its own, not inside it. **`base`** (optional, default `HEAD` of the folder the call is made from) is the start point of a new branch.
- The worker session starts with that worktree as its working folder. The task records the worktree path; `linkc_get_task` shows it; file leases and a `verify` on the task use it (a `verify.branch`, when given, must equal `worktree`).
- Errors are refused before anything is queued, naming the cause: not a git repository (git's own words say so; any other git failure is reported as git's), the branch checked out in the folder the call is made from or in the repository's main worktree, a bare repository, the path taken by something that is not that branch's worktree, `git worktree add` failing (its stderr).
- Without `worktree`, nothing changes.

## 4. `linkc_send_message` with `task_id` needs no `to` (same branch as 3)

With `task_id`, `to` is taken from the task's assignee. When both are given and differ, the call is refused with both names. The tool description says so.

## Testing

Test first, through the existing seams (`InboxStore`, the relay's fakes, `ProcessRunner`, `GitInspecting`, MCPServer tool tests). CI has no agent CLIs. Each new test must fail against the code before the change. Run the full suite through `lockf -k ~/Library/Caches/linkc-suite.lock swift test --skip-build` until part 2 lands, then through `linkc exclusive --`.

## Out of scope

Raising `kern.tty.ptmx_max`, queueing jobs other than through the lock, changing how tasks are routed.
