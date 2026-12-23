------------------------- MODULE PodMeshV05MultiPod -------------------------
(***************************************************************************)
(* systemd-pod v0.5.0 Anchorless Deterministic Multi-Pod Placement,        *)
(* Conflicts= Anti-Affinity, Capacity, No-Pre-emption & Auto-Levelling     *)
(*                                                                         *)
(* Completely self-contained (EXTENDS Integers, FiniteSets only), copying  *)
(* HostBetter / BestHost byte-for-byte from PodMeshCommon.tla so           *)
(* `./run-tlc.sh --dir v05 --all` and standalone TLC runs work cleanly.    *)
(*                                                                         *)
(* Core architectural rule: Determinism over coordination.                 *)
(* Zero anchors, zero CLAIM_GRANT, zero W_CLAIMING on the wire, zero       *)
(* epochs, zero SPLIT_VOID, zero boot cooldown, zero disk-persisted votes. *)
(*                                                                         *)
(* 100% Facts-Only BGP Wire Contract:                                      *)
(*   - SAFI 133 carries ONLY factual host metadata (HOST_CAPACITY +        *)
(*     drained flag), factual pod eligibility (ELIGIBLE), factual local    *)
(*     ownership/execution sub-states {OWNED_PAUSED, WAKING,               *)
(*     OWNED_RUNNING, READY}, and factual VETOED (zero epochs).            *)
(*   - SAFI 1 carries ONLY factual WAKE_VIP (implicit on OWNED_PAUSED /    *)
(*     WAKING, never blocks failover) and factual REAL_VIP (untagged       *)
(*     container route on READY, blocks takeover).                         *)
(*   - NO W_CLAIMING wire state: zero BGP announce/withdraw churn during   *)
(*     the purely local silent SETTLE_TICKS (> 2 * PROP_DELAY) window.     *)
(*                                                                         *)
(* Key protocol properties modeled faithfully:                             *)
(*   1. Orthogonal Ownership vs Execution (Admin Mandate):                 *)
(*      - Active and socket-activated pods (IS_LAZY_POD[p]).               *)
(*      - All 4 owned sub-states {OWNED_PAUSED, WAKING, OWNED_RUNNING,     *)
(*        READY} are treated identically as OWNED by Pass 1 / Pass 2 for   *)
(*        ownership, capacity deduction, Conflicts=, and no-pre-emption.   *)
(*      - Local lifecycle transitions (OWNED_PAUSED <-> WAKING <->         *)
(*        OWNED_RUNNING <-> READY, including clean idle exit back to       *)
(*        OWNED_PAUSED) happen locally on the owner without election or    *)
(*        SETTLE_TICKS.                                                    *)
(*   2. Strict Priority-Ordered Deterministic Local place() Solver         *)
(*      (PLACE_SEQUENTIAL_DEDUCT ablation toggle):                         *)
(*      - Pass 1 reserves existing OWNED (all 4 sub-states) & SAFI 1       *)
(*        REAL_VIP owners with strict no-pre-emption.                      *)
(*      - Pass 2 folds unowned pods in strict priority order 1..NumPods    *)
(*        purely locally (zero wire coordination): excludes Conflicts=     *)
(*        forbidden hosts, VETOED, drained, uninstalled, and               *)
(*        insufficient-capacity hosts; picks unique BestHost; carries each *)
(*        pod's deterministic winner bOwner[p] = w and deducts RAM/CPU +   *)
(*        Conflicts= for subsequent pods when PLACE_SEQUENTIAL_DEDUCT=TRUE;*)
(*        runs purely local silent settleTimer[h][p] up to SETTLE_TICKS    *)
(*        (silently resetting to 0 whenever observed facts change so       *)
(*        place() no longer selects h); promotes directly W_NONE ->        *)
(*        W_OWNED_PAUSED / W_OWNED_RUNNING once settleTimer = SETTLE_TICKS.*)
(*   3. Auto-Levelling on Host Add / Rejoin (No Churn):                    *)
(*      - Host 3 can start offline (START_HOST3_OFFLINE = TRUE) and join   *)
(*        dynamically: existing owned pods stay pinned (no pre-emption),   *)
(*        while unowned or voluntarily drained/evicted pods land on the    *)
(*        newly joined / least-loaded host via BestHost.                   *)
(*   4. Core RR Symmetric Partitions, Voluntary Drain/Evict from ALL 4     *)
(*      Sub-States, Voluntary Auto-Unevict without Epochs, Bounded Async   *)
(*      BGP Propagation (PROP_DELAY), and Uniform Ungraceful TAKEOVER_HOLD *)
(*      (even when last seen OWNED_PAUSED).                                *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Hosts,                   \* Ordered integer host IDs, e.g. {1, 2, 3}
    NumPods,                 \* Number of pods (Pods == 1..NumPods, strict priority 1 < 2)
    IS_LAZY_POD,             \* [Pods -> BOOLEAN] TRUE = socket-activated, FALSE = active
    PodMem,                  \* [Pods -> Nat]
    PodCpu,                  \* [Pods -> Nat]
    PodConflicts,            \* [Pods -> SUBSET Pods] (symmetric, irreflexive)
    InstalledOn,             \* [Pods -> SUBSET Hosts]
    HostMaxMem,              \* [Hosts -> Nat]
    HostMaxCpu,              \* [Hosts -> Nat]
    HostJitterMem,           \* [Hosts -> Nat] reduced HOST_CAPACITY memory during jitter

    PROP_DELAY,              \* Bounded async BGP propagation delay ticks (>= 0)
    SETTLE_TICKS,            \* Pure local silent settle ticks (> 2 * PROP_DELAY for dynamic join)
    DETECT_LAG,              \* Scaled detection lag ticks (>= 0)
    LEASE_TICKS,             \* Owner quorum lease ticks (>= 1)
    FENCE_TICKS,             \* Owner self-fence SIGKILL ticks (>= 1)
    TAKEOVER_HOLD,           \* Uniform ungraceful hold-down ticks (> DETECT_LAG + LEASE_TICKS + FENCE_TICKS)

    START_HOST3_OFFLINE,     \* TRUE: host MaxInt(Hosts) starts offline and joins dynamically
    ASYNC_BOOT,              \* TRUE: pod 1 ELIGIBLE arrives asynchronously after pod 2
    FAULTS_AFTER_OWNED,      \* TRUE: inject faults once both pods converged (FALSE: any time)
    ALLOW_CAPACITY_JITTER,   \* TRUE: enable CapacityJitter / CapacityRestore / BgpSyncHostOnly

    MAX_WAKES,               \* Budget for local socket-activation cycles
    MAX_DRAINS,              \* Budget for voluntary DrainNode / EvictPod actions
    MAX_CRASHES,             \* Budget for HostCrash / HostRecover faults
    MAX_PARTITIONS,          \* Budget for symmetric PartitionIsolate / HealNetwork faults
    MAX_JITTER,              \* Budget for static-pod CapacityJitter injections
    MAX_TOTAL_FAULTS,        \* Combined fault budget: drains + crashes + partitions + jitter

    \* Ablation toggle (v0.5.0 production = TRUE)
    PLACE_SEQUENTIAL_DEDUCT  \* TRUE: Pass 2 sequentially deducts winner RAM/CPU & Conflicts= across pods

Pods == 1..NumPods

ASSUME /\ Cardinality(Hosts) >= 3
       /\ NumPods >= 1
       /\ PROP_DELAY >= 0
       /\ SETTLE_TICKS >= 1
       /\ DETECT_LAG >= 0
       /\ LEASE_TICKS >= 1
       /\ FENCE_TICKS >= 1
       /\ TAKEOVER_HOLD >= 1
       /\ START_HOST3_OFFLINE \in BOOLEAN
       /\ ASYNC_BOOT \in BOOLEAN
       /\ FAULTS_AFTER_OWNED \in BOOLEAN
       /\ ALLOW_CAPACITY_JITTER \in BOOLEAN
       /\ MAX_WAKES >= 0
       /\ MAX_DRAINS >= 0
       /\ MAX_CRASHES >= 0
       /\ MAX_PARTITIONS >= 0
       /\ MAX_JITTER >= 0
       /\ MAX_TOTAL_FAULTS >= 0
       /\ PLACE_SEQUENTIAL_DEDUCT \in BOOLEAN

StopDeadline == DETECT_LAG + LEASE_TICKS

\* -------------------------------------------------------------------------
\* Pure helpers (HostBetter / BestHost copied byte-for-byte from PodMeshCommon.tla)
\* -------------------------------------------------------------------------
MinInt(S) == CHOOSE x \in S : \A y \in S : x <= y

MaxInt(S) == CHOOSE x \in S : \A y \in S : x >= y

HasMajority(count, total) == 2 * count > total

RECURSIVE SumOver(_, _)
SumOver(S, f) ==
    IF S = {} THEN 0
    ELSE LET x == CHOOSE y \in S : TRUE
         IN f[x] + SumOver(S \ {x}, f)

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

\* -------------------------------------------------------------------------
\* Reusable scenario profiles for .cfg constant overrides (`<-`)
\* -------------------------------------------------------------------------

\* Mixed active + socket-activated workloads (Pod 1 active e.g. nat64-0, Pod 2 lazy e.g. nat64-1)
Prof_MixedLazy == [p \in Pods |-> p = 2]

\* Profile 1: 3 hosts (host 3 highest headroom: maxMem=4 vs 3), symmetric Conflicts= pair
Prof_Conflicts_PodMem        == [p \in Pods |-> 1]
Prof_Conflicts_PodCpu        == [p \in Pods |-> 1]
Prof_Conflicts_PodConflicts  == [p \in Pods |-> IF p = 1 THEN {2} ELSE {1}]
Prof_Conflicts_InstalledOn   == [p \in Pods |-> Hosts]
Prof_Conflicts_HostMaxMem    == [h \in Hosts |-> IF h = 3 THEN 4 ELSE 3]
Prof_Conflicts_HostMaxCpu    == [h \in Hosts |-> 4]
Prof_Conflicts_HostJitterMem == [h \in Hosts |-> IF h = 3 THEN 4 ELSE 3]

\* Profile 2: Tight RAM/CPU capacity + non-trivial InstalledOn + static-pod CapacityJitter
\*   Pod 1: Mem=3, Cpu=2, InstalledOn={1, 2, 3}
\*   Pod 2: Mem=2, Cpu=2, InstalledOn={1, 3}   (host 2 ineligible -> non-vacuous EligibilityRespected)
\*   Hosts: 1=(3,3), 2=(3,4), 3=(4,4)          (3+2=5 > 4 -> NO host fits both pods!)
\*   Jitter: 1->1, 2->2, 3->1                  (drops below PodMem on every host without killing owned pod!)
Prof_Capacity_PodMem         == [p \in Pods |-> IF p = 1 THEN 3 ELSE 2]
Prof_Capacity_PodCpu         == [p \in Pods |-> 2]
Prof_Capacity_PodConflicts   == [p \in Pods |-> {}]
Prof_Capacity_InstalledOn    == [p \in Pods |-> IF p = 1 THEN {1, 2, 3} ELSE {1, 3}]
Prof_Capacity_HostMaxMem     == [h \in Hosts |-> IF h = 3 THEN 4 ELSE 3]
Prof_Capacity_HostMaxCpu     == [h \in Hosts |-> IF h = 1 THEN 3 ELSE 4]
Prof_Capacity_HostJitterMem  == [h \in Hosts |-> IF h = 2 THEN 2 ELSE 1]

\* -------------------------------------------------------------------------
\* 100% Facts-Only Wire States & Local Execution Phases (ZERO W_CLAIMING!)
\* -------------------------------------------------------------------------
HOST_NONE    == "NONE"
HOST_READY   == "READY"
HOST_STOPPED == "STOPPED"
HostStates   == {HOST_NONE, HOST_READY, HOST_STOPPED}

W_NONE          == "NONE"
W_OWNED_PAUSED  == "OWNED_PAUSED"
W_WAKING        == "WAKING"
W_OWNED_RUNNING == "OWNED_RUNNING"
W_READY         == "READY"
W_VETOED        == "VETOED"

OwnedWireStates  == {W_OWNED_PAUSED, W_WAKING, W_OWNED_RUNNING, W_READY}
AllPodWireStates == {W_NONE, W_OWNED_PAUSED, W_WAKING, W_OWNED_RUNNING, W_READY, W_VETOED}

PH_STOPPED       == "STOPPED"
PH_OWNED_PAUSED  == W_OWNED_PAUSED
PH_WAKING        == W_WAKING
PH_OWNED_RUNNING == W_OWNED_RUNNING
PH_READY         == W_READY
PH_FENCING       == "FENCING"

OwnedPhases           == {PH_OWNED_PAUSED, PH_WAKING, PH_OWNED_RUNNING, PH_READY}
ActiveContainerPhases == {PH_WAKING, PH_OWNED_RUNNING, PH_READY, PH_FENCING}
AllLocalPhases        == {PH_STOPPED, PH_OWNED_PAUSED, PH_WAKING, PH_OWNED_RUNNING, PH_READY, PH_FENCING}

VETO_NONE      == "NONE"
VETO_VOLUNTARY == "VOLUNTARY"
VetoKinds      == {VETO_NONE, VETO_VOLUNTARY}

NO_OWNER  == 0
MemValues == {0} \cup {HostMaxMem[h] : h \in Hosts} \cup {HostJitterMem[h] : h \in Hosts}

NO_HOST == <<HOST_NONE, 0>>
NO_POD  == <<FALSE, W_NONE>>

HostDomain == HostStates \X MemValues
PodDomain  == BOOLEAN \X AllPodWireStates

\* -------------------------------------------------------------------------
\* State Variables (facts-only BGP + purely local silent settleTimer)
\* -------------------------------------------------------------------------
VARIABLES
    alive,          \* [Hosts -> BOOLEAN]
    reachable,      \* [Hosts -> SUBSET Hosts]
    isolated,       \* SUBSET Hosts (symmetric core-RR isolation)
    drained,        \* [Hosts -> BOOLEAN]
    jittered,       \* [Hosts -> BOOLEAN]
    eligAnnounced,  \* [Pods -> BOOLEAN] (for ASYNC_BOOT pod-1-after-pod-2 wave)
    wakeCount,      \* 0..MAX_WAKES
    drainCount,     \* 0..MAX_DRAINS
    crashCount,     \* 0..MAX_CRASHES
    partitionCount, \* 0..MAX_PARTITIONS
    jitterCount,    \* 0..MAX_JITTER

    advHost,        \* [Hosts -> HostDomain]          SAFI 133 factual HOST_CAPACITY
    advPod,         \* [Hosts -> [Pods -> PodDomain]] SAFI 133 factual POD_RECORD (NO W_CLAIMING!)
    advRealVip,     \* [Hosts -> [Pods -> BOOLEAN]]   SAFI 1 factual container REAL_VIP

    ribHost,        \* [Hosts -> [Hosts -> HostDomain]]
    ribPod,         \* [Hosts -> [Hosts -> [Pods -> PodDomain]]]
    ribRealVip,     \* [Hosts -> [Hosts -> [Pods -> BOOLEAN]]]
    ribAge,         \* [Hosts -> 0..PROP_DELAY] (per-observer core-RR RIB age)

    localPhase,     \* [Hosts -> [Pods -> AllLocalPhases]]
    vetoKind,       \* [Hosts -> [Pods -> VetoKinds]]

    settling,       \* [Hosts -> [Pods -> BOOLEAN]] (purely local, NEVER advertised on wire!)
    settleTimer,    \* [Hosts -> [Pods -> 0..SETTLE_TICKS]] (purely local silent timer!)
    leaseElapsed,   \* [Hosts -> [Pods -> 0..StopDeadline]]
    fenceTimer,     \* [Hosts -> [Pods -> 0..FENCE_TICKS]]
    lastOwner,      \* [Hosts -> [Pods -> ({0} \cup Hosts)]]
    inHold,         \* [Hosts -> [Pods -> BOOLEAN]]
    holdTimer       \* [Hosts -> [Pods -> 0..TAKEOVER_HOLD]]

physVars == <<alive, reachable, isolated, drained, jittered, eligAnnounced,
              wakeCount, drainCount, crashCount, partitionCount, jitterCount>>
advVars  == <<advHost, advPod, advRealVip>>
ribVars  == <<ribHost, ribPod, ribRealVip, ribAge>>
locVars  == <<localPhase, vetoKind>>
tmrVars  == <<settling, settleTimer, leaseElapsed, fenceTimer, lastOwner, inHold, holdTimer>>
vars     == <<physVars, advVars, ribVars, locVars, tmrVars>>

TotalFaults == drainCount + crashCount + partitionCount + jitterCount

\* -------------------------------------------------------------------------
\* View & Convergence Helpers
\* -------------------------------------------------------------------------
VisibleLiveHosts(h) ==
    { s \in Hosts : ribHost[h][s][1] # HOST_NONE }

RawQuorum(h) ==
    ribHost[h][h][1] # HOST_NONE /\ HasMajority(Cardinality(VisibleLiveHosts(h)), Cardinality(Hosts))

OwnedPeers(h, p) ==
    { s \in Hosts : ribHost[h][s][1] # HOST_NONE /\ ribPod[h][s][p][2] \in OwnedWireStates }

RealVipPeers(h, p) ==
    { s \in Hosts : ribRealVip[h][s][p] }

AllOwnerPeers(h, p) ==
    OwnedPeers(h, p) \cup RealVipPeers(h, p)

PeerStale(o, s) ==
    \/ ribHost[o][s] # advHost[s]
    \/ ribPod[o][s] # advPod[s]
    \/ ribRealVip[o][s] # advRealVip[s]

ObserverStale(o) ==
    alive[o] /\ \E s \in reachable[o] \ {o} : PeerStale(o, s)

ClusterRibConverged ==
    \A o \in Hosts : ~ObserverStale(o)

BothPodsOwned ==
    \A p \in Pods : \E h \in Hosts : alive[h] /\ localPhase[h][p] \in OwnedPhases

NoSettlingOrFencingOrHolds ==
    /\ \A h \in Hosts, p \in Pods : alive[h] =>
         /\ ~settling[h][p]
         /\ localPhase[h][p] # PH_FENCING
         /\ leaseElapsed[h][p] = 0
         /\ ~inHold[h][p]

FaultAllowed ==
    ~FAULTS_AFTER_OWNED \/ (ClusterRibConverged /\ BothPodsOwned /\ NoSettlingOrFencingOrHolds)

\* -------------------------------------------------------------------------
\* Pass 1 Helpers (OWNED across all 4 sub-states + SAFI 1 REAL_VIP + local fencing)
\* -------------------------------------------------------------------------
Pass1Owner(h, p) ==
    LET ow == AllOwnerPeers(h, p)
    IN IF ow # {} THEN MinInt(ow)
       ELSE IF localPhase[h][p] \in OwnedPhases \cup {PH_FENCING} THEN h
       ELSE NO_OWNER

InitRemMem(h, bOwn0) ==
    [s \in Hosts |->
        IF ribHost[h][s][1] = HOST_READY
        THEN ribHost[h][s][2] - SumOver({ p \in Pods : bOwn0[p] = s }, PodMem)
        ELSE 0]

InitRemCpu(h, bOwn0) ==
    [s \in Hosts |->
        IF ribHost[h][s][1] = HOST_READY
        THEN HostMaxCpu[s] - SumOver({ p \in Pods : bOwn0[p] = s }, PodCpu)
        ELSE 0]

ObsMaxMem(h) ==
    [s \in Hosts |-> ribHost[h][s][2]]

\* -------------------------------------------------------------------------
\* Atomic Pure-Local Pass 2 Priority-Ordered place() Fold over p = 1..NumPods
\* Zero wire messages during SETTLE_TICKS: only local settling/settleTimer
\* change until settleTimer >= SETTLE_TICKS promotes directly W_NONE -> OWNED.
\* Strictly call-by-value continuation helpers (zero repeated BestHost evals).
\* -------------------------------------------------------------------------
RECURSIVE Pass2Fold(_, _, _, _, _, _, _, _, _, _, _, _, _, _, _)

Pass2UnownedWinner(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
                   lOwner, inH, hTimer, vKind, fTimer, holding, w) ==
    IF w # h \/ holding THEN
        \* place() does not pick h, or uniform TAKEOVER_HOLD is still active:
        \* silently reset local settleTimer to 0 (zero wire churn!)
        Pass2Fold(
            h, p + 1, maxMem,
            IF PLACE_SEQUENTIAL_DEDUCT THEN [remMem EXCEPT ![w] = @ - PodMem[p]] ELSE remMem,
            IF PLACE_SEQUENTIAL_DEDUCT THEN [remCpu EXCEPT ![w] = @ - PodCpu[p]] ELSE remCpu,
            IF PLACE_SEQUENTIAL_DEDUCT THEN [bOwner EXCEPT ![p] = w]             ELSE bOwner,
            aPod, lPhase,
            IF sFlag[p]       THEN [sFlag  EXCEPT ![p] = FALSE] ELSE sFlag,
            IF sTimer[p] > 0  THEN [sTimer EXCEPT ![p] = 0]     ELSE sTimer,
            lOwner, inH, hTimer, vKind, fTimer)
    ELSE IF sFlag[p] /\ sTimer[p] >= SETTLE_TICKS THEN
        \* Pure local silent SETTLE_TICKS elapsed continuously while place() selected h:
        \* promote directly from W_NONE -> W_OWNED_PAUSED (if lazy) or W_OWNED_RUNNING (if active).
        \* When PLACE_SEQUENTIAL_DEDUCT = TRUE, deduct RAM/CPU and mark bOwner[p] = h for subsequent pods;
        \* when PLACE_SEQUENTIAL_DEDUCT = FALSE (negative boundary), each unowned pod evaluates independently
        \* against the Pass 1 snapshot, letting both conflicting pods promote on the same host!
        LET initState == IF IS_LAZY_POD[p] THEN PH_OWNED_PAUSED ELSE PH_OWNED_RUNNING
        IN Pass2Fold(
               h, p + 1, maxMem,
               IF PLACE_SEQUENTIAL_DEDUCT THEN [remMem EXCEPT ![h] = @ - PodMem[p]] ELSE remMem,
               IF PLACE_SEQUENTIAL_DEDUCT THEN [remCpu EXCEPT ![h] = @ - PodCpu[p]] ELSE remCpu,
               IF PLACE_SEQUENTIAL_DEDUCT THEN [bOwner EXCEPT ![p] = h]             ELSE bOwner,
               [aPod   EXCEPT ![p] = <<@[1], initState>>],
               [lPhase EXCEPT ![p] = initState],
               [sFlag  EXCEPT ![p] = FALSE],
               [sTimer EXCEPT ![p] = 0],
               [lOwner EXCEPT ![p] = h],
               inH, hTimer, vKind, fTimer)
    ELSE
        \* Start or continue purely local silent settleTimer toward SETTLE_TICKS (advPod UNCHANGED!)
        Pass2Fold(
            h, p + 1, maxMem,
            IF PLACE_SEQUENTIAL_DEDUCT THEN [remMem EXCEPT ![h] = @ - PodMem[p]] ELSE remMem,
            IF PLACE_SEQUENTIAL_DEDUCT THEN [remCpu EXCEPT ![h] = @ - PodCpu[p]] ELSE remCpu,
            IF PLACE_SEQUENTIAL_DEDUCT THEN [bOwner EXCEPT ![p] = h]             ELSE bOwner,
            aPod, lPhase,
            IF ~sFlag[p] THEN [sFlag EXCEPT ![p] = TRUE] ELSE sFlag,
            sTimer, lOwner, inH, hTimer, vKind, fTimer)

Pass2UnownedSelect(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
                   lOwner, inH, hTimer, vKind, fTimer, holding, eligHosts) ==
    IF eligHosts = {} THEN
        Pass2Fold(
            h, p + 1, maxMem, remMem, remCpu, bOwner, aPod, lPhase,
            IF sFlag[p]      THEN [sFlag  EXCEPT ![p] = FALSE] ELSE sFlag,
            IF sTimer[p] > 0 THEN [sTimer EXCEPT ![p] = 0]     ELSE sTimer,
            lOwner, inH, hTimer, vKind, fTimer)
    ELSE
        Pass2UnownedWinner(
            h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
            lOwner, inH, hTimer, vKind, fTimer,
            holding, BestHost(eligHosts, remMem, remCpu, maxMem, HostMaxCpu))

Pass2UnownedHold(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
                 lOwner, inH, hTimer, vKind, fTimer, lo1, inH1, hTimer1) ==
    LET forbidden == { bOwner[c] : c \in { k \in PodConflicts[p] : bOwner[k] # NO_OWNER } }
        eligHosts == { s \in InstalledOn[p] :
                         /\ ribHost[h][s][1] = HOST_READY
                         /\ ~(s = h /\ drained[h])
                         /\ ribPod[h][s][p][1]
                         /\ ribPod[h][s][p][2] # W_VETOED
                         /\ ~(s = h /\ vKind[p] # VETO_NONE)
                         /\ s \notin forbidden
                         /\ remMem[s] >= PodMem[p]
                         /\ remCpu[s] >= PodCpu[p] }
    IN Pass2UnownedSelect(
           h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
           IF lOwner[p] # lo1     THEN [lOwner EXCEPT ![p] = lo1]     ELSE lOwner,
           IF inH[p]    # inH1    THEN [inH    EXCEPT ![p] = inH1]    ELSE inH,
           IF hTimer[p] # hTimer1 THEN [hTimer EXCEPT ![p] = hTimer1] ELSE hTimer,
           vKind, fTimer, inH1, eligHosts)

Pass2Unowned(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
             lOwner, inH, hTimer, vKind, fTimer) ==
    LET lo == lOwner[p]
    IN IF lo = NO_OWNER THEN
           Pass2UnownedHold(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
                            lOwner, inH, hTimer, vKind, fTimer, NO_OWNER, FALSE, 0)
       ELSE IF ribHost[h][lo][1] # HOST_NONE THEN
           \* Old owner is still live and withdrew OWNED/REAL_VIP cleanly -> 0 ms hold
           Pass2UnownedHold(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
                            lOwner, inH, hTimer, vKind, fTimer, NO_OWNER, FALSE, 0)
       ELSE IF ~inH[p] THEN
           \* Old owner vanished ungracefully -> enforce uniform TAKEOVER_HOLD (even if last seen OWNED_PAUSED)
           Pass2UnownedHold(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
                            lOwner, inH, hTimer, vKind, fTimer, lo, TRUE, 0)
       ELSE IF hTimer[p] >= TAKEOVER_HOLD THEN
           \* Uniform TAKEOVER_HOLD elapsed -> permit deterministic takeover
           Pass2UnownedHold(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
                            lOwner, inH, hTimer, vKind, fTimer, NO_OWNER, FALSE, 0)
       ELSE
           \* Still inside uniform TAKEOVER_HOLD
           Pass2UnownedHold(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
                            lOwner, inH, hTimer, vKind, fTimer, lo, TRUE, hTimer[p])

Pass2Owned(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
           lOwner, inH, hTimer, vKind, fTimer, w) ==
    LET \* Defensive dual-OWNED safety valve (DualOwnedTieBreakYield): lower host ID wins if ever both own
        tieLose  == lPhase[p] \in OwnedPhases /\ w < h
        \* Voluntary roll auto-unevict without epochs: clears once ANY peer holds any OWNED sub-state
        clearVol == vKind[p] = VETO_VOLUNTARY /\ w # h /\ w \in OwnedPeers(h, p)
    IN Pass2Fold(
           h, p + 1, maxMem, remMem, remCpu, bOwner,
           IF clearVol THEN [aPod EXCEPT ![p] = <<@[1], W_NONE>>] ELSE aPod,
           IF tieLose  THEN [lPhase EXCEPT ![p] = PH_FENCING]     ELSE lPhase,
           IF sFlag[p]      THEN [sFlag  EXCEPT ![p] = FALSE] ELSE sFlag,
           IF sTimer[p] > 0 THEN [sTimer EXCEPT ![p] = 0]     ELSE sTimer,
           IF w \in AllOwnerPeers(h, p) /\ lOwner[p] # w THEN [lOwner EXCEPT ![p] = w] ELSE lOwner,
           IF inH[p]        THEN [inH    EXCEPT ![p] = FALSE] ELSE inH,
           IF hTimer[p] > 0 THEN [hTimer EXCEPT ![p] = 0]     ELSE hTimer,
           IF clearVol      THEN [vKind  EXCEPT ![p] = VETO_NONE] ELSE vKind,
           IF tieLose       THEN [fTimer EXCEPT ![p] = FENCE_TICKS] ELSE fTimer)

Pass2Fold(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
          lOwner, inH, hTimer, vKind, fTimer) ==
    IF p > NumPods THEN
        [aPod |-> aPod, lPhase |-> lPhase, sFlag |-> sFlag, sTimer |-> sTimer,
         lOwner |-> lOwner, inH |-> inH, hTimer |-> hTimer,
         vKind |-> vKind, fTimer |-> fTimer]
    ELSE IF lPhase[p] = PH_FENCING THEN
        Pass2Fold(h, p + 1, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
                  lOwner, inH, hTimer, vKind, fTimer)
    ELSE IF bOwner[p] # NO_OWNER THEN
        Pass2Owned(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
                   lOwner, inH, hTimer, vKind, fTimer, bOwner[p])
    ELSE
        Pass2Unowned(h, p, maxMem, remMem, remCpu, bOwner, aPod, lPhase, sFlag, sTimer,
                     lOwner, inH, hTimer, vKind, fTimer)

\* -------------------------------------------------------------------------
\* Initial State
\* -------------------------------------------------------------------------
InitLiveHosts ==
    IF START_HOST3_OFFLINE THEN Hosts \ {MaxInt(Hosts)} ELSE Hosts

InitElig ==
    [p \in Pods |-> ~ASYNC_BOOT \/ p # 1]

Init ==
    /\ alive          = [h \in Hosts |-> h \in InitLiveHosts]
    /\ reachable      = [h \in Hosts |-> IF h \in InitLiveHosts THEN InitLiveHosts ELSE {}]
    /\ isolated       = {}
    /\ drained        = [h \in Hosts |-> FALSE]
    /\ jittered       = [h \in Hosts |-> FALSE]
    /\ eligAnnounced  = InitElig
    /\ wakeCount      = 0
    /\ drainCount     = 0
    /\ crashCount     = 0
    /\ partitionCount = 0
    /\ jitterCount    = 0

    /\ advHost        = [h \in Hosts |->
                           IF h \in InitLiveHosts THEN <<HOST_READY, HostMaxMem[h]>> ELSE NO_HOST]
    /\ advPod         = [h \in Hosts |-> [p \in Pods |->
                           IF h \in InitLiveHosts
                           THEN <<(h \in InstalledOn[p] /\ InitElig[p]), W_NONE>>
                           ELSE NO_POD]]
    /\ advRealVip     = [h \in Hosts |-> [p \in Pods |-> FALSE]]

    /\ ribHost        = [o \in Hosts |-> [s \in Hosts |->
                           IF o \in InitLiveHosts /\ s \in InitLiveHosts
                           THEN <<HOST_READY, HostMaxMem[s]>>
                           ELSE NO_HOST]]
    /\ ribPod         = [o \in Hosts |-> [s \in Hosts |-> [p \in Pods |->
                           IF o \in InitLiveHosts /\ s \in InitLiveHosts
                           THEN <<(s \in InstalledOn[p] /\ InitElig[p]), W_NONE>>
                           ELSE NO_POD]]]
    /\ ribRealVip     = [o \in Hosts |-> [s \in Hosts |-> [p \in Pods |-> FALSE]]]
    /\ ribAge         = [o \in Hosts |-> 0]

    /\ localPhase     = [h \in Hosts |-> [p \in Pods |-> PH_STOPPED]]
    /\ vetoKind       = [h \in Hosts |-> [p \in Pods |-> VETO_NONE]]

    /\ settling       = [h \in Hosts |-> [p \in Pods |-> FALSE]]
    /\ settleTimer    = [h \in Hosts |-> [p \in Pods |-> 0]]
    /\ leaseElapsed   = [h \in Hosts |-> [p \in Pods |-> 0]]
    /\ fenceTimer     = [h \in Hosts |-> [p \in Pods |-> 0]]
    /\ lastOwner      = [h \in Hosts |-> [p \in Pods |-> NO_OWNER]]
    /\ inHold         = [h \in Hosts |-> [p \in Pods |-> FALSE]]
    /\ holdTimer      = [h \in Hosts |-> [p \in Pods |-> 0]]

\* -------------------------------------------------------------------------
\* Action 1: AnnounceEligible (ASYNC_BOOT wave for higher-priority pod 1)
\* -------------------------------------------------------------------------
AnnounceEligible(p) ==
    /\ ASYNC_BOOT
    /\ ~eligAnnounced[p]
    /\ eligAnnounced' = [eligAnnounced EXCEPT ![p] = TRUE]
    /\ advPod' = [h \in Hosts |-> [k \in Pods |->
                    IF k = p /\ alive[h] /\ h \in InstalledOn[p]
                    THEN <<TRUE, advPod[h][k][2]>>
                    ELSE advPod[h][k]]]
    /\ ribPod' = [o \in Hosts |-> [s \in Hosts |-> [k \in Pods |->
                    IF k = p /\ o = s /\ alive[o] /\ o \in InstalledOn[p]
                    THEN <<TRUE, ribPod[o][s][k][2]>>
                    ELSE ribPod[o][s][k]]]]
    /\ UNCHANGED <<alive, reachable, isolated, drained, jittered,
                   wakeCount, drainCount, crashCount, partitionCount, jitterCount,
                   advHost, advRealVip, ribHost, ribRealVip, ribAge, locVars, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 2: ReconcileHost (atomic Pass 1 + Pass 2 pure local deterministic solver)
\* Uses \E singleton bindings so Pass 1 maps and Pass2Fold evaluate ONCE.
\* -------------------------------------------------------------------------
ReconcileHost(h) ==
    /\ alive[h]
    /\ RawQuorum(h)
    /\ \E bOwn0   \in {[p \in Pods |-> Pass1Owner(h, p)]},
          maxMem0 \in {ObsMaxMem(h)} :
         \E remMem0 \in {InitRemMem(h, bOwn0)},
            remCpu0 \in {InitRemCpu(h, bOwn0)} :
           \E res \in {Pass2Fold(
                         h, 1, maxMem0, remMem0, remCpu0, bOwn0,
                         advPod[h], localPhase[h], settling[h], settleTimer[h],
                         lastOwner[h], inHold[h], holdTimer[h], vetoKind[h], fenceTimer[h])} :
             \E newLease \in {[p \in Pods |->
                                IF res.lPhase[p] # PH_FENCING THEN 0 ELSE leaseElapsed[h][p]]} :
               /\ ( \/ res.aPod   # advPod[h]
                    \/ res.lPhase # localPhase[h]
                    \/ res.sFlag  # settling[h]
                    \/ res.sTimer # settleTimer[h]
                    \/ res.lOwner # lastOwner[h]
                    \/ res.inH    # inHold[h]
                    \/ res.hTimer # holdTimer[h]
                    \/ res.vKind  # vetoKind[h]
                    \/ res.fTimer # fenceTimer[h]
                    \/ newLease   # leaseElapsed[h] )
               /\ advPod'       = [advPod       EXCEPT ![h] = res.aPod]
               /\ ribPod'       = [ribPod       EXCEPT ![h][h] = res.aPod]
               /\ localPhase'   = [localPhase   EXCEPT ![h] = res.lPhase]
               /\ vetoKind'     = [vetoKind     EXCEPT ![h] = res.vKind]
               /\ settling'     = [settling     EXCEPT ![h] = res.sFlag]
               /\ settleTimer'  = [settleTimer  EXCEPT ![h] = res.sTimer]
               /\ leaseElapsed' = [leaseElapsed EXCEPT ![h] = newLease]
               /\ fenceTimer'   = [fenceTimer   EXCEPT ![h] = res.fTimer]
               /\ lastOwner'    = [lastOwner    EXCEPT ![h] = res.lOwner]
               /\ inHold'       = [inHold       EXCEPT ![h] = res.inH]
               /\ holdTimer'    = [holdTimer    EXCEPT ![h] = res.hTimer]
    /\ UNCHANGED <<physVars, advHost, advRealVip, ribHost, ribRealVip, ribAge>>

\* -------------------------------------------------------------------------
\* Actions 3-6: Local Execution Lifecycle on Owner (Orthogonal to Ownership!)
\* NEVER triggers election or SETTLE_TICKS; transitions stay inside OwnedPhases.
\* -------------------------------------------------------------------------
LocalSocketWake(h, p) ==
    /\ IS_LAZY_POD[p]
    /\ wakeCount < MAX_WAKES
    /\ alive[h] /\ ~drained[h]
    /\ localPhase[h][p] = PH_OWNED_PAUSED
    \* Sound POR: wait for reachable peers to observe OWNED_PAUSED (trivially TRUE when partitioned,
    \* so an isolated owner can still wake PAUSED->WAKING->RUNNING before fencing!)
    /\ \A o \in reachable[h] : ribPod[o][h][p] = advPod[h][p]
    /\ leaseElapsed[h][p] < StopDeadline
    /\ localPhase' = [localPhase EXCEPT ![h][p] = PH_WAKING]
    /\ advPod'     = [advPod     EXCEPT ![h][p] = <<@[1], W_WAKING>>]
    /\ ribPod'     = [ribPod     EXCEPT ![h][h][p] = <<@[1], W_WAKING>>]
    /\ wakeCount'  = wakeCount + 1
    /\ UNCHANGED <<alive, reachable, isolated, drained, jittered, eligAnnounced,
                   drainCount, crashCount, partitionCount, jitterCount,
                   advHost, advRealVip, ribHost, ribRealVip, ribAge, vetoKind, tmrVars>>

LocalWakeStarted(h, p) ==
    /\ alive[h] /\ ~drained[h]
    /\ localPhase[h][p] = PH_WAKING
    /\ \A o \in reachable[h] : ribPod[o][h][p] = advPod[h][p]
    /\ leaseElapsed[h][p] < StopDeadline
    /\ localPhase' = [localPhase EXCEPT ![h][p] = PH_OWNED_RUNNING]
    /\ advPod'     = [advPod     EXCEPT ![h][p] = <<@[1], W_OWNED_RUNNING>>]
    /\ ribPod'     = [ribPod     EXCEPT ![h][h][p] = <<@[1], W_OWNED_RUNNING>>]
    /\ UNCHANGED <<physVars, advHost, advRealVip, ribHost, ribRealVip, ribAge, vetoKind, tmrVars>>

LocalPodReady(h, p) ==
    /\ alive[h] /\ ~drained[h]
    /\ localPhase[h][p] = PH_OWNED_RUNNING
    /\ \A o \in reachable[h] : ribPod[o][h][p] = advPod[h][p]
    /\ leaseElapsed[h][p] < StopDeadline
    /\ localPhase' = [localPhase EXCEPT ![h][p] = PH_READY]
    /\ advPod'     = [advPod     EXCEPT ![h][p] = <<@[1], W_READY>>]
    /\ ribPod'     = [ribPod     EXCEPT ![h][h][p] = <<@[1], W_READY>>]
    /\ advRealVip' = [advRealVip EXCEPT ![h][p] = TRUE]
    /\ ribRealVip' = [ribRealVip EXCEPT ![h][h][p] = TRUE]
    /\ UNCHANGED <<physVars, advHost, ribHost, ribAge, vetoKind, tmrVars>>

LocalIdlePause(h, p) ==
    /\ IS_LAZY_POD[p]
    /\ alive[h] /\ ~drained[h]
    /\ RawQuorum(h)
    /\ localPhase[h][p] = PH_READY
    /\ \A o \in reachable[h] : ribPod[o][h][p] = advPod[h][p] /\ ribRealVip[o][h][p] = advRealVip[h][p]
    \* Clean idle exit stays OWNED_PAUSED and withdraws REAL_VIP (zero election, zero SETTLE_TICKS!)
    /\ localPhase' = [localPhase EXCEPT ![h][p] = PH_OWNED_PAUSED]
    /\ advPod'     = [advPod     EXCEPT ![h][p] = <<@[1], W_OWNED_PAUSED>>]
    /\ ribPod'     = [ribPod     EXCEPT ![h][h][p] = <<@[1], W_OWNED_PAUSED>>]
    /\ advRealVip' = [advRealVip EXCEPT ![h][p] = FALSE]
    /\ ribRealVip' = [ribRealVip EXCEPT ![h][h][p] = FALSE]
    /\ UNCHANGED <<physVars, advHost, ribHost, ribAge, vetoKind, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 7: ReconcileStartFence (quorum loss -> reset silent settle, fence all 4 sub-states)
\* -------------------------------------------------------------------------
ReconcileStartFence(h) ==
    /\ alive[h]
    /\ ~RawQuorum(h)
    /\ LET hasOwn == \E p \in Pods : localPhase[h][p] \in OwnedPhases
           dueOwn == \E p \in Pods : localPhase[h][p] \in OwnedPhases
                                     /\ (drained[h] \/ leaseElapsed[h][p] >= StopDeadline)
           hasLoc == \E p \in Pods : settling[h][p] \/ inHold[h][p]
       IN /\ (dueOwn \/ (~hasOwn /\ hasLoc))
          /\ localPhase'  = [localPhase  EXCEPT ![h] = [p \in Pods |->
                               IF localPhase[h][p] \in OwnedPhases
                               THEN PH_FENCING ELSE localPhase[h][p]]]
          /\ fenceTimer'  = [fenceTimer  EXCEPT ![h] = [p \in Pods |->
                               IF localPhase[h][p] \in OwnedPhases
                               THEN FENCE_TICKS ELSE fenceTimer[h][p]]]
          /\ settling'    = [settling    EXCEPT ![h] = [p \in Pods |-> FALSE]]
          /\ settleTimer' = [settleTimer EXCEPT ![h] = [p \in Pods |-> 0]]
          /\ inHold'      = [inHold      EXCEPT ![h] = [p \in Pods |-> FALSE]]
          /\ holdTimer'   = [holdTimer   EXCEPT ![h] = [p \in Pods |-> 0]]
    /\ UNCHANGED <<physVars, advVars, ribVars, vetoKind, leaseElapsed, lastOwner>>

\* -------------------------------------------------------------------------
\* Action 8: FinishFence (SIGKILL + wake-route flush -> PH_STOPPED, withdraw OWNED & REAL_VIP)
\* -------------------------------------------------------------------------
FinishFence(h, p) ==
    /\ alive[h]
    /\ localPhase[h][p] = PH_FENCING
    /\ fenceTimer[h][p] = 0
    /\ localPhase'   = [localPhase   EXCEPT ![h][p] = PH_STOPPED]
    /\ leaseElapsed' = [leaseElapsed EXCEPT ![h][p] = 0]
    /\ advPod'       = [advPod       EXCEPT ![h][p] = <<@[1], W_NONE>>]
    /\ ribPod'       = [ribPod       EXCEPT ![h][h][p] = <<@[1], W_NONE>>]
    /\ advRealVip'   = [advRealVip   EXCEPT ![h][p] = FALSE]
    /\ ribRealVip'   = [ribRealVip   EXCEPT ![h][h][p] = FALSE]
    /\ UNCHANGED <<physVars, advHost, ribHost, ribAge, vetoKind,
                   settling, settleTimer, fenceTimer, lastOwner, inHold, holdTimer>>

\* -------------------------------------------------------------------------
\* Actions 9-10: Core-RR Bounded Async BGP/BMP Propagation
\* (observer snapshot from cr-00/cr-01 + jitter HOST_CAPACITY ahead of POD_RECORD)
\* -------------------------------------------------------------------------
BgpSyncObserver(o) ==
    /\ ObserverStale(o)
    /\ ribHost'    = [ribHost    EXCEPT ![o] = [s \in Hosts |->
                        IF s \in reachable[o] \ {o} THEN advHost[s] ELSE ribHost[o][s]]]
    /\ ribPod'     = [ribPod     EXCEPT ![o] = [s \in Hosts |->
                        IF s \in reachable[o] \ {o} THEN advPod[s]  ELSE ribPod[o][s]]]
    /\ ribRealVip' = [ribRealVip EXCEPT ![o] = [s \in Hosts |->
                        IF s \in reachable[o] \ {o} THEN advRealVip[s] ELSE ribRealVip[o][s]]]
    /\ ribAge'     = [ribAge     EXCEPT ![o] = 0]
    /\ lastOwner'  = [lastOwner  EXCEPT ![o] = [p \in Pods |->
                        LET ow == { s \in reachable[o] \ {o} :
                                    (advHost[s][1] # HOST_NONE /\ advPod[s][p][2] \in OwnedWireStates)
                                    \/ advRealVip[s][p] }
                        IN IF ow # {} THEN MinInt(ow) ELSE lastOwner[o][p]]]
    /\ UNCHANGED <<physVars, advVars, locVars, settling, settleTimer, leaseElapsed, fenceTimer, inHold, holdTimer>>

BgpSyncHostOnly(o) ==
    /\ ALLOW_CAPACITY_JITTER
    /\ \E x \in Hosts : jittered[x]
    /\ alive[o]
    /\ \E s \in reachable[o] \ {o} : ribHost[o][s][1] # HOST_NONE /\ ribHost[o][s] # advHost[s]
    /\ ribHost' = [ribHost EXCEPT ![o] = [s \in Hosts |->
                     IF s \in reachable[o] \ {o} /\ ribHost[o][s][1] # HOST_NONE
                     THEN advHost[s] ELSE ribHost[o][s]]]
    /\ ribAge'  = [ribAge  EXCEPT ![o] =
                     IF \A s \in reachable[o] \ {o} :
                          (ribHost[o][s][1] # HOST_NONE \/ ribHost[o][s] = advHost[s])
                          /\ ribPod[o][s] = advPod[s]
                          /\ ribRealVip[o][s] = advRealVip[s]
                     THEN 0 ELSE ribAge[o]]
    /\ UNCHANGED <<physVars, advVars, ribPod, ribRealVip, locVars, tmrVars>>

