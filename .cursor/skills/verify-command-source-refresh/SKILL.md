---
name: verify-command-source-refresh
description: Model-check CommandSource last-joiner cancellation. Use when a change touches CommandSource.refresh, cancelJoiner, performRefresh's runnerStarted assignment, or formal/CommandSourceRefresh.tla.
---

# Verify CommandSource refresh

`CommandSource.cancelJoiner` must not cancel a refresh whose runner has started. Cancelling that run made lingering settlement busy-spin and dropped the command's result from the shared cache (28d60a4, f2e6da1).

This check is a TLA+ model of that step. A pass means every reachable state of the model keeps `StartedRunIsNotCancelled`. It does not prove the property is the behavior the owner wants. The owner judges intent. It does not cover permits, generations, descendant linger, or menu paint.

## When a change touches the model

Re-read these before trusting a pass, and update the model when the step they name is no longer one actor turn:

- `Sources/PinchosCore/CommandSource.swift` `refresh` join decision (`StartOrJoin`)
- `performRefresh` assignment `runnerStarted = true` (`MarkRunnerStarted`)
- `cancelJoiner` (`CancelJoiner`)
- `performRefresh` write of `lastSettled` (`CompleteRun`)
- `abandonRefresh` before the runner starts (`AbandonQueued`)

Swift tests that observe the same rule: `testRefreshJoinsCancelledFlightThatAlreadyStartedTheRunner` and `testCancellingLastJoinerWhileDescendantLingersNeitherSpinsNorDropsResult` in `Tests/PinchosCoreTests/CommandSourceTests.swift`.

## Run

From the repo root, with Java 11 or later:

```sh
mise-tasks/check-command-source-refresh
```

The task downloads TLA+ tools 1.7.4 (TLC 2.19) from the GitHub release and checks sha256 `936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88`. It runs `formal/CommandSourceRefresh.cfg` (`BugMode = FALSE`), which must pass, then `formal/CommandSourceRefreshBroken.cfg` (`BugMode = TRUE`), which must violate `StartedRunIsNotCancelled`. `BugMode` drops the `!runnerStarted` guard. That is the past bug. If the broken config passes, the check is no longer able to fail. Fix the model or the task. Do not weaken the invariant to make `BugMode` pass.

Read every TLC result with the pstack `/statechart` skill. Use it on `formal/CommandSourceRefresh.tla`. Do not copy `/statechart` commands into this skill. They change between releases.

## How to read a failure

A real bug is a trace whose last step is `CancelJoiner` while `runnerStarted = TRUE` and `lastJoinerCancelled = TRUE`. In Swift that is `cancelJoiner` cancelling `inFlight` after `runnerStarted = true`. The shortest broken trace is one caller starts a flight, the runner starts, and that caller cancels.

A modeling error is TLC rejecting the module (parse error, unknown name) or a trace that no longer matches the functions above. Re-read the functions. Do not change product code to match the model unless the owner asks.

## Sync

The model was confirmed against `CommandSource.swift` in the commit that added `formal/CommandSourceRefresh.tla`. That commit is the sync commit:

```sh
git log -1 --format=%H -- formal/CommandSourceRefresh.tla
```

If `refresh`, `cancelJoiner`, or `runnerStarted = true` changes after that commit, this model needs another look. Move the sync commit forward only by changing the `.tla` file after you confirm the actions still match the code at the new commit. `/maintain-formal-verification-skill` is the loop for a model that has fallen behind the code.
