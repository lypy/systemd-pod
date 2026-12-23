------------------------- MODULE PodMeshV04MultiPod -------------------------
(***************************************************************************)
(* systemd-pod v0.4.2 Multi-Pod Causal BGP Placement, Conflicts=           *)
(* Anti-Affinity, Capacity Guard, Spoke Release & Fencing Specification    *)
(*                                                                         *)
(* Dedicated multi-pod companion module to PodMeshV04Hybrid.tla.           *)
(* Self-contained (EXTENDS Integers, FiniteSets), embedding the exact      *)
(* HostState.__lt__ (HostBetter / BestHost) comparator from                *)
(* PodMeshCommon.tla so both `./run-tlc.sh --dir v04 --all` and standalone *)
(* TLC runs inside tla/v04/ work out-of-the-box.                           *)
(*                                                                         *)
(* Models 2 pods (Pods = 1..NumPods, strict priority order 1 < 2 matching  *)
(* build_pod_bundles' (-weight, bundle_id) sort) across 3 root anchors or  *)
(* 3 root anchors + 1 non-anchor spoke, with:                              *)
(*   - Compact 4-phase local container lifecycle:                          *)
(*       {PH_STOPPED, PH_STARTING, PH_RUNNING, PH_FENCING}                 *)
(*     preserving the in-flight OWNED_RUNNING echo window and self-fencing.*)
(*   - Atomic ReconcileNode(n) folding Pass 0 lease refresh, Pass 1        *)
(*     active-owner + local non-stopped reservation, Pass 1.5              *)
(*     AnchorDoAdoptActiveOwner/AnchorDoRestore/AnchorDoClear, and Pass 2  *)
(*     over p = 1..NumPods in strict priority order (matching              *)
(*     compute_reconcile_plan 1-to-1).                                     *)
(*   - Clean ablation toggles proving each v0.4.2 fix and safety boundary: *)
(*       FIX_PREVENTIVE_RESERVE      Pass-2 tentative reservation for      *)
(*                                   in-flight claims/grants               *)
(*       FIX_REACTIVE_RELEASE        grantee-side 0 ms RELEASED(rel_ep)    *)
(*                                   when locally_stopped /\ ~self_can_host*)
(*       FIX_PROMOTE_CAPACITY_GUARD  PromotePod enforces remMem/remCpu     *)
(*       UNSAFE_ANCHOR_ZERO_MS_REVOKE Trap A negative boundary: 0 ms       *)
(*                                   anchor revocation on forbidden/cap    *)
(*       ALLOW_CAPACITY_JITTER       static-pod HOST_CAPACITY drop/restore *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Nodes,                        \* Ordered integer host IDs, e.g. {1,2,3} or {1,2,3,4}
    Anchors,                      \* Root anchor triad T_0 \subseteq Nodes (Cardinality = 3)
    NumPods,                      \* Number of bundles (Pods == 1..NumPods, priority 1 < 2)
    PodMem,                       \* [Pods -> Nat]
    PodCpu,                       \* [Pods -> Nat]
    PodConflicts,                 \* [Pods -> SUBSET Pods] (symmetric, irreflexive)
    InstalledOn,                  \* [Pods -> SUBSET Nodes]
    HostMaxMem,                   \* [Nodes -> Nat]
    HostMaxCpu,                   \* [Nodes -> Nat]
    HostJitterMem,                \* [Nodes -> Nat] reduced HOST_CAPACITY memory during jitter

    DETECT_LAG,                   \* Scaled detection/propagation lag ticks (>= 0)
    LEASE_TIME,                   \* Owner quorum lease ticks (>= 1)
    FENCE_TIME,                   \* Owner self-fence SIGKILL ticks (>= 1)
    TAKEOVER_HOLD,                \* Anchor hold-down ticks (> DETECT_LAG + LEASE_TIME + FENCE_TIME)
    BOOT_COOLDOWN,                \* Per-boot stateless anchor cooldown ticks (default = TAKEOVER_HOLD)

    MAX_EPOCH,                    \* Monotonic epoch bound for finite model checking
    MAX_DRAINS,                   \* Fault budget: voluntary node drains
    MAX_CRASHES,                  \* Fault budget: stateless host crashes/reboots
    MAX_PARTITIONS,               \* Fault budget: symmetric host isolations
    MAX_JITTER,                   \* Fault budget: static-pod capacity jitter injections
    MAX_TOTAL_FAULTS,             \* Combined budget: drains + crashes + partitions + jitter

    ASYNC_BOOT,                   \* TRUE: pod 1 ELIGIBLE arrives after pod 2 (cross-pod async race)
    FAULTS_AFTER_OWNED,           \* TRUE: inject faults after both pods converged (FALSE: any time)
    ALLOW_CAPACITY_JITTER,        \* TRUE: enable CapacityJitter / CapacityRestore / BgpSyncHost
    SYNC_WAVE_BOOT,               \* TRUE: wave-sync BGP during unfaulted 4-node boot; async post-fault

    \* Ablation toggles (v0.4.2 production = TRUE, TRUE, TRUE, FALSE)
    FIX_PREVENTIVE_RESERVE,
    FIX_REACTIVE_RELEASE,
    FIX_PROMOTE_CAPACITY_GUARD,
    UNSAFE_ANCHOR_ZERO_MS_REVOKE

Pods == 1..NumPods

ASSUME /\ Anchors \subseteq Nodes
       /\ Cardinality(Anchors) = 3
       /\ NumPods >= 1
       /\ DETECT_LAG >= 0
       /\ LEASE_TIME >= 1
       /\ FENCE_TIME >= 1
       /\ TAKEOVER_HOLD >= 1
       /\ BOOT_COOLDOWN >= 0
       /\ MAX_EPOCH >= 2
       /\ MAX_DRAINS >= 0
       /\ MAX_CRASHES >= 0
       /\ MAX_PARTITIONS >= 0
       /\ MAX_JITTER >= 0
       /\ MAX_TOTAL_FAULTS >= 0
       /\ ASYNC_BOOT \in BOOLEAN
       /\ FAULTS_AFTER_OWNED \in BOOLEAN
       /\ ALLOW_CAPACITY_JITTER \in BOOLEAN
       /\ SYNC_WAVE_BOOT \in BOOLEAN
       /\ FIX_PREVENTIVE_RESERVE \in BOOLEAN
       /\ FIX_REACTIVE_RELEASE \in BOOLEAN
       /\ FIX_PROMOTE_CAPACITY_GUARD \in BOOLEAN
       /\ UNSAFE_ANCHOR_ZERO_MS_REVOKE \in BOOLEAN

StopDeadline == DETECT_LAG + LEASE_TIME

\* -------------------------------------------------------------------------
\* Reusable scenario profiles for .cfg constant overrides (`<-`)
\* -------------------------------------------------------------------------

\* Profile 1: 3 anchors (host 3 = hs-02 highest headroom), Conflicts= pair (nat64-0, nat64-1)
Prof_Conflicts_PodMem        == [p \in Pods |-> 1]
Prof_Conflicts_PodCpu        == [p \in Pods |-> 1]
Prof_Conflicts_PodConflicts  == [p \in Pods |-> IF p = 1 THEN {2} ELSE {1}]
Prof_Conflicts_InstalledOn   == [p \in Pods |-> Nodes]
Prof_Conflicts_HostMaxMem    == [n \in Nodes |-> IF n = 3 THEN 4 ELSE 3]
Prof_Conflicts_HostMaxCpu    == [n \in Nodes |-> 4]
Prof_Conflicts_HostJitterMem == [n \in Nodes |-> IF n = 3 THEN 4 ELSE 3]

\* Profile 2: 4 nodes (anchors {1,2,3} + spoke 4 = hs-04 highest headroom), no Conflicts=,
\* tight memory (PodMem = 3 each; spoke 4 maxMem = 4 fits 1 pod, NOT 2; anchors maxMem = 3
\* fit 1 pod each; static-pod jitter drops spoke 4 to 2 < 3 without killing a running pod)
Prof_CapSpoke_PodMem         == [p \in Pods |-> 3]
Prof_CapSpoke_PodCpu         == [p \in Pods |-> 1]
Prof_CapSpoke_PodConflicts   == [p \in Pods |-> {}]
Prof_CapSpoke_InstalledOn    == [p \in Pods |-> {1, 2, 4}]
Prof_CapSpoke_HostMaxMem     == [n \in Nodes |-> IF n = 4 THEN 4 ELSE 3]
Prof_CapSpoke_HostMaxCpu     == [n \in Nodes |-> IF n = 2 THEN 3 ELSE 4]
Prof_CapSpoke_HostJitterMem  == [n \in Nodes |-> IF n = 4 THEN 2 ELSE 3]

\* Profile 3: 3 anchors (host 3 highest headroom), Conflicts= + tight capacity (3+3 > 4),
\* plus optional jitter on host 3 (4 -> 2) for FaultFencing and Trap A zero-ms revoke proofs
Prof_Tight3_PodMem           == [p \in Pods |-> 3]
Prof_Tight3_PodCpu           == [p \in Pods |-> 1]
Prof_Tight3_PodConflicts     == [p \in Pods |-> IF p = 1 THEN {2} ELSE {1}]
Prof_Tight3_NoConflicts      == [p \in Pods |-> {}]
Prof_Tight3_InstalledOn      == [p \in Pods |-> Nodes]
Prof_Tight3_HostMaxMem       == [n \in Nodes |-> IF n = 3 THEN 4 ELSE 3]
Prof_Tight3_HostMaxCpu       == [n \in Nodes |-> 4]
Prof_Tight3_HostJitterMem    == [n \in Nodes |-> IF n = 3 THEN 2 ELSE 3]

\* -------------------------------------------------------------------------
\* Pure helpers (exact PodMeshCommon.tla HostBetter / BestHost / SumOver)
\* -------------------------------------------------------------------------
Max(a, b) == IF a >= b THEN a ELSE b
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

BestHost(Cands, remMem, remCpu, maxMem, maxCpu) ==
    CHOOSE h \in Cands :
        \A o \in Cands \ {h} :
            HostBetter(h, remMem[h], remCpu[h], maxMem[h], maxCpu[h],
                       o, remMem[o], remCpu[o], maxMem[o], maxCpu[o])

\* -------------------------------------------------------------------------
\* Encodings (compact flat tuples for fast TLC state hashing)
\* -------------------------------------------------------------------------
HOST_NONE    == "NONE"
HOST_READY   == "READY"
HOST_STOPPED == "STOPPED"
HostStates   == {HOST_NONE, HOST_READY, HOST_STOPPED}

W_NONE       == "NONE"
W_RUNNING    == "OWNED_RUNNING"
OwnStates    == {W_NONE, W_RUNNING}

PH_STOPPED   == "STOPPED"
PH_STARTING  == "STARTING"
PH_RUNNING   == "RUNNING"
PH_FENCING   == "FENCING"
MultiPodPhases == {PH_STOPPED, PH_STARTING, PH_RUNNING, PH_FENCING}
RunningPhases  == {PH_STARTING, PH_RUNNING, PH_FENCING}

NO_OWNER     == 0
Epochs       == 0..MAX_EPOCH
MemValues    == {0} \cup {HostMaxMem[n] : n \in Nodes} \cup {HostJitterMem[n] : n \in Nodes}

\* Packed wire tuples:
\*   Host: <<hostState, advMaxMem>>
\*   Pod:  <<elig, claimEp, ownState, ownEp, relEp>>
\*   Grt:  <<grantedSlot, grantEpoch, splitVoidEpoch>>
NO_HOST      == <<HOST_NONE, 0>>
NO_POD       == <<FALSE, 0, W_NONE, 0, 0>>
NO_GRT       == <<0, 0, 0>>
NO_MEM       == <<0, 0>>

HostDomain   == HostStates \X MemValues
PodDomain    == BOOLEAN \X Epochs \X OwnStates \X Epochs \X Epochs
GrtDomain    == ({0} \cup Nodes) \X Epochs \X Epochs
MemDomain    == ({0} \cup Nodes) \X Epochs

\* -------------------------------------------------------------------------
\* State Variables
\* -------------------------------------------------------------------------
VARIABLES
    alive,             \* [Nodes -> BOOLEAN]
    reachable,         \* [Nodes -> SUBSET Nodes]
    isolated,          \* SUBSET Nodes
    drained,           \* [Nodes -> BOOLEAN]
    jittered,          \* [Nodes -> BOOLEAN]
    drainCount,        \* 0..MAX_DRAINS
    crashCount,        \* 0..MAX_CRASHES
    partitionCount,    \* 0..MAX_PARTITIONS
    jitterCount,       \* 0..MAX_JITTER

    advHost,           \* [Nodes -> HostDomain]
    advPod,            \* [Nodes -> [Pods -> PodDomain]]
    advGrt,            \* [Anchors -> [Pods -> GrtDomain]]

    memGrant,          \* [Anchors -> [Pods -> MemDomain]]
    memSplit,          \* [Anchors -> [Pods -> Epochs]]
    bootGrantHistory,  \* [Anchors -> [Pods -> [1..MAX_EPOCH -> ({0} \cup Nodes)]]]
    bootGen,           \* [Anchors -> 0..MAX_CRASHES]
    eorSynced,         \* [Anchors -> BOOLEAN]

    ribHost,           \* [Nodes -> [Nodes -> HostDomain]]
    ribPod,            \* [Nodes -> [Nodes -> [Pods -> PodDomain]]]
    ribGrt,            \* [Nodes -> [Anchors -> [Pods -> GrtDomain]]]

    localPhase,        \* [Nodes -> [Pods -> MultiPodPhases]]
    localEpoch,        \* [Nodes -> [Pods -> Epochs]]
    myClaimEpoch,      \* [Nodes -> [Pods -> Epochs]]

    leaseElapsed,      \* [Nodes -> [Pods -> 0..StopDeadline]]
    fenceTimer,        \* [Nodes -> [Pods -> 0..FENCE_TIME]]
    inHold,            \* [Anchors -> [Pods -> BOOLEAN]]
    holdElapsed,       \* [Anchors -> [Pods -> 0..TAKEOVER_HOLD]]
    bootCooldown       \* [Anchors -> 0..BOOT_COOLDOWN]

physVars == <<alive, reachable, isolated, drained, jittered,
              drainCount, crashCount, partitionCount, jitterCount>>
advVars  == <<advHost, advPod, advGrt>>
memVars  == <<memGrant, memSplit, bootGrantHistory, bootGen, eorSynced>>
ribVars  == <<ribHost, ribPod, ribGrt>>
locVars  == <<localPhase, localEpoch, myClaimEpoch>>
tmrVars  == <<leaseElapsed, fenceTimer, inHold, holdElapsed, bootCooldown>>
vars     == <<physVars, advVars, memVars, ribVars, locVars, tmrVars>>

TotalFaults == drainCount + crashCount + partitionCount + jitterCount

\* -------------------------------------------------------------------------
\* View Helpers (fast shallow folds, zero redundant re-evaluation)
\* -------------------------------------------------------------------------
AnchorVotingReady(a) ==
    a \in Anchors /\ alive[a] /\ eorSynced[a] /\ bootCooldown[a] = 0

LiveAnchors(o) ==
    { a \in Anchors : ribHost[o][a][1] # HOST_NONE }

RawQuorum(o) ==
    ribHost[o][o][1] # HOST_NONE /\ 2 * Cardinality(LiveAnchors(o)) > 3

HasExactGrantMajority(o, p, h, e) ==
    e > 0 /\ 2 * Cardinality({ a \in Anchors :
        ribHost[o][a][1] # HOST_NONE
        /\ ribGrt[o][a][p][1] = h
        /\ ribGrt[o][a][p][2] = e }) > 3

HasExactGrantMajorityP(o, p, h, e, selfGrtP) ==
    e > 0 /\ 2 * Cardinality({ a \in Anchors :
        ribHost[o][a][1] # HOST_NONE
        /\ IF a = o /\ o \in Anchors
           THEN selfGrtP[1] = h /\ selfGrtP[2] = e
           ELSE ribGrt[o][a][p][1] = h /\ ribGrt[o][a][p][2] = e }) > 3

HasGrantMajorityGe(o, p, h, e) ==
    e > 0 /\ 2 * Cardinality({ a \in Anchors :
        ribHost[o][a][1] # HOST_NONE
        /\ ribGrt[o][a][p][1] = h
        /\ ribGrt[o][a][p][2] >= e }) > 3

LeaseQuorum(n, p) ==
    /\ RawQuorum(n)
    /\ (localPhase[n][p] \in {PH_STOPPED, PH_FENCING}
        \/ HasGrantMajorityGe(n, p, n, localEpoch[n][p]))

OwnedSrcs(o, p) ==
    { h \in Nodes :
        /\ ribHost[o][h][1] # HOST_NONE
        /\ ribPod[o][h][p][3] = W_RUNNING
        /\ ribPod[o][h][p][4] > 0
        /\ ribPod[o][h][p][5] < ribPod[o][h][p][4] }

AnchorSeesActiveOwner(a, p, gEpoch) ==
    \E h \in Nodes :
        /\ ribHost[a][h][1] # HOST_NONE
        /\ ribPod[a][h][p][3] = W_RUNNING
        /\ ribPod[a][h][p][4] >= gEpoch
        /\ ribPod[a][h][p][4] > 0
        /\ ribPod[a][h][p][5] < ribPod[a][h][p][4]

RECURSIVE MaxSplitIn(_, _, _)
MaxSplitIn(o, p, S) ==
    IF S = {} THEN 0
    ELSE LET a == CHOOSE x \in S : TRUE
         IN Max(ribGrt[o][a][p][3], MaxSplitIn(o, p, S \ {a}))

MaxSplitVoidSeen(o, p) ==
    Max(MaxSplitIn(o, p, Anchors), IF o \in Anchors THEN memSplit[o][p] ELSE 0)

RECURSIVE MaxPodEpIn(_, _, _)
MaxPodEpIn(o, p, S) ==
    IF S = {} THEN 0
    ELSE LET h == CHOOSE x \in S : TRUE
             rp == ribPod[o][h][p]
             m == Max(rp[2], Max(rp[4], rp[5]))
         IN Max(m, MaxPodEpIn(o, p, S \ {h}))

RECURSIVE MaxGrtEpIn(_, _, _)
MaxGrtEpIn(o, p, S) ==
    IF S = {} THEN 0
    ELSE LET a == CHOOSE x \in S : TRUE
             rg == ribGrt[o][a][p]
         IN Max(Max(rg[2], rg[3]), MaxGrtEpIn(o, p, S \ {a}))

MaxEpochSeen(o, p) ==
    Max(Max(MaxPodEpIn(o, p, Nodes), MaxGrtEpIn(o, p, Anchors)),
        Max(Max(advPod[o][p][5], Max(localEpoch[o][p], myClaimEpoch[o][p])),
            IF o \in Anchors THEN Max(memGrant[o][p][2], memSplit[o][p]) ELSE 0))

ThreeWaySplitObserved(a, p, e) ==
    /\ e > 0
    /\ \A x \in Anchors :
         ribHost[a][x][1] # HOST_NONE /\ ribGrt[a][x][p][2] = e /\ ribGrt[a][x][p][1] > 0
    /\ \A x, y \in Anchors : x # y => ribGrt[a][x][p][1] # ribGrt[a][y][p][1]

TwoWaySplitObserved(a, p, gSlot, gEpoch, spl3) ==
    /\ gSlot > 0 /\ gEpoch > 0
    /\ ~spl3
    /\ \E b \in Anchors \ {a} :
         ribHost[a][b][1] # HOST_NONE
         /\ ribGrt[a][b][p][2] = gEpoch
         /\ ribGrt[a][b][p][1] > 0
         /\ ribGrt[a][b][p][1] # gSlot

AllSplitSlotsReleased(a, p, gSlot, gEpoch) ==
    /\ ribPod[a][gSlot][p][5] >= gEpoch
    /\ \A b \in Anchors \ {a} :
         (ribHost[a][b][1] # HOST_NONE /\ ribGrt[a][b][p][2] = gEpoch /\ ribGrt[a][b][p][1] > 0)
         => ribPod[a][ribGrt[a][b][p][1]][p][5] >= gEpoch

ClusterRibConverged ==
    /\ \A o, s \in Nodes : (alive[o] /\ s \in reachable[o]) =>
         (ribHost[o][s] = advHost[s] /\ ribPod[o][s] = advPod[s])
    /\ \A o \in Nodes, a \in Anchors : (alive[o] /\ a \in reachable[o]) =>
         \A p \in Pods :
           ribGrt[o][a][p][1] = advGrt[a][p][1]
           /\ ribGrt[o][a][p][2] = advGrt[a][p][2]
           /\ ribGrt[o][a][p][3] >= advGrt[a][p][3]

BothPodsRunning ==
    \A p \in Pods : \E n \in Nodes : alive[n] /\ localPhase[n][p] = PH_RUNNING

SteadyStateGrants ==
    /\ \A n \in Nodes, p \in Pods : myClaimEpoch[n][p] = 0
    /\ \A a \in Anchors, p \in Pods :
         alive[a] => \E w \in Nodes :
           alive[w] /\ localPhase[w][p] = PH_RUNNING /\ memGrant[a][p] = <<w, localEpoch[w][p]>>

FaultAllowed ==
    ~FAULTS_AFTER_OWNED \/ (
        ClusterRibConverged
        /\ BothPodsRunning
        /\ SteadyStateGrants
        /\ \A a \in Anchors : alive[a] => (bootCooldown[a] = 0 /\ eorSynced[a] /\ \A p \in Pods : ~inHold[a][p])
        /\ \A n \in Nodes, p \in Pods : alive[n] => (localPhase[n][p] # PH_FENCING /\ leaseElapsed[n][p] = 0)
    )

\* -------------------------------------------------------------------------
\* Pass 1 Helpers (Active owners + local non-stopped echo/fencing reservation)
\* -------------------------------------------------------------------------
Pass1Owner(n, p) ==
    LET ow == OwnedSrcs(n, p)
    IN IF ow # {} THEN MinInt(ow)
       ELSE IF localPhase[n][p] # PH_STOPPED THEN n
       ELSE NO_OWNER

InitRemMem(n, bOwn0) ==
    [h \in Nodes |->
        IF ribHost[n][h][1] = HOST_READY
        THEN ribHost[n][h][2] - SumOver({ p \in Pods : bOwn0[p] = h }, PodMem)
        ELSE 0]

InitRemCpu(n, bOwn0) ==
    [h \in Nodes |->
        IF ribHost[n][h][1] = HOST_READY
        THEN HostMaxCpu[h] - SumOver({ p \in Pods : bOwn0[p] = h }, PodCpu)
        ELSE 0]

ObsMaxMem(n) ==
    [h \in Nodes |-> ribHost[n][h][2]]

\* -------------------------------------------------------------------------
\* Atomic Pass 1.5 + Pass 2 Sequential Fold over p = 1..NumPods
\* Strictly call-by-value continuation helpers (zero exponential LET DAGs!).
\* Matches pod-mesh-ctl compute_reconcile_plan 1-to-1.
\* -------------------------------------------------------------------------
RECURSIVE Pass2Fold(_, _, _, _, _, _, _, _, _, _, _, _, _, _, _)

\* Preventive Pass-2 tentative reservation helper (v0.4.2 Fix #2)
PrevLiveGrantPick(n, p, curAGrtP, liveGrtAnc) ==
    IF liveGrtAnc = {} THEN NO_OWNER
    ELSE LET hiEp == MaxInt({ (IF a = n /\ n \in Anchors THEN curAGrtP ELSE ribGrt[n][a][p])[2] : a \in liveGrtAnc })
         IN MinInt({ (IF a = n /\ n \in Anchors THEN curAGrtP ELSE ribGrt[n][a][p])[1] :
                     a \in { x \in liveGrtAnc :
                             (IF x = n /\ n \in Anchors THEN curAGrtP ELSE ribGrt[n][x][p])[2] = hiEp } })

PreventiveReserveHost(n, p, curBOwner, justRel, curClaimEp, curMGrantP, curAGrtP, curAPodP, curMaxSpl, validCl) ==
    IF ~FIX_PREVENTIVE_RESERVE \/ curBOwner[p] # NO_OWNER \/ justRel
    THEN NO_OWNER
    ELSE IF curClaimEp > 0 /\ ribHost[n][n][1] = HOST_READY
         THEN n
         ELSE IF AnchorVotingReady(n) /\ curMGrantP[2] > 0
                 /\ ribHost[n][curMGrantP[1]][1] = HOST_READY
                 /\ (IF curMGrantP[1] = n THEN curAPodP[5] ELSE ribPod[n][curMGrantP[1]][p][5]) < curMGrantP[2]
                 /\ curMaxSpl < curMGrantP[2]
              THEN curMGrantP[1]
              ELSE LET liveGrtAnc ==
                           { a \in Anchors :
                               ribHost[n][a][1] # HOST_NONE
                               /\ LET g == IF a = n /\ n \in Anchors THEN curAGrtP ELSE ribGrt[n][a][p]
                                  IN g[1] > 0 /\ g[2] > 0
                                     /\ ribHost[n][g[1]][1] = HOST_READY
                                     /\ (IF g[1] = n THEN curAPodP[5] ELSE ribPod[n][g[1]][p][5]) < g[2]
                                     /\ curMaxSpl < g[2] }
                   IN IF liveGrtAnc # {} THEN PrevLiveGrantPick(n, p, curAGrtP, liveGrtAnc)
                      ELSE IF validCl # {} THEN MinInt(validCl)
                      ELSE NO_OWNER

Pass2EndPodApply(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                 lPhase, lEpoch, mClaim, holdF, holdE, rHost) ==
    Pass2Fold(
      n, p + 1,
      IF rHost # NO_OWNER THEN [remMem EXCEPT ![rHost] = @ - PodMem[p]] ELSE remMem,
      IF rHost # NO_OWNER THEN [remCpu EXCEPT ![rHost] = @ - PodCpu[p]] ELSE remCpu,
      IF rHost # NO_OWNER THEN [bOwner EXCEPT ![p] = rHost] ELSE bOwner,
      aPod, aGrt, mGrant, mSplit, bHist, lPhase, lEpoch, mClaim, holdF, holdE)

Pass2EndPod(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
            lPhase, lEpoch, mClaim, holdF, holdE, justRel, maxSpl, validCl) ==
    Pass2EndPodApply(
      n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
      lPhase, lEpoch, mClaim, holdF, holdE,
      PreventiveReserveHost(n, p, bOwner, justRel, mClaim[p], mGrant[p], aGrt[p], aPod[p], maxSpl, validCl))

\* Grantee claim / promote / reactive release continuations (call-by-value!)
Pass2PromoteApply(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                  lPhase, lEpoch, mClaim, holdF, holdE, maxSpl, validCl, winEp, dedSelf) ==
    Pass2EndPod(
      n, p,
      IF dedSelf THEN [remMem EXCEPT ![n] = @ - PodMem[p]] ELSE remMem,
      IF dedSelf THEN [remCpu EXCEPT ![n] = @ - PodCpu[p]] ELSE remCpu,
      IF bOwner[p] = NO_OWNER THEN [bOwner EXCEPT ![p] = n] ELSE bOwner,
      [aPod   EXCEPT ![p] = <<@[1], 0, W_RUNNING, winEp, @[5]>>],
      aGrt, mGrant, mSplit, bHist,
      [lPhase EXCEPT ![p] = PH_STARTING],
      [lEpoch EXCEPT ![p] = winEp],
      [mClaim EXCEPT ![p] = 0],
      holdF, holdE, FALSE, maxSpl, validCl)

Pass2SpokeClaimApply(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                     lPhase, lEpoch, mClaim, holdF, holdE, maxSpl, validCl,
                     w, newEp, doClaim, doSelfG, newSv) ==
    Pass2EndPod(
      n, p,
      [remMem EXCEPT ![w] = @ - PodMem[p]],
      [remCpu EXCEPT ![w] = @ - PodCpu[p]],
      [bOwner EXCEPT ![p] = w],
      IF doClaim THEN [aPod EXCEPT ![p] = <<@[1], newEp, @[3], @[4], @[5]>>] ELSE aPod,
      IF doSelfG THEN [aGrt EXCEPT ![p] = <<n, newEp, newSv>>] ELSE aGrt,
      IF doSelfG THEN [mGrant EXCEPT ![p] = <<n, newEp>>] ELSE mGrant,
      IF doSelfG THEN [mSplit EXCEPT ![p] = newSv] ELSE mSplit,
      IF doSelfG THEN [bHist EXCEPT ![p][newEp] = n] ELSE bHist,
      lPhase, lEpoch,
      IF doClaim THEN [mClaim EXCEPT ![p] = newEp] ELSE mClaim,
      IF doSelfG THEN [holdF EXCEPT ![p] = FALSE] ELSE holdF,
      IF doSelfG THEN [holdE EXCEPT ![p] = 0] ELSE holdE,
      FALSE, maxSpl, validCl)

Pass2GranteeClaiming(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                     lPhase, lEpoch, mClaim, holdF, holdE,
                     allowed, validCl, myRelEp, myClaimEp, maxSpl,
                     selfCanHost, ownPgEp, aGrtP, promoEps) ==
    IF promoEps # {} /\ ~drained[n] /\ n \in allowed
       /\ (~FIX_PROMOTE_CAPACITY_GUARD \/ selfCanHost)
    THEN
        Pass2PromoteApply(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                          lPhase, lEpoch, mClaim, holdF, holdE, maxSpl, validCl,
                          MaxInt(promoEps), (bOwner[p] = NO_OWNER /\ ribHost[n][n][1] = HOST_READY))
    ELSE IF lPhase[p] = PH_STOPPED THEN
        IF FIX_REACTIVE_RELEASE /\ ~selfCanHost THEN
            LET gSelfEps == { (IF x = n /\ n \in Anchors THEN aGrtP ELSE ribGrt[n][x][p])[2] :
                              x \in { y \in Anchors :
                                      ribHost[n][y][1] # HOST_NONE
                                      /\ (IF y = n /\ n \in Anchors THEN aGrtP ELSE ribGrt[n][y][p])[1] = n } }
                newRel == MaxInt({myRelEp, myClaimEp, ownPgEp} \cup gSelfEps)
            IN Pass2EndPod(
                 n, p, remMem, remCpu, bOwner,
                 [aPod   EXCEPT ![p] = <<@[1], 0, @[3], @[4], newRel>>],
                 aGrt, mGrant, mSplit, bHist,
                 lPhase, lEpoch,
                 [mClaim EXCEPT ![p] = 0],
                 holdF, holdE, TRUE, maxSpl, validCl)
        ELSE IF \E a \in Anchors :
                  /\ ribHost[n][a][1] # HOST_NONE
                  /\ LET g == IF a = n /\ n \in Anchors THEN aGrtP ELSE ribGrt[n][a][p]
                     IN /\ g[1] > 0 /\ g[1] < n /\ g[2] >= myClaimEp
                        /\ ribHost[n][g[1]][1] # HOST_NONE
                        /\ ribPod[n][g[1]][p][5] < g[2]
                        /\ maxSpl < g[2]
        THEN
            LET gSelfEps == { (IF x = n /\ n \in Anchors THEN aGrtP ELSE ribGrt[n][x][p])[2] :
                              x \in { y \in Anchors :
                                      ribHost[n][y][1] # HOST_NONE
                                      /\ (IF y = n /\ n \in Anchors THEN aGrtP ELSE ribGrt[n][y][p])[1] = n } }
                relEp == MaxInt({myRelEp, myClaimEp} \cup gSelfEps
                                \cup (IF FIX_REACTIVE_RELEASE THEN {ownPgEp} ELSE {}))
            IN Pass2EndPod(
                 n, p, remMem, remCpu, bOwner,
                 [aPod   EXCEPT ![p] = <<@[1], 0, @[3], @[4], relEp>>],
                 aGrt, mGrant, mSplit, bHist,
                 lPhase, lEpoch,
                 [mClaim EXCEPT ![p] = 0],
                 holdF, holdE, TRUE, maxSpl, validCl)
        ELSE
            LET staleSelf == { (IF x = n /\ n \in Anchors THEN aGrtP ELSE ribGrt[n][x][p])[2] :
                               x \in { y \in Anchors :
                                       ribHost[n][y][1] # HOST_NONE
                                       /\ (IF y = n /\ n \in Anchors THEN aGrtP ELSE ribGrt[n][y][p])[1] = n
                                       /\ (IF y = n /\ n \in Anchors THEN aGrtP ELSE ribGrt[n][y][p])[2] > myRelEp
                                       /\ (IF y = n /\ n \in Anchors THEN aGrtP ELSE ribGrt[n][y][p])[2] < myClaimEp } }
            IN Pass2EndPod(
                 n, p, remMem, remCpu, bOwner,
                 IF staleSelf # {} THEN [aPod EXCEPT ![p] = <<@[1], @[2], @[3], @[4], MaxInt(staleSelf)>>] ELSE aPod,
                 aGrt, mGrant, mSplit, bHist,
                 lPhase, lEpoch, mClaim, holdF, holdE, FALSE, maxSpl, validCl)
    ELSE
        Pass2EndPod(
          n, p, remMem, remCpu, bOwner,
          aPod, aGrt, mGrant, mSplit, bHist,
          lPhase, lEpoch, mClaim, holdF, holdE, FALSE, maxSpl, validCl)

Pass2GranteeIdle(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                 lPhase, lEpoch, mClaim, holdF, holdE,
                 allowed, validCl, maxSpl, maxEpSeen,
                 otherLiveGrant, anchorCanAdv, anchorActOwn, selfCanHost, staleSelf) ==
    IF staleSelf # {} THEN
        Pass2EndPod(
          n, p, remMem, remCpu, bOwner,
          [aPod EXCEPT ![p] = <<@[1], @[2], @[3], @[4], MaxInt(staleSelf)>>],
          aGrt, mGrant, mSplit, bHist,
          lPhase, lEpoch, mClaim, holdF, holdE, TRUE, maxSpl, validCl)
    ELSE IF validCl = {} /\ bOwner[p] = NO_OWNER
            /\ (n \notin Anchors \/ AnchorVotingReady(n))
            /\ selfCanHost /\ ~otherLiveGrant
            /\ (IF n \in Anchors /\ mGrant[p][2] > 0 /\ mGrant[p][1] # n THEN anchorCanAdv ELSE TRUE)
    THEN
        LET cands == { h \in allowed : remMem[h] >= PodMem[p] /\ remCpu[h] >= PodCpu[p] }
        IN IF cands = {} THEN
               Pass2EndPod(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                           lPhase, lEpoch, mClaim, holdF, holdE, FALSE, maxSpl, validCl)
           ELSE
               LET w == BestHost(cands, remMem, remCpu, ObsMaxMem(n), HostMaxCpu)
                   newEp == maxEpSeen + 1
                   doClaim == (w = n /\ newEp <= MAX_EPOCH)
                   doSelfG == (doClaim /\ AnchorVotingReady(n) /\ anchorCanAdv /\ ~anchorActOwn)
               IN Pass2SpokeClaimApply(
                    n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                    lPhase, lEpoch, mClaim, holdF, holdE, maxSpl, validCl,
                    w, newEp, doClaim, doSelfG, IF doSelfG THEN Max(mSplit[p], maxSpl) ELSE mSplit[p])
    ELSE
        Pass2EndPod(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                    lPhase, lEpoch, mClaim, holdF, holdE, FALSE, maxSpl, validCl)

Pass2Grantee(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
             lPhase, lEpoch, mClaim, holdF, holdE,
             allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
             selfCanHost, otherLiveGrant, anchorClaimedSelf, anchorCanAdv, anchorActOwn) ==
    IF myClaimEp > 0 THEN
        Pass2GranteeClaiming(
          n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
          lPhase, lEpoch, mClaim, holdF, holdE,
          allowed, validCl, myRelEp, myClaimEp, maxSpl,
          selfCanHost,
          (IF AnchorVotingReady(n) /\ mGrant[p][1] = n THEN mGrant[p][2] ELSE 0),
          aGrt[p],
          { (IF x = n /\ n \in Anchors THEN aGrt[p] ELSE ribGrt[n][x][p])[2] :
            x \in { y \in Anchors :
                    ribHost[n][y][1] # HOST_NONE
                    /\ LET g == IF y = n /\ n \in Anchors THEN aGrt[p] ELSE ribGrt[n][y][p]
                       IN g[1] = n /\ g[2] >= myClaimEp /\ g[2] > myRelEp
                          /\ HasExactGrantMajorityP(n, p, n, g[2], aGrt[p]) } })
    ELSE IF ~anchorClaimedSelf /\ lPhase[p] = PH_STOPPED THEN
        Pass2GranteeIdle(
          n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
          lPhase, lEpoch, mClaim, holdF, holdE,
          allowed, validCl, maxSpl, maxEpSeen,
          otherLiveGrant, anchorCanAdv, anchorActOwn, selfCanHost,
          { (IF x = n /\ n \in Anchors THEN aGrt[p] ELSE ribGrt[n][x][p])[2] :
            x \in { y \in Anchors :
                    ribHost[n][y][1] # HOST_NONE
                    /\ (IF y = n /\ n \in Anchors THEN aGrt[p] ELSE ribGrt[n][y][p])[1] = n
                    /\ (IF y = n /\ n \in Anchors THEN aGrt[p] ELSE ribGrt[n][y][p])[2] > myRelEp } }
          \cup (IF FIX_REACTIVE_RELEASE /\ AnchorVotingReady(n)
                   /\ mGrant[p][1] = n /\ mGrant[p][2] > myRelEp
                THEN {mGrant[p][2]} ELSE {}))
    ELSE
        Pass2EndPod(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                    lPhase, lEpoch, mClaim, holdF, holdE, FALSE, maxSpl, validCl)

\* AnchorReconcile call-by-value continuations
Pass2AnchorSplit3Apply(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                       lPhase, lEpoch, mClaim, holdF, holdE,
                       allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                       selfCanHost, otherLiveGrant, canAdv, actOwn, newSv, newEp, pool) ==
    IF pool # {} /\ newEp <= MAX_EPOCH THEN
        LET newSlot == MinInt(pool)
        IN Pass2Grantee(n, p, remMem, remCpu, bOwner, aPod,
                        [aGrt   EXCEPT ![p] = <<newSlot, newEp, newSv>>],
                        [mGrant EXCEPT ![p] = <<newSlot, newEp>>],
                        [mSplit EXCEPT ![p] = newSv],
                        [bHist  EXCEPT ![p][newEp] = newSlot],
                        lPhase, lEpoch, mClaim,
                        [holdF  EXCEPT ![p] = FALSE],
                        [holdE  EXCEPT ![p] = 0],
                        allowed, validCl, myRelEp, myClaimEp, Max(maxSpl, newSv), maxEpSeen,
                        selfCanHost, otherLiveGrant, FALSE, canAdv, actOwn)
    ELSE
        Pass2Grantee(n, p, remMem, remCpu, bOwner, aPod,
                     [aGrt   EXCEPT ![p] = <<@[1], @[2], newSv>>],
                     mGrant,
                     [mSplit EXCEPT ![p] = newSv],
                     bHist, lPhase, lEpoch, mClaim,
                     [holdF  EXCEPT ![p] = FALSE],
                     [holdE  EXCEPT ![p] = 0],
                     allowed, validCl, myRelEp, myClaimEp, Max(maxSpl, newSv), maxEpSeen,
                     selfCanHost, otherLiveGrant, FALSE, canAdv, actOwn)

Pass2AnchorGrantClaimant(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                         lPhase, lEpoch, mClaim, holdF, holdE,
                         allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                         selfCanHost, otherLiveGrant, canAdv, actOwn, gEpoch, pSplit, tSlot, newEp) ==
    IF newEp > gEpoch /\ newEp <= MAX_EPOCH THEN
        LET newSv == Max(pSplit, maxSpl)
        IN Pass2Grantee(n, p,
                        [remMem EXCEPT ![tSlot] = @ - PodMem[p]],
                        [remCpu EXCEPT ![tSlot] = @ - PodCpu[p]],
                        [bOwner EXCEPT ![p] = tSlot],
                        aPod,
                        [aGrt   EXCEPT ![p] = <<tSlot, newEp, newSv>>],
                        [mGrant EXCEPT ![p] = <<tSlot, newEp>>],
                        [mSplit EXCEPT ![p] = newSv],
                        [bHist  EXCEPT ![p][newEp] = tSlot],
                        lPhase, lEpoch, mClaim,
                        [holdF  EXCEPT ![p] = FALSE],
                        [holdE  EXCEPT ![p] = 0],
                        allowed, validCl, myRelEp, myClaimEp, Max(maxSpl, newSv), maxEpSeen,
                        selfCanHost, otherLiveGrant, FALSE, canAdv, actOwn)
    ELSE
        Pass2Grantee(n, p, remMem, remCpu, bOwner, aPod,
                     aGrt, mGrant, mSplit, bHist, lPhase, lEpoch, mClaim, holdF, holdE,
                     allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                     selfCanHost, otherLiveGrant, FALSE, canAdv, actOwn)

Pass2AnchorSelfApply(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                     lPhase, lEpoch, mClaim, holdF, holdE,
                     allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                     selfCanHost, otherLiveGrant, canAdv, actOwn, w, newEp, doSelf, newSv) ==
    Pass2Grantee(
      n, p,
      [remMem EXCEPT ![w] = @ - PodMem[p]],
      [remCpu EXCEPT ![w] = @ - PodCpu[p]],
      [bOwner EXCEPT ![p] = w],
      IF doSelf THEN [aPod EXCEPT ![p] = <<@[1], newEp, @[3], @[4], @[5]>>] ELSE aPod,
      IF doSelf THEN [aGrt EXCEPT ![p] = <<n, newEp, newSv>>] ELSE aGrt,
      IF doSelf THEN [mGrant EXCEPT ![p] = <<n, newEp>>] ELSE mGrant,
      IF doSelf THEN [mSplit EXCEPT ![p] = newSv] ELSE mSplit,
      IF doSelf THEN [bHist EXCEPT ![p][newEp] = n] ELSE bHist,
      lPhase, lEpoch,
      IF doSelf THEN [mClaim EXCEPT ![p] = newEp] ELSE mClaim,
      IF doSelf THEN [holdF EXCEPT ![p] = FALSE] ELSE holdF,
      IF doSelf THEN [holdE EXCEPT ![p] = 0] ELSE holdE,
      allowed, validCl, myRelEp, myClaimEp,
      IF doSelf THEN Max(maxSpl, newSv) ELSE maxSpl, maxEpSeen,
      selfCanHost, otherLiveGrant, doSelf, canAdv, actOwn)

Pass2AnchorDispatch(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                    lPhase, lEpoch, mClaim, holdF, holdE,
                    allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                    selfCanHost, otherLiveGrant, hasStaleSelfGrant,
                    gSlot, gEpoch, hasGrant, pSplit, advGActive, gDown, actOwn,
                    spl3, spl2, gReleased, canAdv) ==
    IF hasGrant /\ ~advGActive /\ ~canAdv /\ ~gDown /\ ~spl2 /\ ~holdF[p] THEN
        Pass2Grantee(n, p, remMem, remCpu, bOwner, aPod,
                     [aGrt EXCEPT ![p] = <<gSlot, gEpoch, pSplit>>],
                     mGrant, mSplit, bHist, lPhase, lEpoch, mClaim, holdF, holdE,
                     allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                     selfCanHost, otherLiveGrant, FALSE, canAdv, actOwn)
    ELSE IF ~actOwn /\ spl3 /\ pSplit < gEpoch THEN
        LET eligSpl == { s \in { ribGrt[n][a][p][1] : a \in Anchors } :
                           s \in allowed /\ remMem[s] >= PodMem[p] /\ remCpu[s] >= PodCpu[p] }
        IN Pass2AnchorSplit3Apply(
             n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
             lPhase, lEpoch, mClaim, holdF, holdE,
             allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
             selfCanHost, otherLiveGrant, canAdv, actOwn,
             Max(pSplit, gEpoch), Max(gEpoch + 1, maxSpl + 1),
             IF eligSpl # {} THEN eligSpl ELSE validCl)
    ELSE IF ~actOwn /\ hasGrant /\ ~canAdv THEN
        LET sameSlotEps == { ribGrt[n][a][p][2] :
                             a \in { x \in Anchors :
                                     ribHost[n][x][1] # HOST_NONE
                                     /\ ribGrt[n][x][p][1] = gSlot
                                     /\ ribGrt[n][x][p][2] > gEpoch } }
        IN IF sameSlotEps # {} THEN
               LET upEp == MaxInt(sameSlotEps)
                   sv == Max(pSplit, aGrt[p][3])
               IN Pass2Grantee(n, p, remMem, remCpu, bOwner, aPod,
                               [aGrt   EXCEPT ![p] = <<gSlot, upEp, sv>>],
                               [mGrant EXCEPT ![p] = <<gSlot, upEp>>],
                               mSplit,
                               [bHist  EXCEPT ![p][upEp] = gSlot],
                               lPhase, lEpoch, mClaim,
                               [holdF  EXCEPT ![p] = FALSE],
                               [holdE  EXCEPT ![p] = 0],
                               allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                               selfCanHost, otherLiveGrant, FALSE, canAdv, actOwn)
           ELSE IF ~holdF[p] /\ (spl2 \/ gDown) THEN
               Pass2Grantee(n, p, remMem, remCpu, bOwner, aPod,
                            [aGrt  EXCEPT ![p] = NO_GRT],
                            mGrant, mSplit, bHist, lPhase, lEpoch, mClaim,
                            [holdF EXCEPT ![p] = TRUE],
                            [holdE EXCEPT ![p] = 0],
                            allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                            selfCanHost, otherLiveGrant, FALSE, canAdv, actOwn)
           ELSE
               Pass2Grantee(n, p, remMem, remCpu, bOwner, aPod,
                            aGrt, mGrant, mSplit, bHist, lPhase, lEpoch, mClaim, holdF, holdE,
                            allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                            selfCanHost, otherLiveGrant, FALSE, canAdv, actOwn)
    ELSE
        LET clrHold == holdF[p] /\ (actOwn \/ ~hasGrant
                                    \/ (hasGrant /\ gReleased /\ ~spl2)
                                    \/ (gEpoch > 0 /\ maxSpl >= gEpoch))
            holdF1 == IF clrHold THEN [holdF EXCEPT ![p] = FALSE] ELSE holdF
            holdE1 == IF clrHold THEN [holdE EXCEPT ![p] = 0] ELSE holdE
        IN IF ~actOwn /\ canAdv /\ ~(spl3 /\ pSplit < gEpoch) THEN
               IF validCl # {} THEN
                   LET peersAhead == { a \in Anchors :
                                       ribHost[n][a][1] # HOST_NONE
                                       /\ ribGrt[n][a][p][2] > gEpoch
                                       /\ ribGrt[n][a][p][1] \in validCl }
                   IN IF peersAhead # {} THEN
                          LET hiEp == MaxInt({ ribGrt[n][a][p][2] : a \in peersAhead })
                              tSlot == MinInt({ ribGrt[n][a][p][1] :
                                                a \in { x \in peersAhead : ribGrt[n][x][p][2] = hiEp } })
                          IN Pass2AnchorGrantClaimant(
                               n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                               lPhase, lEpoch, mClaim, holdF1, holdE1,
                               allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                               selfCanHost, otherLiveGrant, canAdv, actOwn, gEpoch, pSplit, tSlot, hiEp)
                      ELSE
                          LET tSlot == MinInt(validCl)
                              newEp == Max(gEpoch + 1, Max(maxSpl + 1, ribPod[n][tSlot][p][2]))
                          IN Pass2AnchorGrantClaimant(
                               n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                               lPhase, lEpoch, mClaim, holdF1, holdE1,
                               allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                               selfCanHost, otherLiveGrant, canAdv, actOwn, gEpoch, pSplit, tSlot, newEp)
               ELSE IF lPhase[p] = PH_STOPPED /\ ~otherLiveGrant /\ ~hasStaleSelfGrant THEN
                   LET cands == { h \in allowed : remMem[h] >= PodMem[p] /\ remCpu[h] >= PodCpu[p] }
                   IN IF cands = {} THEN
                          Pass2Grantee(n, p, remMem, remCpu, bOwner, aPod,
                                       aGrt, mGrant, mSplit, bHist, lPhase, lEpoch, mClaim, holdF1, holdE1,
                                       allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                                       selfCanHost, otherLiveGrant, FALSE, canAdv, actOwn)
                      ELSE
                          LET w == BestHost(cands, remMem, remCpu, ObsMaxMem(n), HostMaxCpu)
                              newEp == Max(maxEpSeen + 1, Max(gEpoch + 1, maxSpl + 1))
                          IN Pass2AnchorSelfApply(
                               n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                               lPhase, lEpoch, mClaim, holdF1, holdE1,
                               allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                               selfCanHost, otherLiveGrant, canAdv, actOwn,
                               w, newEp, (w = n /\ myClaimEp = 0 /\ newEp <= MAX_EPOCH), Max(pSplit, maxSpl))
               ELSE
                   Pass2Grantee(n, p, remMem, remCpu, bOwner, aPod,
                                aGrt, mGrant, mSplit, bHist, lPhase, lEpoch, mClaim, holdF1, holdE1,
                                allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                                selfCanHost, otherLiveGrant, FALSE, canAdv, actOwn)
           ELSE
               Pass2Grantee(n, p, remMem, remCpu, bOwner, aPod,
                            aGrt, mGrant, mSplit, bHist, lPhase, lEpoch, mClaim, holdF1, holdE1,
                            allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                            selfCanHost, otherLiveGrant, FALSE, canAdv, actOwn)

Pass2AnchorPrep2(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                 lPhase, lEpoch, mClaim, holdF, holdE,
                 forbidden, allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                 selfCanHost, otherLiveGrant, hasStaleSelfGrant,
                 gSlot, gEpoch, hasGrant, pSplit, advGActive, gDown, actOwn, spl3, gReleased) ==
    LET spl2 == hasGrant /\ TwoWaySplitObserved(n, p, gSlot, gEpoch, spl3)
        unsafeZeroMs ==
            UNSAFE_ANCHOR_ZERO_MS_REVOKE /\ hasGrant /\ ~actOwn /\ (
                gSlot \in forbidden
                \/ ribHost[n][gSlot][1] # HOST_READY
                \/ remMem[gSlot] < PodMem[p]
                \/ remCpu[gSlot] < PodCpu[p])
    IN Pass2AnchorDispatch(
         n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
         lPhase, lEpoch, mClaim, holdF, holdE,
         allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
         selfCanHost, otherLiveGrant, hasStaleSelfGrant,
         gSlot, gEpoch, hasGrant, pSplit, advGActive, gDown, actOwn,
         spl3, spl2, gReleased,
         (~hasGrant \/ spl3 \/ (gEpoch > 0 /\ maxSpl >= gEpoch)
          \/ (hasGrant /\ gReleased /\ ~spl2)
          \/ (spl2 /\ AllSplitSlotsReleased(n, p, gSlot, gEpoch))
          \/ (~advGActive /\ holdF[p] /\ holdE[p] >= TAKEOVER_HOLD)
          \/ unsafeZeroMs))

Pass2Anchor(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
            lPhase, lEpoch, mClaim, holdF, holdE,
            forbidden, allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
            selfCanHost, otherLiveGrant, hasStaleSelfGrant) ==
    IF ~AnchorVotingReady(n) THEN
        Pass2Grantee(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                     lPhase, lEpoch, mClaim, holdF, holdE,
                     allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
                     selfCanHost, otherLiveGrant, FALSE, TRUE, FALSE)
    ELSE
        Pass2AnchorPrep2(
          n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
          lPhase, lEpoch, mClaim, holdF, holdE,
          forbidden, allowed, validCl, myRelEp, myClaimEp, maxSpl, maxEpSeen,
          selfCanHost, otherLiveGrant, hasStaleSelfGrant,
          mGrant[p][1], mGrant[p][2], (mGrant[p][2] > 0), mSplit[p],
          (aGrt[p][1] > 0 /\ aGrt[p][2] > 0),
          (mGrant[p][2] > 0 /\ ribHost[n][mGrant[p][1]][1] = HOST_NONE),
          (mGrant[p][2] > 0 /\ AnchorSeesActiveOwner(n, p, mGrant[p][2])),
          (mGrant[p][2] > 0 /\ ThreeWaySplitObserved(n, p, mGrant[p][2])),
          (mGrant[p][2] > 0 /\ ribPod[n][mGrant[p][1]][p][5] >= mGrant[p][2]))

\* Pass 1.5 for already-owned pod p (call-by-value)
Pass15AnchorDispatch(n, p, remMem, remCpu, bOwner, aPod1, aGrt, mGrant, mSplit, bHist,
                     lPhase, lEpoch, mClaim1, holdF, holdE,
                     w, gSlot, gEpoch, hasGrant, pSplit, maxSpl, advGActive, gDown, actOwn,
                     spl3, spl2, gReleased, winEp) ==
    LET clrHold == holdF[p] /\ (actOwn \/ ~hasGrant
                                \/ (hasGrant /\ gReleased /\ ~spl2)
                                \/ (gEpoch > 0 /\ maxSpl >= gEpoch))
        holdF1 == IF clrHold THEN [holdF EXCEPT ![p] = FALSE] ELSE holdF
        holdE1 == IF clrHold THEN [holdE EXCEPT ![p] = 0] ELSE holdE
        canAdv == ~hasGrant \/ spl3 \/ (gEpoch > 0 /\ maxSpl >= gEpoch)
                  \/ (hasGrant /\ gReleased /\ ~spl2)
                  \/ (spl2 /\ AllSplitSlotsReleased(n, p, gSlot, gEpoch))
                  \/ (~advGActive /\ holdF[p] /\ holdE[p] >= TAKEOVER_HOLD)
        canAdopt ==
            /\ ribHost[n][w][1] = HOST_READY
            /\ winEp > 0 /\ winEp <= MAX_EPOCH
            /\ ribPod[n][w][p][5] < winEp
            /\ (~hasGrant \/ winEp > gEpoch)
            /\ winEp > maxSpl
            /\ HasExactGrantMajority(n, p, w, winEp)
            /\ ~\E a \in Anchors : ribHost[n][a][1] # HOST_NONE /\ ribGrt[n][a][p][2] > winEp
    IN IF canAdopt THEN
           LET newSv == Max(pSplit, maxSpl)
           IN Pass2Fold(n, p + 1, remMem, remCpu, bOwner, aPod1,
                        [aGrt   EXCEPT ![p] = <<w, winEp, newSv>>],
                        [mGrant EXCEPT ![p] = <<w, winEp>>],
                        [mSplit EXCEPT ![p] = newSv],
                        [bHist  EXCEPT ![p][winEp] = w],
                        lPhase, lEpoch, mClaim1,
                        [holdF1 EXCEPT ![p] = FALSE],
                        [holdE1 EXCEPT ![p] = 0])
       ELSE IF hasGrant /\ ~advGActive /\ ~canAdv /\ ~gDown /\ ~spl2 /\ ~holdF1[p] THEN
           Pass2Fold(n, p + 1, remMem, remCpu, bOwner, aPod1,
                     [aGrt EXCEPT ![p] = <<gSlot, gEpoch, pSplit>>],
                     mGrant, mSplit, bHist, lPhase, lEpoch, mClaim1, holdF1, holdE1)
       ELSE
           Pass2Fold(n, p + 1, remMem, remCpu, bOwner, aPod1,
                     aGrt, mGrant, mSplit, bHist, lPhase, lEpoch, mClaim1, holdF1, holdE1)

Pass15Owned(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
            lPhase, lEpoch, mClaim, holdF, holdE) ==
    LET aPod1   == IF mClaim[p] > 0 \/ aPod[p][2] > 0
                   THEN [aPod EXCEPT ![p] = <<@[1], 0, @[3], @[4], @[5]>>] ELSE aPod
        mClaim1 == IF mClaim[p] > 0 THEN [mClaim EXCEPT ![p] = 0] ELSE mClaim
    IN IF ~AnchorVotingReady(n) THEN
           Pass2Fold(n, p + 1, remMem, remCpu, bOwner, aPod1, aGrt, mGrant, mSplit, bHist,
                     lPhase, lEpoch, mClaim1, holdF, holdE)
       ELSE
           LET w == bOwner[p]
               gSlot == mGrant[p][1]
               gEpoch == mGrant[p][2]
               hasGrant == gEpoch > 0
               spl3 == hasGrant /\ ThreeWaySplitObserved(n, p, gEpoch)
               winEp == IF w \in OwnedSrcs(n, p) THEN ribPod[n][w][p][4] ELSE 0
           IN Pass15AnchorDispatch(
                n, p, remMem, remCpu, bOwner, aPod1, aGrt, mGrant, mSplit, bHist,
                lPhase, lEpoch, mClaim1, holdF, holdE,
                w, gSlot, gEpoch, hasGrant, mSplit[p], MaxSplitVoidSeen(n, p),
                (aGrt[p][1] > 0 /\ aGrt[p][2] > 0),
                (hasGrant /\ ribHost[n][gSlot][1] = HOST_NONE),
                (hasGrant /\ AnchorSeesActiveOwner(n, p, gEpoch)),
                spl3, (hasGrant /\ TwoWaySplitObserved(n, p, gSlot, gEpoch, spl3)),
                (hasGrant /\ ribPod[n][gSlot][p][5] >= gEpoch), winEp)

Pass2UnownedPrep(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                 lPhase, lEpoch, mClaim, holdF, holdE, forbidden, allowed, myRelEp, maxSpl) ==
    Pass2Anchor(
      n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
      lPhase, lEpoch, mClaim, holdF, holdE,
      forbidden, allowed,
      { h \in allowed :
          /\ remMem[h] >= PodMem[p]
          /\ remCpu[h] >= PodCpu[p]
          /\ ribPod[n][h][p][2] > 0
          /\ ribPod[n][h][p][5] < ribPod[n][h][p][2] },
      myRelEp,
      Max(mClaim[p], ribPod[n][n][p][2]),
      maxSpl,
      MaxEpochSeen(n, p),
      (~drained[n] /\ n \in allowed /\ ribHost[n][n][1] = HOST_READY
       /\ remMem[n] >= PodMem[p] /\ remCpu[n] >= PodCpu[p]),
      (\E a \in Anchors :
          /\ ribHost[n][a][1] # HOST_NONE
          /\ ribGrt[n][a][p][1] > 0 /\ ribGrt[n][a][p][1] # n
          /\ LET gh == ribGrt[n][a][p][1]
                 ge == ribGrt[n][a][p][2]
             IN /\ ribHost[n][gh][1] # HOST_NONE
                /\ ribPod[n][gh][p][5] < ge
                /\ maxSpl < ge
                /\ (~UNSAFE_ANCHOR_ZERO_MS_REVOKE \/ (
                       gh \notin forbidden
                       /\ ribHost[n][gh][1] = HOST_READY
                       /\ remMem[gh] >= PodMem[p]
                       /\ remCpu[gh] >= PodCpu[p]))),
      ((\E a \in Anchors : ribHost[n][a][1] # HOST_NONE /\ ribGrt[n][a][p][1] = n /\ ribGrt[n][a][p][2] > myRelEp)
       \/ (FIX_REACTIVE_RELEASE /\ AnchorVotingReady(n) /\ mGrant[p][1] = n /\ mGrant[p][2] > myRelEp)))

Pass2Fold(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
          lPhase, lEpoch, mClaim, holdF, holdE) ==
    IF p > NumPods THEN
        [aPod |-> aPod, aGrt |-> aGrt, mGrant |-> mGrant, mSplit |-> mSplit,
         bHist |-> bHist, lPhase |-> lPhase, lEpoch |-> lEpoch, mClaim |-> mClaim,
         holdF |-> holdF, holdE |-> holdE]
    ELSE IF lPhase[p] = PH_FENCING THEN
        Pass2Fold(n, p + 1, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                  lPhase, lEpoch, mClaim, holdF, holdE)
    ELSE IF bOwner[p] # NO_OWNER THEN
        Pass15Owned(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                    lPhase, lEpoch, mClaim, holdF, holdE)
    ELSE
        LET forbidden == { bOwner[c] : c \in { k \in PodConflicts[p] : bOwner[k] # NO_OWNER } }
            allowed   == { h \in InstalledOn[p] :
                             ribHost[n][h][1] = HOST_READY
                             /\ ~(drained[n] /\ h = n)
                             /\ ribPod[n][h][p][1] } \ forbidden
        IN Pass2UnownedPrep(n, p, remMem, remCpu, bOwner, aPod, aGrt, mGrant, mSplit, bHist,
                            lPhase, lEpoch, mClaim, holdF, holdE,
                            forbidden, allowed, aPod[p][5], MaxSplitVoidSeen(n, p))

\* -------------------------------------------------------------------------
\* Initial State
\* -------------------------------------------------------------------------
Init ==
    /\ alive            = [n \in Nodes |-> TRUE]
    /\ reachable        = [n \in Nodes |-> Nodes]
    /\ isolated         = {}
    /\ drained          = [n \in Nodes |-> FALSE]
    /\ jittered         = [n \in Nodes |-> FALSE]
    /\ drainCount       = 0
    /\ crashCount       = 0
    /\ partitionCount   = 0
    /\ jitterCount      = 0

    /\ advHost          = [n \in Nodes |-> <<HOST_READY, HostMaxMem[n]>>]
    /\ advPod           = [n \in Nodes |-> [p \in Pods |->
                             <<(n \in InstalledOn[p] /\ (~ASYNC_BOOT \/ p # 1)), 0, W_NONE, 0, 0>>]]
    /\ advGrt           = [a \in Anchors |-> [p \in Pods |-> NO_GRT]]

    /\ memGrant         = [a \in Anchors |-> [p \in Pods |-> NO_MEM]]
    /\ memSplit         = [a \in Anchors |-> [p \in Pods |-> 0]]
    /\ bootGrantHistory = [a \in Anchors |-> [p \in Pods |-> [e \in 1..MAX_EPOCH |-> 0]]]
    /\ bootGen          = [a \in Anchors |-> 0]
    /\ eorSynced        = [a \in Anchors |-> TRUE]

    /\ ribHost          = [o \in Nodes |-> [s \in Nodes |-> <<HOST_READY, HostMaxMem[s]>>]]
    /\ ribPod           = [o \in Nodes |-> [s \in Nodes |-> [p \in Pods |->
                             <<(s \in InstalledOn[p] /\ (~ASYNC_BOOT \/ p # 1)), 0, W_NONE, 0, 0>>]]]
    /\ ribGrt           = [o \in Nodes |-> [a \in Anchors |-> [p \in Pods |-> NO_GRT]]]

    /\ localPhase       = [n \in Nodes |-> [p \in Pods |-> PH_STOPPED]]
    /\ localEpoch       = [n \in Nodes |-> [p \in Pods |-> 0]]
    /\ myClaimEpoch     = [n \in Nodes |-> [p \in Pods |-> 0]]

    /\ leaseElapsed     = [n \in Nodes |-> [p \in Pods |-> 0]]
    /\ fenceTimer       = [n \in Nodes |-> [p \in Pods |-> 0]]
    /\ inHold           = [a \in Anchors |-> [p \in Pods |-> FALSE]]
    /\ holdElapsed      = [a \in Anchors |-> [p \in Pods |-> 0]]
    /\ bootCooldown     = [a \in Anchors |-> 0]

\* -------------------------------------------------------------------------
\* Action 1: AnnounceEligible (higher-priority pod 1 ELIGIBLE wave arrives
\*           asynchronously after pod 2, exercising both pre-promotion
\*           reactive RELEASED(e) and post-promotion non-preemption)
\* -------------------------------------------------------------------------
AnnounceEligible(p) ==
    /\ ASYNC_BOOT
    /\ \E n \in InstalledOn[p] : alive[n] /\ ~advPod[n][p][1]
    /\ advPod' = [n \in Nodes |-> [k \in Pods |->
                    IF k = p /\ alive[n] /\ n \in InstalledOn[p]
                    THEN <<TRUE, advPod[n][k][2], advPod[n][k][3], advPod[n][k][4], advPod[n][k][5]>>
                    ELSE advPod[n][k]]]
    /\ ribPod' = [o \in Nodes |-> [s \in Nodes |-> [k \in Pods |->
                    IF k = p /\ alive[o] /\ s \in reachable[o] /\ alive[s] /\ s \in InstalledOn[p]
                    THEN <<TRUE, ribPod[o][s][k][2], ribPod[o][s][k][3], ribPod[o][s][k][4], ribPod[o][s][k][5]>>
                    ELSE ribPod[o][s][k]]]]
    /\ UNCHANGED <<physVars, advHost, advGrt, memVars, ribHost, ribGrt, locVars, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 2: ReconcileNode (atomic Pass 0 refresh + Pass 1 + Pass 1.5 + Pass 2)
\* Uses \E ... \in {...} so Pass2Fold is strictly call-by-value (evaluated ONCE!).
\* -------------------------------------------------------------------------
ReconcileNode(n) ==
    /\ alive[n]
    /\ RawQuorum(n)
    /\ \E isAnc \in {n \in Anchors}, bOwn0 \in {[p \in Pods |-> Pass1Owner(n, p)]} :
         \E res \in {Pass2Fold(
                       n, 1, InitRemMem(n, bOwn0), InitRemCpu(n, bOwn0), bOwn0,
                       advPod[n],
                       IF isAnc THEN advGrt[n] ELSE [p \in Pods |-> NO_GRT],
                       IF isAnc THEN memGrant[n] ELSE [p \in Pods |-> NO_MEM],
                       IF isAnc THEN memSplit[n] ELSE [p \in Pods |-> 0],
                       IF isAnc THEN bootGrantHistory[n] ELSE [p \in Pods |-> [e \in 1..MAX_EPOCH |-> 0]],
                       localPhase[n], localEpoch[n], myClaimEpoch[n],
                       IF isAnc THEN inHold[n] ELSE [p \in Pods |-> FALSE],
                       IF isAnc THEN holdElapsed[n] ELSE [p \in Pods |-> 0])} :
           \E newLease \in {[p \in Pods |->
                              IF LeaseQuorum(n, p) /\ res.lPhase[p] # PH_FENCING THEN 0 ELSE leaseElapsed[n][p]]} :
             /\ ( \/ res.aPod # advPod[n]
                  \/ res.lPhase # localPhase[n]
                  \/ res.lEpoch # localEpoch[n]
                  \/ res.mClaim # myClaimEpoch[n]
                  \/ newLease # leaseElapsed[n]
                  \/ (isAnc /\ (res.aGrt # advGrt[n] \/ res.mGrant # memGrant[n]
                                \/ res.mSplit # memSplit[n] \/ res.bHist # bootGrantHistory[n]
                                \/ res.holdF # inHold[n] \/ res.holdE # holdElapsed[n])) )
             /\ advPod'           = [advPod           EXCEPT ![n] = res.aPod]
             /\ ribPod'           = [ribPod           EXCEPT ![n][n] = res.aPod]
             /\ localPhase'       = [localPhase       EXCEPT ![n] = res.lPhase]
             /\ localEpoch'       = [localEpoch       EXCEPT ![n] = res.lEpoch]
             /\ myClaimEpoch'     = [myClaimEpoch     EXCEPT ![n] = res.mClaim]
             /\ leaseElapsed'     = [leaseElapsed     EXCEPT ![n] = newLease]
             /\ advGrt'           = IF isAnc THEN [advGrt           EXCEPT ![n] = res.aGrt]   ELSE advGrt
             /\ ribGrt'           = IF isAnc THEN [ribGrt           EXCEPT ![n][n] = res.aGrt] ELSE ribGrt
             /\ memGrant'         = IF isAnc THEN [memGrant         EXCEPT ![n] = res.mGrant] ELSE memGrant
             /\ memSplit'         = IF isAnc THEN [memSplit         EXCEPT ![n] = res.mSplit] ELSE memSplit
             /\ bootGrantHistory' = IF isAnc THEN [bootGrantHistory EXCEPT ![n] = res.bHist]  ELSE bootGrantHistory
             /\ inHold'           = IF isAnc THEN [inHold           EXCEPT ![n] = res.holdF]  ELSE inHold
             /\ holdElapsed'      = IF isAnc THEN [holdElapsed      EXCEPT ![n] = res.holdE]  ELSE holdElapsed
    /\ UNCHANGED <<physVars, advHost, bootGen, eorSynced, ribHost, fenceTimer, bootCooldown>>

\* -------------------------------------------------------------------------
\* Action 3: PodStartComplete (PH_STARTING -> PH_RUNNING once OWNED_RUNNING
\*           has echoed to reachable peers; sound POR preserving the full
\*           pre-echo PH_STARTING window while avoiding redundant 4x interleavings)
\* -------------------------------------------------------------------------
PodStartComplete(n, p) ==
    /\ alive[n]
    /\ localPhase[n][p] = PH_STARTING
    /\ \A o \in reachable[n] : ribPod[o][n][p][3] = W_RUNNING
    /\ localPhase' = [localPhase EXCEPT ![n][p] = PH_RUNNING]
    /\ UNCHANGED <<physVars, advVars, memVars, ribVars, localEpoch, myClaimEpoch, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 4: ReconcileStartFence (quorum loss or Pass 0 grant-lease loss)
\* -------------------------------------------------------------------------
ReconcileStartFence(n) ==
    /\ alive[n]
    /\ \/ /\ ~RawQuorum(n)
          /\ LET hasRun == \E p \in Pods : localPhase[n][p] \in {PH_STARTING, PH_RUNNING}
                 dueRun == \E p \in Pods : localPhase[n][p] \in {PH_STARTING, PH_RUNNING}
                                           /\ (drained[n] \/ leaseElapsed[n][p] >= StopDeadline)
                 hasSt  == \E p \in Pods : myClaimEpoch[n][p] > 0
                                           \/ (n \in Anchors /\ (advGrt[n][p] # NO_GRT \/ inHold[n][p]))
             IN /\ (dueRun \/ (~hasRun /\ hasSt))
                /\ \E newPd \in {[p \in Pods |->
                                    <<advPod[n][p][1], 0, advPod[n][p][3], advPod[n][p][4],
                                      Max(advPod[n][p][5], myClaimEpoch[n][p])>>]} :
                     /\ localPhase'   = [localPhase   EXCEPT ![n] = [p \in Pods |->
                                           IF localPhase[n][p] \in {PH_STARTING, PH_RUNNING}
                                           THEN PH_FENCING ELSE localPhase[n][p]]]
                     /\ fenceTimer'   = [fenceTimer   EXCEPT ![n] = [p \in Pods |->
                                           IF localPhase[n][p] \in {PH_STARTING, PH_RUNNING}
                                           THEN FENCE_TIME ELSE fenceTimer[n][p]]]
                     /\ myClaimEpoch' = [myClaimEpoch EXCEPT ![n] = [p \in Pods |-> 0]]
                     /\ advPod'       = [advPod       EXCEPT ![n] = newPd]
                     /\ ribPod'       = [ribPod       EXCEPT ![n][n] = newPd]
                     /\ advGrt'       = IF n \in Anchors THEN [advGrt      EXCEPT ![n] = [p \in Pods |-> NO_GRT]] ELSE advGrt
                     /\ ribGrt'       = IF n \in Anchors THEN [ribGrt      EXCEPT ![n][n] = [p \in Pods |-> NO_GRT]] ELSE ribGrt
                     /\ inHold'       = IF n \in Anchors THEN [inHold      EXCEPT ![n] = [p \in Pods |-> FALSE]] ELSE inHold
                     /\ holdElapsed'  = IF n \in Anchors THEN [holdElapsed EXCEPT ![n] = [p \in Pods |-> 0]] ELSE holdElapsed
       \/ /\ RawQuorum(n)
          /\ \E p \in Pods :
               /\ localPhase[n][p] \in {PH_STARTING, PH_RUNNING}
               /\ ~HasGrantMajorityGe(n, p, n, localEpoch[n][p])
               /\ (drained[n] \/ leaseElapsed[n][p] >= StopDeadline)
               /\ \E newP \in {<<advPod[n][p][1], 0, advPod[n][p][3], advPod[n][p][4],
                                 Max(advPod[n][p][5], myClaimEpoch[n][p])>>} :
                    /\ localPhase'   = [localPhase   EXCEPT ![n][p] = PH_FENCING]
                    /\ fenceTimer'   = [fenceTimer   EXCEPT ![n][p] = FENCE_TIME]
                    /\ myClaimEpoch' = [myClaimEpoch EXCEPT ![n][p] = 0]
                    /\ advPod'       = [advPod       EXCEPT ![n][p] = newP]
                    /\ ribPod'       = [ribPod       EXCEPT ![n][n][p] = newP]
                    /\ UNCHANGED <<advGrt, ribGrt, inHold, holdElapsed>>
    /\ UNCHANGED <<physVars, advHost, memVars, ribHost, localEpoch, leaseElapsed, bootCooldown>>

\* -------------------------------------------------------------------------
\* Action 5: FinishFence (SIGKILL complete -> PH_STOPPED + RELEASED(e))
\* -------------------------------------------------------------------------
FinishFence(n, p) ==
    /\ alive[n]
    /\ localPhase[n][p] = PH_FENCING
    /\ fenceTimer[n][p] = 0
    /\ \E newP \in {<<advPod[n][p][1], advPod[n][p][2], W_NONE, 0,
                      Max(advPod[n][p][5], localEpoch[n][p])>>} :
         /\ localPhase' = [localPhase EXCEPT ![n][p] = PH_STOPPED]
         /\ localEpoch' = [localEpoch EXCEPT ![n][p] = 0]
         /\ advPod'     = [advPod     EXCEPT ![n][p] = newP]
         /\ ribPod'     = [ribPod     EXCEPT ![n][n][p] = newP]
    /\ UNCHANGED <<physVars, advHost, advGrt, memVars, ribHost, ribGrt, myClaimEpoch, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 6: AnchorDoEor (1-peer-anchor BMP EOR after stateless reboot cooldown)
\* -------------------------------------------------------------------------
AnchorDoEor(a) ==
    /\ a \in Anchors /\ alive[a] /\ ~eorSynced[a] /\ bootCooldown[a] = 0
    /\ \E p \in (reachable[a] \cap Anchors) \ {a} : alive[p]
    /\ \A s \in reachable[a] :
         ribHost[a][s] = advHost[s] /\ ribPod[a][s] = advPod[s]
         /\ (s \in Anchors => \A k \in Pods :
               ribGrt[a][s][k][1] = advGrt[s][k][1]
               /\ ribGrt[a][s][k][2] = advGrt[s][k][2]
               /\ ribGrt[a][s][k][3] >= advGrt[s][k][3])
    /\ eorSynced' = [eorSynced EXCEPT ![a] = TRUE]
    /\ UNCHANGED <<physVars, advVars, memGrant, memSplit, bootGrantHistory, bootGen,
                   ribVars, locVars, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 7: Async BGP/BMP RIB Sync (Observer snapshot + optional HOST_CAPACITY)
\* -------------------------------------------------------------------------
MergeGrt(oldG, advG) ==
    IF advG[1] = 0 /\ advG[2] = 0
    THEN <<0, 0, Max(oldG[3], advG[3])>>
    ELSE <<IF advG[2] > oldG[2] THEN advG[1] ELSE oldG[1],
           IF advG[2] > oldG[2] THEN advG[2] ELSE oldG[2],
           Max(oldG[3], advG[3])>>

ObserverStale(o) ==
    alive[o] /\ \E s \in reachable[o] \ {o} :
         \/ ribHost[o][s] # advHost[s]
         \/ ribPod[o][s] # advPod[s]
         \/ (s \in Anchors /\ \E p \in Pods :
               advGrt[s][p][2] > ribGrt[o][s][p][2]
               \/ advGrt[s][p][3] > ribGrt[o][s][p][3]
               \/ (advGrt[s][p][1] = 0 /\ advGrt[s][p][2] = 0
                   /\ (ribGrt[o][s][p][1] # 0 \/ ribGrt[o][s][p][2] # 0)))

BgpSyncObserver(o) ==
    IF SYNC_WAVE_BOOT /\ TotalFaults = 0 THEN
        /\ o = MinInt(Nodes)
        /\ \E x \in Nodes : ObserverStale(x)
        /\ ribHost' = [x \in Nodes |-> [s \in Nodes |->
                         IF alive[x] /\ s \in reachable[x] \ {x} THEN advHost[s] ELSE ribHost[x][s]]]
        /\ ribPod'  = [x \in Nodes |-> [s \in Nodes |->
                         IF alive[x] /\ s \in reachable[x] \ {x} THEN advPod[s]  ELSE ribPod[x][s]]]
        /\ ribGrt'  = [x \in Nodes |-> [a \in Anchors |->
                         IF alive[x] /\ a \in (reachable[x] \cap Anchors) \ {x}
                         THEN [p \in Pods |-> MergeGrt(ribGrt[x][a][p], advGrt[a][p])]
                         ELSE ribGrt[x][a]]]
        /\ UNCHANGED <<physVars, advVars, memVars, locVars, tmrVars>>
    ELSE
        /\ ObserverStale(o)
        /\ ribHost' = [ribHost EXCEPT ![o] = [s \in Nodes |->
                         IF s \in reachable[o] \ {o} THEN advHost[s] ELSE ribHost[o][s]]]
        /\ ribPod'  = [ribPod  EXCEPT ![o] = [s \in Nodes |->
                         IF s \in reachable[o] \ {o} THEN advPod[s]  ELSE ribPod[o][s]]]
        /\ ribGrt'  = [ribGrt  EXCEPT ![o] = [a \in Anchors |->
                         IF a \in (reachable[o] \cap Anchors) \ {o}
                         THEN [p \in Pods |-> MergeGrt(ribGrt[o][a][p], advGrt[a][p])]
                         ELSE ribGrt[o][a]]]
        /\ UNCHANGED <<physVars, advVars, memVars, locVars, tmrVars>>

BgpSyncHost(o) ==
    /\ ALLOW_CAPACITY_JITTER
    /\ \E x \in Nodes : jittered[x]
    /\ alive[o]
    /\ \E s \in reachable[o] \ {o} : ribHost[o][s] # advHost[s]
    /\ ribHost' = [ribHost EXCEPT ![o] = [s \in Nodes |->
                     IF s \in reachable[o] \ {o} THEN advHost[s] ELSE ribHost[o][s]]]
    /\ UNCHANGED <<physVars, advVars, memVars, ribPod, ribGrt, locVars, tmrVars>>

\* Single-peer BGP session delivery during active capacity jitter window:
\* captures independent peer-to-peer BGP sessions (e.g. A1->A2 delivering a new
\* claim/grant before H->A2 echoes OWNED_RUNNING) in both CapacitySpoke and Trap A.
BgpSyncOnePeer(o, s) ==
    /\ ALLOW_CAPACITY_JITTER
    /\ \E x \in Nodes : jittered[x]
    /\ alive[o] /\ s \in reachable[o] \ {o}
    /\ ( ribHost[o][s] # advHost[s]
         \/ ribPod[o][s] # advPod[s]
         \/ (s \in Anchors /\ \E p \in Pods :
               advGrt[s][p][2] > ribGrt[o][s][p][2]
               \/ advGrt[s][p][3] > ribGrt[o][s][p][3]
               \/ (advGrt[s][p][1] = 0 /\ advGrt[s][p][2] = 0
                   /\ (ribGrt[o][s][p][1] # 0 \/ ribGrt[o][s][p][2] # 0))))
    /\ ribHost' = [ribHost EXCEPT ![o][s] = advHost[s]]
    /\ ribPod'  = [ribPod  EXCEPT ![o][s] = advPod[s]]
    /\ ribGrt'  = IF s \in Anchors
                  THEN [ribGrt EXCEPT ![o][s] = [p \in Pods |-> MergeGrt(ribGrt[o][s][p], advGrt[s][p])]]
                  ELSE ribGrt
    /\ UNCHANGED <<physVars, advVars, memVars, locVars, tmrVars>>

ClearUnreachableRib(newReach) ==
    /\ ribHost' = [o \in Nodes |-> [s \in Nodes |->
                     IF s \in newReach[o] THEN ribHost[o][s] ELSE NO_HOST]]
    /\ ribPod'  = [o \in Nodes |-> [s \in Nodes |->
                     IF s \in newReach[o] THEN ribPod[o][s]  ELSE [p \in Pods |-> NO_POD]]]
    /\ ribGrt'  = [o \in Nodes |-> [a \in Anchors |->
                     IF a \in newReach[o] THEN ribGrt[o][a]  ELSE [p \in Pods |-> NO_GRT]]]

\* -------------------------------------------------------------------------
\* Action 8: DrainNode & UndrainNode
\* -------------------------------------------------------------------------
DrainNode(n) ==
    /\ drainCount < MAX_DRAINS
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ (~FAULTS_AFTER_OWNED \/ \E p \in Pods : localPhase[n][p] = PH_RUNNING)
    /\ alive[n] /\ ~drained[n]
    /\ \A p \in Pods : localPhase[n][p] # PH_FENCING
    /\ \E newH \in {<<HOST_STOPPED, 0>>},
          newPd \in {[p \in Pods |->
                       <<advPod[n][p][1], 0, W_NONE, 0,
                         Max(advPod[n][p][5], Max(localEpoch[n][p], myClaimEpoch[n][p]))>>]} :
         /\ drained'      = [drained      EXCEPT ![n] = TRUE]
         /\ advHost'      = [advHost      EXCEPT ![n] = newH]
         /\ ribHost'      = [ribHost      EXCEPT ![n][n] = newH]
         /\ advPod'       = [advPod       EXCEPT ![n] = newPd]
         /\ ribPod'       = [ribPod       EXCEPT ![n][n] = newPd]
         /\ localPhase'   = [localPhase   EXCEPT ![n] = [p \in Pods |-> PH_STOPPED]]
         /\ localEpoch'   = [localEpoch   EXCEPT ![n] = [p \in Pods |-> 0]]
         /\ myClaimEpoch' = [myClaimEpoch EXCEPT ![n] = [p \in Pods |-> 0]]
         /\ drainCount'   = drainCount + 1
    /\ UNCHANGED <<alive, reachable, isolated, jittered, crashCount, partitionCount, jitterCount,
                   advGrt, memVars, ribGrt, tmrVars>>

UndrainNode(n) ==
    /\ alive[n] /\ drained[n]
    /\ (~FAULTS_AFTER_OWNED \/ (ClusterRibConverged /\ BothPodsRunning))
    /\ \E newH \in {<<HOST_READY, IF jittered[n] THEN HostJitterMem[n] ELSE HostMaxMem[n]>>} :
         /\ drained' = [drained EXCEPT ![n] = FALSE]
         /\ advHost' = [advHost EXCEPT ![n] = newH]
         /\ ribHost' = [ribHost EXCEPT ![n][n] = newH]
    /\ UNCHANGED <<alive, reachable, isolated, jittered, drainCount, crashCount, partitionCount, jitterCount,
                   advPod, advGrt, memVars, ribPod, ribGrt, locVars, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 9: Static-Pod CapacityJitter & CapacityRestore
\* -------------------------------------------------------------------------
CapacityJitter(n) ==
    /\ ALLOW_CAPACITY_JITTER
    /\ jitterCount < MAX_JITTER
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ \E h \in Nodes, p \in Pods : localPhase[h][p] # PH_STOPPED
    /\ (~FAULTS_AFTER_OWNED \/ (
          FaultAllowed
          /\ \E p \in Pods : localPhase[n][p] \in {PH_STARTING, PH_RUNNING}))
    /\ alive[n] /\ ~drained[n] /\ ~jittered[n]
    /\ HostJitterMem[n] < HostMaxMem[n]
    /\ \E newH \in {<<HOST_READY, HostJitterMem[n]>>} :
         /\ jittered'    = [jittered EXCEPT ![n] = TRUE]
         /\ advHost'     = [advHost  EXCEPT ![n] = newH]
         /\ ribHost'     = [ribHost  EXCEPT ![n][n] = newH]
         /\ jitterCount' = jitterCount + 1
    /\ UNCHANGED <<alive, reachable, isolated, drained, drainCount, crashCount, partitionCount,
                   advPod, advGrt, memVars, ribPod, ribGrt, locVars, tmrVars>>

CapacityRestore(n) ==
    /\ ALLOW_CAPACITY_JITTER
    /\ alive[n] /\ ~drained[n] /\ jittered[n]
    /\ ClusterRibConverged
    /\ \E newH \in {<<HOST_READY, HostMaxMem[n]>>} :
         /\ jittered' = [jittered EXCEPT ![n] = FALSE]
         /\ advHost'  = [advHost  EXCEPT ![n] = newH]
         /\ ribHost'  = [ribHost  EXCEPT ![n][n] = newH]
    /\ UNCHANGED <<alive, reachable, isolated, drained, drainCount, crashCount, partitionCount, jitterCount,
                   advPod, advGrt, memVars, ribPod, ribGrt, locVars, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 10: Faults (PartitionIsolate, HealNetwork, HostCrash, HostRecover)
\* -------------------------------------------------------------------------
PartitionIsolate(n) ==
    /\ partitionCount < MAX_PARTITIONS
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ alive[n] /\ n \notin isolated
    /\ reachable[n] = { x \in Nodes : alive[x] /\ x \notin isolated }
    /\ \E newReach \in {[x \in Nodes |-> IF x = n THEN {n} ELSE reachable[x] \ {n}]} :
         /\ reachable' = newReach
         /\ ClearUnreachableRib(newReach)
    /\ isolated'       = isolated \cup {n}
    /\ partitionCount' = partitionCount + 1
    /\ UNCHANGED <<alive, drained, jittered, drainCount, crashCount, jitterCount,
                   advVars, memVars, locVars, tmrVars>>

PartitionSettled ==
    /\ ClusterRibConverged
    /\ BothPodsRunning
    /\ ~\E n \in Nodes, p \in Pods : alive[n] /\ localPhase[n][p] = PH_FENCING
    /\ ~\E n \in Nodes, p \in Pods : alive[n] /\ ~LeaseQuorum(n, p) /\ localPhase[n][p] \in {PH_STARTING, PH_RUNNING}
    /\ ~\E a \in Anchors, p \in Pods : alive[a] /\ inHold[a][p] /\ holdElapsed[a][p] < TAKEOVER_HOLD
    /\ ~\E a \in Anchors : alive[a] /\ bootCooldown[a] > 0

HealNetwork ==
    /\ isolated # {}
    /\ (~FAULTS_AFTER_OWNED \/ PartitionSettled)
    /\ reachable' = [x \in Nodes |-> IF alive[x] THEN { y \in Nodes : alive[y] } ELSE {}]
    /\ isolated'  = {}
    /\ UNCHANGED <<alive, drained, jittered, drainCount, crashCount, partitionCount, jitterCount,
                   advVars, memVars, ribVars, locVars, tmrVars>>

HostCrash(n) ==
    /\ crashCount < MAX_CRASHES
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ alive[n]
    /\ \E newReach \in {[x \in Nodes |-> IF x = n THEN {} ELSE reachable[x] \ {n}]} :
         /\ alive'            = [alive            EXCEPT ![n] = FALSE]
         /\ reachable'        = newReach
         /\ ClearUnreachableRib(newReach)
         /\ drained'          = [drained          EXCEPT ![n] = FALSE]
         /\ jittered'         = [jittered         EXCEPT ![n] = FALSE]
         /\ advHost'          = [advHost          EXCEPT ![n] = NO_HOST]
         /\ advPod'           = [advPod           EXCEPT ![n] = [p \in Pods |-> NO_POD]]
         /\ advGrt'           = IF n \in Anchors THEN [advGrt           EXCEPT ![n] = [p \in Pods |-> NO_GRT]] ELSE advGrt
         /\ memGrant'         = IF n \in Anchors THEN [memGrant         EXCEPT ![n] = [p \in Pods |-> NO_MEM]] ELSE memGrant
         /\ memSplit'         = IF n \in Anchors THEN [memSplit         EXCEPT ![n] = [p \in Pods |-> 0]]      ELSE memSplit
         /\ bootGrantHistory' = IF n \in Anchors
                                THEN [bootGrantHistory EXCEPT ![n] = [p \in Pods |-> [e \in 1..MAX_EPOCH |-> 0]]]
                                ELSE bootGrantHistory
         /\ eorSynced'        = IF n \in Anchors THEN [eorSynced        EXCEPT ![n] = FALSE] ELSE eorSynced
         /\ localPhase'       = [localPhase       EXCEPT ![n] = [p \in Pods |-> PH_STOPPED]]
         /\ localEpoch'       = [localEpoch       EXCEPT ![n] = [p \in Pods |-> 0]]
         /\ myClaimEpoch'     = [myClaimEpoch     EXCEPT ![n] = [p \in Pods |-> 0]]
         /\ leaseElapsed'     = [leaseElapsed     EXCEPT ![n] = [p \in Pods |-> 0]]
         /\ fenceTimer'       = [fenceTimer       EXCEPT ![n] = [p \in Pods |-> 0]]
         /\ inHold'           = IF n \in Anchors THEN [inHold           EXCEPT ![n] = [p \in Pods |-> FALSE]] ELSE inHold
         /\ holdElapsed'      = IF n \in Anchors THEN [holdElapsed      EXCEPT ![n] = [p \in Pods |-> 0]]     ELSE holdElapsed
         /\ bootCooldown'     = IF n \in Anchors THEN [bootCooldown     EXCEPT ![n] = 0] ELSE bootCooldown
         /\ crashCount'       = crashCount + 1
    /\ UNCHANGED <<isolated, drainCount, partitionCount, jitterCount, bootGen>>

HostRecover(n) ==
    /\ ~alive[n]
    /\ (~FAULTS_AFTER_OWNED \/ (
          ClusterRibConverged
          /\ BothPodsRunning
          /\ \A m \in Nodes, p \in Pods : alive[m] => (localPhase[m][p] # PH_FENCING /\ leaseElapsed[m][p] = 0)))
    /\ \E livePeers \in {IF n \in isolated THEN {n}
                         ELSE { x \in Nodes : (alive[x] /\ x \notin isolated) \/ x = n }},
          newH      \in {<<HOST_READY, HostMaxMem[n]>>},
          newPd     \in {[p \in Pods |-> <<(n \in InstalledOn[p]), 0, W_NONE, 0, 0>>]} :
         /\ alive'            = [alive            EXCEPT ![n] = TRUE]
         /\ reachable'        = [x \in Nodes |-> IF x = n THEN livePeers
                                                 ELSE IF alive[x] /\ x \in livePeers THEN reachable[x] \cup {n}
                                                 ELSE reachable[x]]
         /\ advHost'          = [advHost          EXCEPT ![n] = newH]
         /\ advPod'           = [advPod           EXCEPT ![n] = newPd]
         /\ advGrt'           = IF n \in Anchors THEN [advGrt EXCEPT ![n] = [p \in Pods |-> NO_GRT]] ELSE advGrt
         /\ ribHost'          = [ribHost          EXCEPT ![n] = [s \in Nodes |-> IF s = n THEN newH ELSE NO_HOST]]
         /\ ribPod'           = [ribPod           EXCEPT ![n] = [s \in Nodes |-> IF s = n THEN newPd ELSE [p \in Pods |-> NO_POD]]]
         /\ ribGrt'           = [ribGrt           EXCEPT ![n] = [a \in Anchors |-> [p \in Pods |-> NO_GRT]]]
         /\ memGrant'         = IF n \in Anchors THEN [memGrant         EXCEPT ![n] = [p \in Pods |-> NO_MEM]] ELSE memGrant
         /\ memSplit'         = IF n \in Anchors THEN [memSplit         EXCEPT ![n] = [p \in Pods |-> 0]]      ELSE memSplit
         /\ bootGrantHistory' = IF n \in Anchors
                                THEN [bootGrantHistory EXCEPT ![n] = [p \in Pods |-> [e \in 1..MAX_EPOCH |-> 0]]]
                                ELSE bootGrantHistory
         /\ eorSynced'        = IF n \in Anchors THEN [eorSynced        EXCEPT ![n] = FALSE] ELSE eorSynced
         /\ bootGen'          = IF n \in Anchors THEN [bootGen          EXCEPT ![n] = bootGen[n] + 1] ELSE bootGen
         /\ bootCooldown'     = IF n \in Anchors THEN [bootCooldown     EXCEPT ![n] = BOOT_COOLDOWN] ELSE bootCooldown
    /\ UNCHANGED <<isolated, drained, jittered, drainCount, crashCount, partitionCount, jitterCount,
                   locVars, leaseElapsed, fenceTimer, inHold, holdElapsed>>

\* -------------------------------------------------------------------------
\* Action 11: Global Bounded Relative Time Tick
\* -------------------------------------------------------------------------
FenceOverdue ==
    \E n \in Nodes, p \in Pods :
        alive[n] /\ (
            (localPhase[n][p] \in {PH_STARTING, PH_RUNNING} /\ ~LeaseQuorum(n, p)
             /\ (drained[n] \/ leaseElapsed[n][p] >= StopDeadline))
            \/ (localPhase[n][p] = PH_FENCING /\ fenceTimer[n][p] = 0)
        )

GrantRevokeUnseen ==
    \E o \in Nodes, p \in Pods :
        alive[o] /\ (localPhase[o][p] # PH_STOPPED \/ myClaimEpoch[o][p] > 0)
        /\ LET targetEp == IF localPhase[o][p] # PH_STOPPED THEN localEpoch[o][p] ELSE myClaimEpoch[o][p]
           IN \E a \in (reachable[o] \cap Anchors) \ {o} :
                 /\ ribGrt[o][a][p][1] = o /\ ribGrt[o][a][p][2] >= targetEp
                 /\ (advGrt[a][p][1] # o \/ advGrt[a][p][2] < targetEp)

PeerHelloUnseen ==
    \E a \in Anchors :
        AnchorVotingReady(a)
        /\ \E q \in reachable[a] \ {a} :
              alive[q] /\ advHost[q][1] # HOST_NONE /\ ribHost[a][q][1] = HOST_NONE

Tick ==
    /\ ~FenceOverdue
    /\ ~GrantRevokeUnseen
    /\ ~PeerHelloUnseen
    /\ ( (\E n \in Nodes, p \in Pods :
            alive[n] /\ localPhase[n][p] \in {PH_STARTING, PH_RUNNING}
            /\ ~LeaseQuorum(n, p) /\ leaseElapsed[n][p] < StopDeadline)
         \/ (\E n \in Nodes, p \in Pods :
            alive[n] /\ localPhase[n][p] = PH_FENCING /\ fenceTimer[n][p] > 0)
         \/ (\E a \in Anchors, p \in Pods :
            alive[a] /\ inHold[a][p] /\ holdElapsed[a][p] < TAKEOVER_HOLD)
         \/ (\E a \in Anchors : alive[a] /\ bootCooldown[a] > 0) )
    /\ leaseElapsed' = [n \in Nodes |-> [p \in Pods |->
                          IF alive[n] /\ localPhase[n][p] \in {PH_STARTING, PH_RUNNING}
                             /\ ~LeaseQuorum(n, p) /\ leaseElapsed[n][p] < StopDeadline
                          THEN leaseElapsed[n][p] + 1 ELSE leaseElapsed[n][p]]]
    /\ fenceTimer'   = [n \in Nodes |-> [p \in Pods |->
                          IF alive[n] /\ localPhase[n][p] = PH_FENCING /\ fenceTimer[n][p] > 0
                          THEN fenceTimer[n][p] - 1 ELSE fenceTimer[n][p]]]
    /\ holdElapsed'  = [a \in Anchors |-> [p \in Pods |->
                          IF alive[a] /\ inHold[a][p] /\ holdElapsed[a][p] < TAKEOVER_HOLD
                          THEN holdElapsed[a][p] + 1 ELSE holdElapsed[a][p]]]
    /\ bootCooldown' = [a \in Anchors |->
                          IF alive[a] /\ bootCooldown[a] > 0
                          THEN bootCooldown[a] - 1 ELSE bootCooldown[a]]
    /\ UNCHANGED <<physVars, advVars, memVars, ribVars, locVars, inHold>>

\* -------------------------------------------------------------------------
\* Action 12: QuiescentDone (healthy converged terminal state; FALSE if any
\*            pod is unowned/deadlocked, or any node is down/drained/jittered)
\* -------------------------------------------------------------------------
QuiescentDone ==
    /\ BothPodsRunning
    /\ \A n \in Nodes : alive[n] /\ ~drained[n] /\ ~jittered[n]
    /\ \A n \in Nodes, p \in Pods : n \in InstalledOn[p] => advPod[n][p][1]
    /\ isolated = {}
    /\ \A a \in Anchors : eorSynced[a] /\ bootCooldown[a] = 0
    /\ \A x, y \in Nodes : y \in reachable[x]
    /\ ClusterRibConverged
    /\ \A n \in Nodes, p \in Pods : myClaimEpoch[n][p] = 0
    /\ \A a \in Anchors, p \in Pods : ~inHold[a][p]
    /\ UNCHANGED vars

\* -------------------------------------------------------------------------
\* Next-State Relation, Fairness & Spec
\* -------------------------------------------------------------------------
Next ==
    \/ \E n \in Nodes :
         \/ ReconcileNode(n)
         \/ ReconcileStartFence(n)
         \/ BgpSyncObserver(n)
         \/ BgpSyncHost(n)
         \/ \E s \in Nodes : BgpSyncOnePeer(n, s)
         \/ DrainNode(n)
         \/ UndrainNode(n)
         \/ CapacityJitter(n)
         \/ CapacityRestore(n)
         \/ PartitionIsolate(n)
         \/ HostCrash(n)
         \/ HostRecover(n)
         \/ \E p \in Pods :
              \/ PodStartComplete(n, p)
              \/ FinishFence(n, p)
    \/ \E p \in Pods : AnnounceEligible(p)
    \/ \E a \in Anchors : AnchorDoEor(a)
    \/ HealNetwork
    \/ Tick
    \/ QuiescentDone

\* Sound weak fairness over non-stuttering Next steps: QuiescentDone has
\* UNCHANGED vars so <<Next>>_vars excludes it; every finite-fault trace must
\* keep making progress until no non-stuttering action remains (which must be
\* QuiescentDone, otherwise CHECK_DEADLOCK & EventuallyBothPodsOwned fail).
Fairness == WF_vars(Next)

Spec == Init /\ [][Next]_vars /\ Fairness

\* -------------------------------------------------------------------------
\* Safety Invariants
\* -------------------------------------------------------------------------
TypeOK ==
    /\ alive \in [Nodes -> BOOLEAN]
    /\ reachable \in [Nodes -> SUBSET Nodes]
    /\ isolated \subseteq Nodes
    /\ drained \in [Nodes -> BOOLEAN]
    /\ jittered \in [Nodes -> BOOLEAN]
    /\ drainCount \in 0..MAX_DRAINS
    /\ crashCount \in 0..MAX_CRASHES
    /\ partitionCount \in 0..MAX_PARTITIONS
    /\ jitterCount \in 0..MAX_JITTER
    /\ DOMAIN advHost = Nodes
    /\ \A n \in Nodes : advHost[n] \in HostDomain
    /\ DOMAIN advPod = Nodes
    /\ \A n \in Nodes : DOMAIN advPod[n] = Pods /\ \A p \in Pods : advPod[n][p] \in PodDomain
    /\ DOMAIN advGrt = Anchors
    /\ \A a \in Anchors : DOMAIN advGrt[a] = Pods /\ \A p \in Pods : advGrt[a][p] \in GrtDomain
    /\ DOMAIN memGrant = Anchors
    /\ \A a \in Anchors : DOMAIN memGrant[a] = Pods /\ \A p \in Pods : memGrant[a][p] \in MemDomain
    /\ DOMAIN memSplit = Anchors
    /\ \A a \in Anchors : DOMAIN memSplit[a] = Pods /\ \A p \in Pods : memSplit[a][p] \in Epochs
    /\ DOMAIN bootGrantHistory = Anchors
    /\ \A a \in Anchors : DOMAIN bootGrantHistory[a] = Pods /\ \A p \in Pods :
         DOMAIN bootGrantHistory[a][p] = 1..MAX_EPOCH /\ \A e \in 1..MAX_EPOCH : bootGrantHistory[a][p][e] \in ({0} \cup Nodes)
    /\ bootGen \in [Anchors -> 0..MAX_CRASHES]
    /\ eorSynced \in [Anchors -> BOOLEAN]
    /\ DOMAIN localPhase = Nodes
    /\ \A n \in Nodes : DOMAIN localPhase[n] = Pods /\ \A p \in Pods : localPhase[n][p] \in MultiPodPhases
    /\ DOMAIN localEpoch = Nodes
    /\ \A n \in Nodes : DOMAIN localEpoch[n] = Pods /\ \A p \in Pods : localEpoch[n][p] \in Epochs
    /\ DOMAIN myClaimEpoch = Nodes
    /\ \A n \in Nodes : DOMAIN myClaimEpoch[n] = Pods /\ \A p \in Pods : myClaimEpoch[n][p] \in Epochs
    /\ DOMAIN leaseElapsed = Nodes
    /\ \A n \in Nodes : DOMAIN leaseElapsed[n] = Pods /\ \A p \in Pods : leaseElapsed[n][p] \in 0..StopDeadline
    /\ DOMAIN fenceTimer = Nodes
    /\ \A n \in Nodes : DOMAIN fenceTimer[n] = Pods /\ \A p \in Pods : fenceTimer[n][p] \in 0..FENCE_TIME
    /\ DOMAIN inHold = Anchors
    /\ \A a \in Anchors : DOMAIN inHold[a] = Pods /\ \A p \in Pods : inHold[a][p] \in BOOLEAN
    /\ DOMAIN holdElapsed = Anchors
    /\ \A a \in Anchors : DOMAIN holdElapsed[a] = Pods /\ \A p \in Pods : holdElapsed[a][p] \in 0..TAKEOVER_HOLD
    /\ bootCooldown \in [Anchors -> 0..BOOT_COOLDOWN]

AtMostOneRunningOwnerPerPod ==
    \A p \in Pods, n1, n2 \in Nodes :
        (localPhase[n1][p] \in RunningPhases /\ localPhase[n2][p] \in RunningPhases)
        => n1 = n2

AtMostOneExclusiveOwnerPerPod ==
    \A p \in Pods, n1, n2 \in Nodes :
        (localPhase[n1][p] # PH_STOPPED /\ localPhase[n2][p] # PH_STOPPED)
        => n1 = n2

AntiAffinityRespected ==
    \A n \in Nodes, p1, p2 \in Pods :
        (p2 \in PodConflicts[p1] /\ localPhase[n][p1] # PH_STOPPED)
        => localPhase[n][p2] = PH_STOPPED

CapacityRespected ==
    \A n \in Nodes :
        LET activePods == { p \in Pods : localPhase[n][p] # PH_STOPPED }
        IN /\ SumOver(activePods, PodMem) <= HostMaxMem[n]
           /\ SumOver(activePods, PodCpu) <= HostMaxCpu[n]

EligibilityRespected ==
    \A n \in Nodes, p \in Pods :
        localPhase[n][p] # PH_STOPPED
        => (n \in InstalledOn[p] /\ ~drained[n])

\* -------------------------------------------------------------------------
\* Action & Temporal Properties
\* -------------------------------------------------------------------------
SingleGrantPerAnchorPerBootEpochPerPod ==
    [][ \A a \in Anchors, p \in Pods :
          (alive[a] /\ alive'[a] /\ bootGen'[a] = bootGen[a]) => (
            /\ memGrant'[a][p][2] >= memGrant[a][p][2]
            /\ (memGrant'[a][p][2] = memGrant[a][p][2] => memGrant'[a][p][1] = memGrant[a][p][1])
            /\ \A e \in 1..MAX_EPOCH :
                 bootGrantHistory[a][p][e] # 0
                 => bootGrantHistory'[a][p][e] = bootGrantHistory[a][p][e]
          )
      ]_vars

PromoteRespectsCapacity ==
    [][ \A n \in Nodes, p \in Pods :
          (localPhase[n][p] = PH_STOPPED /\ localPhase'[n][p] # PH_STOPPED)
          => LET nowActive == { k \in Pods : localPhase'[n][k] # PH_STOPPED }
             IN /\ SumOver(nowActive, PodMem) <= advHost[n][2]
                /\ SumOver(nowActive, PodCpu) <= HostMaxCpu[n]
      ]_vars

RunningPodNeverKilledByJitter ==
    [][ \A n \in Nodes, p \in Pods :
          (alive[n] /\ alive'[n] /\ ~drained[n] /\ ~drained'[n]
           /\ LeaseQuorum(n, p) /\ localPhase[n][p] \in {PH_STARTING, PH_RUNNING})
          => localPhase'[n][p] \in {PH_STARTING, PH_RUNNING}
      ]_vars

EventuallyBothPodsOwned ==
    \A p \in Pods : <>[](\E n \in Nodes : alive[n] /\ localPhase[n][p] = PH_RUNNING)

=============================================================================