ClearUnreachableRib(newReach) ==
    /\ ribHost'    = [o \in Hosts |-> [s \in Hosts |->
                        IF s \in newReach[o] THEN ribHost[o][s] ELSE NO_HOST]]
    /\ ribPod'     = [o \in Hosts |-> [s \in Hosts |->
                        IF s \in newReach[o] THEN ribPod[o][s]  ELSE [p \in Pods |-> NO_POD]]]
    /\ ribRealVip' = [o \in Hosts |-> [s \in Hosts |->
                        IF s \in newReach[o] THEN ribRealVip[o][s] ELSE [p \in Pods |-> FALSE]]]
    /\ ribAge'     = [o \in Hosts |->
                        IF \E s \in newReach[o] \ {o} : PeerStale(o, s) THEN ribAge[o] ELSE 0]

\* -------------------------------------------------------------------------
\* Actions 11-13: Voluntary DrainNode, UndrainNode & EvictPod (from ALL 4 sub-states)
\* -------------------------------------------------------------------------
CanHostPodNow(o, p) ==
    /\ o \in InstalledOn[p]
    /\ alive[o] /\ ~drained[o]
    /\ vetoKind[o][p] = VETO_NONE
    /\ advHost[o][2] - SumOver({ k \in Pods : localPhase[o][k] # PH_STOPPED }, PodMem) >= PodMem[p]
    /\ HostMaxCpu[o] - SumOver({ k \in Pods : localPhase[o][k] # PH_STOPPED }, PodCpu) >= PodCpu[p]
    /\ \A c \in PodConflicts[p] : localPhase[o][c] = PH_STOPPED

DrainNode(h) ==
    /\ drainCount < MAX_DRAINS
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ alive[h] /\ ~drained[h]
    /\ \E p \in Pods : localPhase[h][p] \in OwnedPhases
    /\ \A p \in Pods : localPhase[h][p] # PH_FENCING
    /\ \E newH  \in {<<HOST_STOPPED, 0>>},
          newPd \in {[p \in Pods |-> <<advPod[h][p][1], W_NONE>>]},
          newRv \in {[p \in Pods |-> FALSE]} :
         /\ drained'      = [drained      EXCEPT ![h] = TRUE]
         /\ advHost'      = [advHost      EXCEPT ![h] = newH]
         /\ ribHost'      = [ribHost      EXCEPT ![h][h] = newH]
         /\ advPod'       = [advPod       EXCEPT ![h] = newPd]
         /\ ribPod'       = [ribPod       EXCEPT ![h][h] = newPd]
         /\ advRealVip'   = [advRealVip   EXCEPT ![h] = newRv]
         /\ ribRealVip'   = [ribRealVip   EXCEPT ![h][h] = newRv]
         /\ localPhase'   = [localPhase   EXCEPT ![h] = [p \in Pods |-> PH_STOPPED]]
         /\ vetoKind'     = [vetoKind     EXCEPT ![h] = [p \in Pods |-> VETO_NONE]]
         /\ settling'     = [settling     EXCEPT ![h] = [p \in Pods |-> FALSE]]
         /\ settleTimer'  = [settleTimer  EXCEPT ![h] = [p \in Pods |-> 0]]
         /\ leaseElapsed' = [leaseElapsed EXCEPT ![h] = [p \in Pods |-> 0]]
         /\ lastOwner'    = [lastOwner    EXCEPT ![h] = [p \in Pods |->
                               IF lastOwner[h][p] = h THEN NO_OWNER ELSE lastOwner[h][p]]]
         /\ drainCount'   = drainCount + 1
    /\ UNCHANGED <<alive, reachable, isolated, jittered, eligAnnounced,
                   wakeCount, crashCount, partitionCount, jitterCount,
                   ribAge, fenceTimer, inHold, holdTimer>>

UndrainNode(h) ==
    /\ alive[h] /\ drained[h]
    /\ ClusterRibConverged
    /\ NoSettlingOrFencingOrHolds
    \* Wait until any movable pod has failed over; if an unowned pod has zero capacity/eligibility
    \* on remaining undrained hosts, permit undraining h so the cluster can restore it.
    /\ ( ~FAULTS_AFTER_OWNED
         \/ BothPodsOwned
         \/ ~\E p \in Pods :
              (\A x \in Hosts : localPhase[x][p] \notin OwnedPhases)
              /\ \E o \in Hosts \ {h} : CanHostPodNow(o, p) )
    /\ \E newH \in {<<HOST_READY, IF jittered[h] THEN HostJitterMem[h] ELSE HostMaxMem[h]>>} :
         /\ drained' = [drained EXCEPT ![h] = FALSE]
         /\ advHost' = [advHost EXCEPT ![h] = newH]
         /\ ribHost' = [ribHost EXCEPT ![h][h] = newH]
    /\ UNCHANGED <<alive, reachable, isolated, jittered, eligAnnounced,
                   wakeCount, drainCount, crashCount, partitionCount, jitterCount,
                   advPod, advRealVip, ribPod, ribRealVip, ribAge, locVars, tmrVars>>

EvictPod(h, p) ==
    /\ drainCount < MAX_DRAINS
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ alive[h] /\ ~drained[h]
    /\ localPhase[h][p] \in OwnedPhases
    \* Operator voluntary roll requires another live eligible host with capacity/anti-affinity headroom
    /\ \E o \in Hosts \ {h} : CanHostPodNow(o, p)
    /\ localPhase'   = [localPhase   EXCEPT ![h][p] = PH_STOPPED]
    /\ vetoKind'     = [vetoKind     EXCEPT ![h][p] = VETO_VOLUNTARY]
    /\ advPod'       = [advPod       EXCEPT ![h][p] = <<@[1], W_VETOED>>]
    /\ ribPod'       = [ribPod       EXCEPT ![h][h][p] = <<@[1], W_VETOED>>]
    /\ advRealVip'   = [advRealVip   EXCEPT ![h][p] = FALSE]
    /\ ribRealVip'   = [ribRealVip   EXCEPT ![h][h][p] = FALSE]
    /\ settling'     = [settling     EXCEPT ![h][p] = FALSE]
    /\ settleTimer'  = [settleTimer  EXCEPT ![h][p] = 0]
    /\ leaseElapsed' = [leaseElapsed EXCEPT ![h][p] = 0]
    /\ lastOwner'    = [lastOwner    EXCEPT ![h][p] = NO_OWNER]
    /\ drainCount'   = drainCount + 1
    /\ UNCHANGED <<alive, reachable, isolated, drained, jittered, eligAnnounced,
                   wakeCount, crashCount, partitionCount, jitterCount,
                   advHost, ribHost, ribAge, fenceTimer, inHold, holdTimer>>

\* -------------------------------------------------------------------------
\* Actions 14-15: Static-Pod CapacityJitter & CapacityRestore
\* -------------------------------------------------------------------------
CapacityJitter(h) ==
    /\ ALLOW_CAPACITY_JITTER
    /\ jitterCount < MAX_JITTER
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ alive[h] /\ ~drained[h] /\ ~jittered[h]
    /\ HostJitterMem[h] < HostMaxMem[h]
    /\ \E p \in Pods : localPhase[h][p] \in OwnedPhases
    /\ \E newH \in {<<HOST_READY, HostJitterMem[h]>>} :
         /\ jittered'    = [jittered EXCEPT ![h] = TRUE]
         /\ advHost'     = [advHost  EXCEPT ![h] = newH]
         /\ ribHost'     = [ribHost  EXCEPT ![h][h] = newH]
         /\ jitterCount' = jitterCount + 1
    /\ UNCHANGED <<alive, reachable, isolated, drained, eligAnnounced,
                   wakeCount, drainCount, crashCount, partitionCount,
                   advPod, advRealVip, ribPod, ribRealVip, ribAge, locVars, tmrVars>>

CapacityRestore(h) ==
    /\ ALLOW_CAPACITY_JITTER
    /\ alive[h] /\ ~drained[h] /\ jittered[h]
    /\ ClusterRibConverged
    /\ \E newH \in {<<HOST_READY, HostMaxMem[h]>>} :
         /\ jittered' = [jittered EXCEPT ![h] = FALSE]
         /\ advHost'  = [advHost  EXCEPT ![h] = newH]
         /\ ribHost'  = [ribHost  EXCEPT ![h][h] = newH]
    /\ UNCHANGED <<alive, reachable, isolated, drained, eligAnnounced,
                   wakeCount, drainCount, crashCount, partitionCount, jitterCount,
                   advPod, advRealVip, ribPod, ribRealVip, ribAge, locVars, tmrVars>>

\* -------------------------------------------------------------------------
\* Actions 16-19: Symmetric Partition (Core RR), Heal, HostCrash & HostRecover/Join
\* -------------------------------------------------------------------------
PartitionIsolate(h) ==
    /\ partitionCount < MAX_PARTITIONS
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ alive[h] /\ h \notin isolated
    /\ \E p \in Pods : localPhase[h][p] \in OwnedPhases
    /\ \E newReach \in {[x \in Hosts |-> IF x = h THEN {h} ELSE reachable[x] \ {h}]} :
         /\ reachable' = newReach
         /\ ClearUnreachableRib(newReach)
    /\ isolated'       = isolated \cup {h}
    /\ partitionCount' = partitionCount + 1
    /\ UNCHANGED <<alive, drained, jittered, eligAnnounced,
                   wakeCount, drainCount, crashCount, jitterCount,
                   advVars, locVars, tmrVars>>

PartitionSettled ==
    /\ ClusterRibConverged
    /\ BothPodsOwned
    /\ ~\E h \in Hosts, p \in Pods : alive[h] /\ localPhase[h][p] = PH_FENCING
    /\ ~\E h \in Hosts, p \in Pods : alive[h] /\ ~RawQuorum(h) /\ localPhase[h][p] \in OwnedPhases
    /\ ~\E h \in Hosts, p \in Pods : alive[h] /\ inHold[h][p] /\ holdTimer[h][p] < TAKEOVER_HOLD

HealNetwork ==
    /\ isolated # {}
    /\ (~FAULTS_AFTER_OWNED \/ PartitionSettled)
    /\ reachable' = [x \in Hosts |-> IF alive[x] THEN { y \in Hosts : alive[y] } ELSE {}]
    /\ isolated'  = {}
    /\ UNCHANGED <<alive, drained, jittered, eligAnnounced,
                   wakeCount, drainCount, crashCount, partitionCount, jitterCount,
                   advVars, ribVars, locVars, tmrVars>>

HostCrash(h) ==
    /\ crashCount < MAX_CRASHES
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ alive[h]
    /\ \E p \in Pods : localPhase[h][p] \in OwnedPhases
    /\ \E newReach \in {[x \in Hosts |-> IF x = h THEN {} ELSE reachable[x] \ {h}]} :
         /\ alive'        = [alive        EXCEPT ![h] = FALSE]
         /\ reachable'    = newReach
         /\ ClearUnreachableRib(newReach)
         /\ drained'      = [drained      EXCEPT ![h] = FALSE]
         /\ jittered'     = [jittered     EXCEPT ![h] = FALSE]
         /\ advHost'      = [advHost      EXCEPT ![h] = NO_HOST]
         /\ advPod'       = [advPod       EXCEPT ![h] = [p \in Pods |-> NO_POD]]
         /\ advRealVip'   = [advRealVip   EXCEPT ![h] = [p \in Pods |-> FALSE]]
         /\ localPhase'   = [localPhase   EXCEPT ![h] = [p \in Pods |-> PH_STOPPED]]
         /\ vetoKind'     = [vetoKind     EXCEPT ![h] = [p \in Pods |-> VETO_NONE]]
         /\ settling'     = [settling     EXCEPT ![h] = [p \in Pods |-> FALSE]]
         /\ settleTimer'  = [settleTimer  EXCEPT ![h] = [p \in Pods |-> 0]]
         /\ leaseElapsed' = [leaseElapsed EXCEPT ![h] = [p \in Pods |-> 0]]
         /\ fenceTimer'   = [fenceTimer   EXCEPT ![h] = [p \in Pods |-> 0]]
         /\ lastOwner'    = [lastOwner    EXCEPT ![h] = [p \in Pods |-> NO_OWNER]]
         /\ inHold'       = [inHold       EXCEPT ![h] = [p \in Pods |-> FALSE]]
         /\ holdTimer'    = [holdTimer    EXCEPT ![h] = [p \in Pods |-> 0]]
         /\ crashCount'   = crashCount + 1
    /\ UNCHANGED <<isolated, eligAnnounced, wakeCount, drainCount, partitionCount, jitterCount>>

\* HostRecover also serves as dynamic HostJoin when START_HOST3_OFFLINE = TRUE!
HostRecover(h) ==
    /\ ~alive[h]
    /\ ( \/ (START_HOST3_OFFLINE /\ h = MaxInt(Hosts) /\ crashCount = 0 /\ ClusterRibConverged)
         \/ ~FAULTS_AFTER_OWNED
         \/ (ClusterRibConverged /\ BothPodsOwned /\ NoSettlingOrFencingOrHolds) )
    /\ \E livePeers \in {IF h \in isolated THEN {h}
                         ELSE { x \in Hosts : (alive[x] /\ x \notin isolated) \/ x = h }},
          newH      \in {<<HOST_READY, HostMaxMem[h]>>},
          newPd     \in {[p \in Pods |-> <<(h \in InstalledOn[p] /\ eligAnnounced[p]), W_NONE>>]} :
         /\ alive'      = [alive      EXCEPT ![h] = TRUE]
         /\ reachable'  = [x \in Hosts |-> IF x = h THEN livePeers
                                           ELSE IF alive[x] /\ x \in livePeers THEN reachable[x] \cup {h}
                                           ELSE reachable[x]]
         /\ advHost'    = [advHost    EXCEPT ![h] = newH]
         /\ advPod'     = [advPod     EXCEPT ![h] = newPd]
         /\ advRealVip' = [advRealVip EXCEPT ![h] = [p \in Pods |-> FALSE]]
         /\ ribHost'    = [ribHost    EXCEPT ![h] = [s \in Hosts |-> IF s = h THEN newH ELSE NO_HOST]]
         /\ ribPod'     = [ribPod     EXCEPT ![h] = [s \in Hosts |-> IF s = h THEN newPd ELSE [p \in Pods |-> NO_POD]]]
         /\ ribRealVip' = [ribRealVip EXCEPT ![h] = [s \in Hosts |-> [p \in Pods |-> FALSE]]]
         /\ ribAge'     = [ribAge     EXCEPT ![h] = 0]
    /\ UNCHANGED <<isolated, drained, jittered, eligAnnounced,
                   wakeCount, drainCount, crashCount, partitionCount, jitterCount,
                   locVars, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 20: Bounded Relative Time Tick
\* -------------------------------------------------------------------------
FenceOverdue ==
    \E h \in Hosts, p \in Pods :
        alive[h] /\ (
            (localPhase[h][p] \in OwnedPhases /\ ~RawQuorum(h)
             /\ (drained[h] \/ leaseElapsed[h][p] >= StopDeadline))
            \/ (localPhase[h][p] = PH_FENCING /\ fenceTimer[h][p] = 0)
        )

PropOverdue ==
    \E o \in Hosts : ObserverStale(o) /\ ribAge[o] >= PROP_DELAY

Tick ==
    /\ ~FenceOverdue
    /\ ~PropOverdue
    /\ ( (\E h \in Hosts, p \in Pods :
            alive[h] /\ settling[h][p] /\ settleTimer[h][p] < SETTLE_TICKS)
         \/ (\E h \in Hosts, p \in Pods :
            alive[h] /\ localPhase[h][p] \in OwnedPhases /\ ~RawQuorum(h) /\ leaseElapsed[h][p] < StopDeadline)
         \/ (\E h \in Hosts, p \in Pods :
            alive[h] /\ localPhase[h][p] = PH_FENCING /\ fenceTimer[h][p] > 0)
         \/ (\E h \in Hosts, p \in Pods :
            alive[h] /\ inHold[h][p] /\ holdTimer[h][p] < TAKEOVER_HOLD) )
    /\ settleTimer'  = [h \in Hosts |-> [p \in Pods |->
                          IF alive[h] /\ settling[h][p] /\ settleTimer[h][p] < SETTLE_TICKS
                          THEN settleTimer[h][p] + 1 ELSE settleTimer[h][p]]]
    /\ leaseElapsed' = [h \in Hosts |-> [p \in Pods |->
                          IF alive[h] /\ localPhase[h][p] \in OwnedPhases /\ ~RawQuorum(h)
                             /\ leaseElapsed[h][p] < StopDeadline
                          THEN leaseElapsed[h][p] + 1 ELSE leaseElapsed[h][p]]]
    /\ fenceTimer'   = [h \in Hosts |-> [p \in Pods |->
                          IF alive[h] /\ localPhase[h][p] = PH_FENCING /\ fenceTimer[h][p] > 0
                          THEN fenceTimer[h][p] - 1 ELSE fenceTimer[h][p]]]
    /\ holdTimer'    = [h \in Hosts |-> [p \in Pods |->
                          IF alive[h] /\ inHold[h][p] /\ holdTimer[h][p] < TAKEOVER_HOLD
                          THEN holdTimer[h][p] + 1 ELSE holdTimer[h][p]]]
    /\ ribAge'       = [o \in Hosts |->
                          IF ObserverStale(o) /\ ribAge[o] < PROP_DELAY
                          THEN ribAge[o] + 1
                          ELSE IF ~ObserverStale(o) THEN 0 ELSE ribAge[o]]
    /\ UNCHANGED <<physVars, advVars, ribHost, ribPod, ribRealVip, locVars, settling, lastOwner, inHold>>

