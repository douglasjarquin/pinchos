------------------------------ MODULE CommandSourceRefresh ------------------------------
\* One flight of CommandSource.refresh / cancelJoiner / performRefresh.
\*
\* StartOrJoin
\*   CommandSource.refresh, the join decision before its first await.
\*   Join when a flight exists and (!inFlight.isCancelled \/ runnerStarted).
\*   Otherwise start a flight.
\* MarkRunnerStarted
\*   performRefresh, the assignment runnerStarted = true after the permit
\*   guard and before runner.runIfIdle().
\* CancelJoiner
\*   cancelJoiner. The fixed guard is
\*   !hasPeer /\ inFlightID = flight /\ !runnerStarted.
\*   BugMode is that guard without !runnerStarted, which is what 28d60a4
\*   and f2e6da1 removed. A started run was cancelled, settlement busy-spun,
\*   and the shared cache dropped the result.
\* CompleteRun
\*   performRefresh writing lastSettled after a started run that was not
\*   cancelled.
\* AbandonQueued
\*   abandonRefresh when the permit wait is cancelled before runnerStarted.

EXTENDS FiniteSets

CONSTANT BugMode
ASSUME BugMode \in BOOLEAN

Joiners == {"j1", "j2"}

VARIABLES phase, runnerStarted, lastJoinerCancelled, members, cache

vars == <<phase, runnerStarted, lastJoinerCancelled, members, cache>>

Init ==
  /\ phase = "idle"
  /\ runnerStarted = FALSE
  /\ lastJoinerCancelled = FALSE
  /\ members = {}
  /\ cache = "none"

StartOrJoin(j) ==
  /\ j \notin members
  /\ \/ /\ phase \in {"permit", "running"}
        /\ (~lastJoinerCancelled \/ runnerStarted)
        /\ members' = members \cup {j}
        /\ UNCHANGED <<phase, runnerStarted, lastJoinerCancelled, cache>>
     \/ /\ \/ phase \in {"idle", "settled", "abandoned"}
           \/ (phase = "permit" /\ lastJoinerCancelled /\ ~runnerStarted)
        /\ phase' = "permit"
        /\ runnerStarted' = FALSE
        /\ lastJoinerCancelled' = FALSE
        /\ members' = {j}
        /\ UNCHANGED cache

MarkRunnerStarted ==
  /\ phase = "permit"
  /\ ~lastJoinerCancelled
  /\ ~runnerStarted
  /\ phase' = "running"
  /\ runnerStarted' = TRUE
  /\ UNCHANGED <<lastJoinerCancelled, members, cache>>

CancelJoiner(j) ==
  /\ j \in members
  /\ LET remaining == members \ {j}
         canAbort == remaining = {} /\ phase \in {"permit", "running"}
                     /\ (BugMode \/ ~runnerStarted)
     IN /\ members' = remaining
        /\ \/ /\ canAbort
              /\ lastJoinerCancelled' = TRUE
              /\ UNCHANGED <<phase, runnerStarted, cache>>
           \/ /\ ~canAbort
              /\ UNCHANGED <<phase, runnerStarted, lastJoinerCancelled, cache>>

CompleteRun ==
  /\ phase = "running"
  /\ runnerStarted
  /\ ~lastJoinerCancelled
  /\ phase' = "settled"
  /\ runnerStarted' = FALSE
  /\ members' = {}
  /\ cache' = "result"
  /\ UNCHANGED lastJoinerCancelled

AbandonQueued ==
  /\ phase = "permit"
  /\ lastJoinerCancelled
  /\ ~runnerStarted
  /\ phase' = "abandoned"
  /\ members' = {}
  /\ UNCHANGED <<runnerStarted, lastJoinerCancelled, cache>>

Terminate ==
  /\ phase \in {"settled", "abandoned"}
  /\ UNCHANGED vars

Next ==
  \/ \E j \in Joiners : StartOrJoin(j)
  \/ MarkRunnerStarted
  \/ \E j \in Joiners : CancelJoiner(j)
  \/ CompleteRun
  \/ AbandonQueued
  \/ Terminate

Spec == Init /\ [][Next]_vars

\* cancelJoiner must not cancel a flight whose runner has started.
\* The shared cache then keeps that command's result (CompleteRun).
StartedRunIsNotCancelled == ~(runnerStarted /\ lastJoinerCancelled)

=============================================================================
