--------------------------- MODULE PodMeshCommon ---------------------------
(***************************************************************************)
(* Shared constants, wire-state encodings, execution phases, and pure      *)
(* deterministic helper operators for the systemd-pod v0.3.9 leaderless    *)
(* clustering protocol TLA+ specification suite.                           *)
(*                                                                         *)
(* Ground-truth reference:                                                 *)
(*   systemd-pod commit 31e2441 (v0.3.9), host/usr/lib/systemd/pod-mesh-ctl*)
(***************************************************************************)
EXTENDS Integers, FiniteSets

\* -------------------------------------------------------------------------
\* SAFI 133 HOST_CAPACITY (svc = 0) wire states (pod-mesh-ctl:80-97, 2398)
\* -------------------------------------------------------------------------
HOST_NONE    == "NONE"     \* No HOST_CAPACITY route in RIB
HOST_READY   == "READY"    \* state = 2 (schedulable live host)
HOST_STOPPED == "STOPPED"  \* state = 3 (drained live host; counts for quorum)

AllHostStates == {HOST_NONE, HOST_READY, HOST_STOPPED}

\* -------------------------------------------------------------------------
\* SAFI 133 POD_RECORD (svc = 1) wire state flags (pod-mesh-ctl:80-97, 2428)
\* -------------------------------------------------------------------------
W_ELIGIBLE    == "ELIGIBLE"       \* state = 1
W_READY       == "READY"          \* state = 2 (also implies ownership in _index_safi_rib)
W_STOPPED     == "STOPPED"        \* state = 3 (cluster-wide administrative stop)
W_VETOED      == "VETOED"         \* state = 4 (masked, failed, or evicted)
W_CLAIM       == "CLAIM_INTENT"   \* state = 5 (requesting anchor grant majority)
W_OWNED_RUN   == "OWNED_RUNNING"  \* state = 6 (active ownership lock)
W_OWNED_PAUSE == "OWNED_PAUSED"   \* state = 7 (lazy pod paused ownership lock)

AllWireFlags == {
    W_ELIGIBLE, W_READY, W_STOPPED, W_VETOED,
    W_CLAIM, W_OWNED_RUN, W_OWNED_PAUSE
}

\* Sentinel values (integer-typed to keep TLC comparisons type-homogeneous)
NO_OWNER == 0
NO_GRANT == <<0, 0>>  \* <<granted_slot, epoch>>; slot = 0 means no CLAIM_GRANT

\* -------------------------------------------------------------------------
\* Local systemd / container execution phases (v0.3.8 waking + fencing)
\* -------------------------------------------------------------------------
PH_STOPPED  == "STOPPED"
PH_STARTING == "STARTING"
PH_RUNNING  == "RUNNING"
PH_READY    == "READY"
PH_STOPPING == "STOPPING"
PH_PAUSED   == "PAUSED"
PH_WAKING   == "WAKING"
PH_FENCING  == "FENCING"

AllPhases == {
    PH_STOPPED, PH_STARTING, PH_RUNNING, PH_READY,
    PH_STOPPING, PH_PAUSED, PH_WAKING, PH_FENCING
}

\* Phases in which a container process (or start/stop/fence lifecycle) may be active
ActiveContainerPhases == {
    PH_STARTING, PH_RUNNING, PH_READY, PH_STOPPING, PH_WAKING, PH_FENCING
}

\* -------------------------------------------------------------------------
\* Pure numeric and quorum helpers
\* -------------------------------------------------------------------------
MinInt(S) == CHOOSE x \in S : \A y \in S : x <= y

MaxInt(S) == CHOOSE x \in S : \A y \in S : x >= y

\* Strict majority quorum: 2 * count > total (pod-mesh-ctl:2015, 2256)
HasMajority(count, total) == 2 * count > total

\* Exact sum of function values f[x] over a finite set S
RECURSIVE SumOver(_, _)
SumOver(S, f) ==
    IF S = {} THEN 0
    ELSE LET x == CHOOSE y \in S : TRUE
         IN f[x] + SumOver(S \ {x}, f)

\* -------------------------------------------------------------------------
\* Exact HostState.__lt__ deterministic placement comparator
\* (pod-mesh-ctl:199-212)
\*
\* Ranking order (strict total order on distinct integer host IDs):
\*   1. Higher exact fractional headroom: rem_mem/max_mem + rem_cpu/max_cpu
\*      (cross-multiplied exact integers to avoid floating-point rounding)
\*   2. Higher absolute rem_mem
\*   3. Higher absolute rem_cpu
\*   4. Lower host_id (IPv6 / slot integer)
\* -------------------------------------------------------------------------
HostBetter(h1, remMem1, remCpu1, maxMem1, maxCpu1,
           h2, remMem2, remCpu2, maxMem2, maxCpu2) ==
    LET num1 == (remMem1 * maxCpu1 + remCpu1 * maxMem1) * (maxMem2 * maxCpu2)
        num2 == (remMem2 * maxCpu2 + remCpu2 * maxMem2) * (maxMem1 * maxCpu1)
    IN IF num1 # num2 THEN num1 > num2
       ELSE IF remMem1 # remMem2 THEN remMem1 > remMem2
       ELSE IF remCpu1 # remCpu2 THEN remCpu1 > remCpu2
       ELSE h1 < h2

\* Unique best host in non-empty candidate set Cands
BestHost(Cands, remMem, remCpu, maxMem, maxCpu) ==
    CHOOSE h \in Cands :
        \A o \in Cands \ {h} :
            HostBetter(h, remMem[h], remCpu[h], maxMem[h], maxCpu[h],
                       o, remMem[o], remCpu[o], maxMem[o], maxCpu[o])

=============================================================================