\* -------------------------------------------------------------------------
\* Action 21: QuiescentDone (healthy converged terminal state; FALSE if any
\*            pod is unowned/deadlocked, or any host is down/drained/jittered)
\* -------------------------------------------------------------------------
StableOwned(p) ==
    \E h \in Hosts :
        /\ alive[h]
        /\ IF IS_LAZY_POD[p]
           THEN localPhase[h][p] \in {PH_OWNED_PAUSED, PH_READY}
           ELSE localPhase[h][p] = PH_READY

QuiescentDone ==
    /\ \A p \in Pods : StableOwned(p)
    /\ \A h \in Hosts : alive[h] /\ ~drained[h] /\ ~jittered[h]
    /\ \A p \in Pods : eligAnnounced[p]
    /\ isolated = {}
    /\ \A x, y \in Hosts : y \in reachable[x]
    /\ ClusterRibConverged
    /\ \A h \in Hosts, p \in Pods :
         /\ ~settling[h][p]
         /\ advPod[h][p][2] # W_VETOED
         /\ vetoKind[h][p] = VETO_NONE
         /\ ~inHold[h][p]
         /\ leaseElapsed[h][p] = 0
         /\ fenceTimer[h][p] = 0
         /\ settleTimer[h][p] = 0
         /\ holdTimer[h][p] = 0
    /\ UNCHANGED vars

\* -------------------------------------------------------------------------
\* Next-State Relation, Fairness & Spec
\* -------------------------------------------------------------------------
Next ==
    \/ \E h \in Hosts :
         \/ ReconcileHost(h)
         \/ ReconcileStartFence(h)
         \/ BgpSyncObserver(h)
         \/ BgpSyncHostOnly(h)
         \/ DrainNode(h)
         \/ UndrainNode(h)
         \/ CapacityJitter(h)
         \/ CapacityRestore(h)
         \/ PartitionIsolate(h)
         \/ HostCrash(h)
         \/ HostRecover(h)
         \/ \E p \in Pods :
              \/ LocalSocketWake(h, p)
              \/ LocalWakeStarted(h, p)
              \/ LocalPodReady(h, p)
              \/ LocalIdlePause(h, p)
              \/ FinishFence(h, p)
              \/ EvictPod(h, p)
    \/ \E p \in Pods : AnnounceEligible(p)
    \/ HealNetwork
    \/ Tick
    \/ QuiescentDone

Fairness == WF_vars(Next)

Spec == Init /\ [][Next]_vars /\ Fairness

\* -------------------------------------------------------------------------
\* Safety Invariants
\* -------------------------------------------------------------------------
TypeOK ==
    /\ alive \in [Hosts -> BOOLEAN]
    /\ reachable \in [Hosts -> SUBSET Hosts]
    /\ isolated \subseteq Hosts
    /\ drained \in [Hosts -> BOOLEAN]
    /\ jittered \in [Hosts -> BOOLEAN]
    /\ eligAnnounced \in [Pods -> BOOLEAN]
    /\ wakeCount \in 0..MAX_WAKES
    /\ drainCount \in 0..MAX_DRAINS
    /\ crashCount \in 0..MAX_CRASHES
    /\ partitionCount \in 0..MAX_PARTITIONS
    /\ jitterCount \in 0..MAX_JITTER
    /\ DOMAIN advHost = Hosts
    /\ \A h \in Hosts : advHost[h] \in HostDomain
    /\ DOMAIN advPod = Hosts
    /\ \A h \in Hosts : DOMAIN advPod[h] = Pods /\ \A p \in Pods : advPod[h][p] \in PodDomain
    /\ DOMAIN advRealVip = Hosts
    /\ \A h \in Hosts : DOMAIN advRealVip[h] = Pods /\ \A p \in Pods : advRealVip[h][p] \in BOOLEAN
    /\ ribAge \in [Hosts -> 0..PROP_DELAY]
    /\ DOMAIN localPhase = Hosts
    /\ \A h \in Hosts : DOMAIN localPhase[h] = Pods /\ \A p \in Pods : localPhase[h][p] \in AllLocalPhases
    /\ DOMAIN vetoKind = Hosts
    /\ \A h \in Hosts : DOMAIN vetoKind[h] = Pods /\ \A p \in Pods : vetoKind[h][p] \in VetoKinds
    /\ DOMAIN settling = Hosts
    /\ \A h \in Hosts : DOMAIN settling[h] = Pods /\ \A p \in Pods : settling[h][p] \in BOOLEAN
    /\ DOMAIN settleTimer = Hosts
    /\ \A h \in Hosts : DOMAIN settleTimer[h] = Pods /\ \A p \in Pods : settleTimer[h][p] \in 0..SETTLE_TICKS
    /\ DOMAIN leaseElapsed = Hosts
    /\ \A h \in Hosts : DOMAIN leaseElapsed[h] = Pods /\ \A p \in Pods : leaseElapsed[h][p] \in 0..StopDeadline
    /\ DOMAIN fenceTimer = Hosts
    /\ \A h \in Hosts : DOMAIN fenceTimer[h] = Pods /\ \A p \in Pods : fenceTimer[h][p] \in 0..FENCE_TICKS
    /\ DOMAIN lastOwner = Hosts
    /\ \A h \in Hosts : DOMAIN lastOwner[h] = Pods /\ \A p \in Pods : lastOwner[h][p] \in ({0} \cup Hosts)
    /\ DOMAIN inHold = Hosts
    /\ \A h \in Hosts : DOMAIN inHold[h] = Pods /\ \A p \in Pods : inHold[h][p] \in BOOLEAN
    /\ DOMAIN holdTimer = Hosts
    /\ \A h \in Hosts : DOMAIN holdTimer[h] = Pods /\ \A p \in Pods : holdTimer[h][p] \in 0..TAKEOVER_HOLD

\* At most one host owns pod p (in any of the 4 OWNED sub-states or while fencing)
AtMostOneOwnerPerPod ==
    \A p \in Pods, h1, h2 \in Hosts :
        (localPhase[h1][p] # PH_STOPPED /\ localPhase[h2][p] # PH_STOPPED)
        => h1 = h2

\* At most one host runs an active container process for pod p
AtMostOneRunningContainerPerPod ==
    \A p \in Pods, h1, h2 \in Hosts :
        (localPhase[h1][p] \in ActiveContainerPhases /\ localPhase[h2][p] \in ActiveContainerPhases)
        => h1 = h2

\* Two conflicting pods are NEVER simultaneously owned (or fencing) on the same host
ConflictsRespected ==
    \A h \in Hosts, p1, p2 \in Pods :
        (p2 \in PodConflicts[p1] /\ localPhase[h][p1] # PH_STOPPED)
        => localPhase[h][p2] = PH_STOPPED

\* Two conflicting pods are NEVER simultaneously silently settling or owned on the same host
\* (enforced purely locally by priority-ordered sequential Pass-2 place() deduction!)
IsSettlingOrOwned(h, p) ==
    settling[h][p] \/ localPhase[h][p] # PH_STOPPED

NoConflictingSettlesOnSameHost ==
    \A h \in Hosts, p1, p2 \in Pods :
        (p2 \in PodConflicts[p1] /\ IsSettlingOrOwned(h, p1))
        => ~IsSettlingOrOwned(h, p2)

\* Sum of PodMem / PodCpu of owned (and fencing) pods never exceeds HostMaxMem / HostMaxCpu
CapacityRespected ==
    \A h \in Hosts :
        LET ownedPods == { p \in Pods : localPhase[h][p] # PH_STOPPED }
        IN /\ SumOver(ownedPods, PodMem) <= HostMaxMem[h]
           /\ SumOver(ownedPods, PodCpu) <= HostMaxCpu[h]

\* Pod is only owned on an eligible, undrained host
EligibilityRespected ==
    \A h \in Hosts, p \in Pods :
        localPhase[h][p] # PH_STOPPED
        => (h \in InstalledOn[p] /\ ~drained[h])

\* -------------------------------------------------------------------------
\* Action & Temporal Properties
\* -------------------------------------------------------------------------

\* Promotion guard: at promotion, total RAM/CPU of owned pods respects current advertised headroom
PromoteRespectsCapacity ==
    [][ \A h \in Hosts, p \in Pods :
          (localPhase[h][p] = PH_STOPPED /\ localPhase'[h][p] # PH_STOPPED)
          => LET nowOwned == { k \in Pods : localPhase'[h][k] # PH_STOPPED }
             IN /\ SumOver(nowOwned, PodMem) <= advHost[h][2]
                /\ SumOver(nowOwned, PodCpu) <= HostMaxCpu[h]
      ]_vars

\* Existing owned pods (any of the 4 sub-states) are NEVER involuntarily evicted by host join/rejoin
NoPreemptionOnRejoin ==
    [][ \A h \in Hosts, p \in Pods :
          (localPhase[h][p] \in OwnedPhases /\ localPhase'[h][p] \notin OwnedPhases)
          => ~(alive[h] /\ alive'[h] /\ ~drained[h] /\ ~drained'[h]
               /\ vetoKind[h][p] = VETO_NONE /\ vetoKind'[h][p] = VETO_NONE
               /\ RawQuorum(h) /\ (RawQuorum(h))')
      ]_vars

\* Existing owned pods (any of the 4 sub-states) are NEVER involuntarily evicted by capacity jitter
NoPreemptionOnJitter ==
    [][ \A h \in Hosts, p \in Pods :
          (localPhase[h][p] \in OwnedPhases /\ localPhase'[h][p] \notin OwnedPhases
           /\ (jittered[h] \/ jittered'[h]))
          => ~(alive[h] /\ alive'[h] /\ ~drained[h] /\ ~drained'[h]
               /\ vetoKind[h][p] = VETO_NONE /\ vetoKind'[h][p] = VETO_NONE
               /\ RawQuorum(h) /\ (RawQuorum(h))')
      ]_vars

\* Liveness: once faults/drains settle and quorum holds, both pods remain OWNED
EventuallyBothPodsOwned ==
    \A p \in Pods : <>[](\E h \in Hosts : alive[h] /\ localPhase[h][p] \in OwnedPhases)

=============================================================================
