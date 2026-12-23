-------------------------- MODULE PodMeshV04Hybrid --------------------------
(***************************************************************************)
(* systemd-pod v0.4 Option A: Hybrid Causal + Single Fencing Inequality    *)
(*                                                                         *)
(* Eliminates 4 of the 5 v0.3.9 timers (INTENT_MS, VOLUNTARY_HANDOVER_     *)
(* HOLD_MS, GR_STALEPATH_SEC, and split-vote/election timers) and          *)
(* structurally prevents all 8 v0.3.9 bugs:                                *)
(*   - Bug1 (split-grant deadlock): monotonic epoch ballot + STRICT 3-way  *)
(*     split witness SPLIT_VOID(e) (0 ms ONLY when |{s0,s1,s2}| = 3; any   *)
(*     2-anchor split with 3rd offline withdraws grants and waits full     *)
(*     TAKEOVER_HOLD unless both slots emit RELEASED(e)).                  *)
(*   - Bug2 (stale-grant failover deadlock): anchors advance e' > e on     *)
(*     RELEASED(e), SPLIT_VOID(e), or TAKEOVER_HOLD without waiting for    *)
(*     valid_claimants to go empty.                                        *)
(*   - Bug3 (stale-grant false promotion): claimants request fresh         *)
(*     claimEpoch = 1 + MaxEpochSeen(n), only accept grants with           *)
(*     e >= claimEpoch and e > advReleased; stopped/rebooted hosts release *)
(*     stale self-grants.                                                  *)
(*   - Bug4 (new-pod quorum gate): removed completely (1/2-host pods work  *)
(*     whenever a 2-of-3 anchor quorum is live).                           *)
(*   - Bug5 (GR stale-path + lease > takeover_hold): BGP GR stale-path is  *)
(*     disabled on SAFI 133. Full MeshProtocol.lean timing inequality:     *)
(*       (BGP_HOLD + TRANSIT_DELAY + RECONCILE_LAG) * dMin * dMax          *)
(*       + (LEASE + FENCE_STOP) * D * dMax < TAKEOVER_HOLD * D * dMin      *)
(*     In scaled abstract ticks:                                           *)
(*       DETECT_LAG + LEASE_TIME + FENCE_TIME < TAKEOVER_HOLD              *)
(*     Plus grant-backed 2-of-3 quorum (LeaseQuorum) closes non-transitive *)
(*     partial-link ISL splits (#33): an owner running at epoch e keeps    *)
(*     its lease ONLY while >= 2 anchors actively advertise (self, >= e).  *)
(*     Anchor TAKEOVER_HOLD starts ONLY when CLAIM_GRANT(slot, e) is       *)
(*     withdrawn (after optional GRANT_PIN_GRACE for hitless pod-bgp       *)
(*     restart: 0 = Option 3b immediate revoke; >0 = Option 3a pin grace). *)
(*   - Bug6 (grant key collision): NLRI-encoded epoch (distinct prefixes)  *)
(*     and monotonic observer RIB update (never regresses grant/splitVoid).*)
(*   - Bug7 (orphaned OWNED_RUNNING on drain/evict during WAKING/STARTING):*)
(*     all non-STOPPED phases stop cleanly and emit RELEASED(e); stale     *)
(*     RELEASED(e_old) is withdrawn once all anchors advance past e_old.   *)
(*   - Bug8 (lazy pod auto-unevict ping-pong): causal auto-unevict clears  *)
(*     VETOED(e_evict) upon observing peer READY(e' > e_evict), OR peer    *)
(*     OWNED_PAUSED(e' > e_evict) ONLY when evicted while PAUSED (Fix C).  *)
(*                                                                         *)
(* Stateless anchor reboot & per-boot cooldown (v0.4.0 / v0.4.1):          *)
(*   - All anchor vote state (memGrant, memSplit) lives ONLY in ephemeral  *)
(*     /run tmpfs (no /var/lib durable store) and is WIPED on HostCrash /  *)
(*     HostRecover (along with owned/released/evict state).                *)
(*   - On HostRecover(a), anchor a sets eorSynced[a] := FALSE, arms a      *)
(*     per-boot cooldown bootCooldown[a] := BOOT_COOLDOWN (default =       *)
(*     TAKEOVER_HOLD > DETECT_LAG + LEASE_TIME + FENCE_TIME), and bumps    *)
(*     bootGen[a]. bootCooldown[a] ticks down unconditionally for every    *)
(*     alive anchor (even while ~RawQuorum).                               *)
(*   - Anchor voting gate: AnchorVotingReady(a) <=> a \in Anchors /\       *)
(*     alive[a] /\ eorSynced[a] /\ bootCooldown[a] = 0. During cooldown,   *)
(*     a still advertises HOST_CAPACITY(READY)/ELIGIBLE and runs Pass 0/1, *)
(*     unrelease GC, and stale-self RELEASED(e), while blocking ALL        *)
(*     AnchorDo* voting and anchor ClaimPod.                               *)
(*   - Fix B (1-peer-anchor EOR + fallback): AnchorDoEorPeer(a, p) sets    *)
(*     eorSynced[a] := TRUE after syncing any single reachable peer anchor *)
(*     p; AnchorDoEorFallback(a) sets eorSynced[a] := TRUE once            *)
(*     bootCooldown[a] = 0 (matching eor_sync_window_ms >= takeover_hold). *)
(*   - v0.4.1 rolling-reboot grant adoption (AnchorDoAdoptActiveOwner):    *)
(*     once AnchorVotingReady(a) holds, if an active non-drained,          *)
(*     non-vetoed, non-released owner w at ownEp > 0 already holds a       *)
(*     2-of-3 live CLAIM_GRANT(w, ownEp) majority (HasExactGrantMajority), *)
(*     gEpoch < ownEp, ownEp > maxSpl, and no live anchor advertises a     *)
(*     grant > ownEp, anchor a adopts (w, ownEp), restoring 3-of-3         *)
(*     redundancy across rolling anchor reboots without fencing healthy    *)
(*     running pods.                                                       *)
(*   - v0.4.1 epoch-reset-resilient auto-unevict & stale RELEASED GC:      *)
(*     EvictPod records evictWasOwner[n] = TRUE; CausalAutoUnevict clears  *)
(*     eviction on peer W_READY(e') (or W_PAUSED(e') when evictPaused[n])  *)
(*     when e' > evictEpoch[n] OR (evictWasOwner[n] /\                     *)
(*     HasExactGrantMajority(n, h, e')). Stale RELEASED(e_old) is GC'd     *)
(*     once all 3 anchors are live and each holds a grant > e_old OR a     *)
(*     live grant (ep > 0) for a different host != n.                      *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Nodes,              \* Ordered set of integer host IDs (e.g. 1..4)
    Anchors,            \* Root anchor triad T_0 \subseteq Nodes (3 anchors)
    InstalledOn,        \* SUBSET Nodes where the pod unit is installed
    PodStartup,         \* "active" or "sleep" (lazy pod)
    DETECT_LAG,         \* Scaled (BGP_HOLD + TRANSIT_DELAY + RECONCILE_LAG) ticks (>= 0)
    LEASE_TIME,         \* Owner quorum lease ticks (>= 1)
    FENCE_TIME,         \* Owner self-fence SIGKILL ticks (>= 1)
    TAKEOVER_HOLD,      \* Hold-down timer (safe iff > DETECT_LAG + LEASE_TIME + FENCE_TIME)
    BOOT_COOLDOWN,      \* Per-boot stateless anchor cooldown ticks (default = TAKEOVER_HOLD)
    GRANT_PIN_GRACE,    \* Option 3a (>0) vs 3b (0): pin CLAIM_GRANT briefly on peer down
    MAX_EPOCH,          \* Monotonic epoch bound for finite model checking
    MAX_PARTITIONS,     \* Fault budget: symmetric + partial-link partitions
    MAX_CRASHES,        \* Fault budget: host crashes
    MAX_EVICTS,         \* Fault budget: voluntary evictions
    MAX_DRAINS,         \* Fault budget: node drains
    MAX_TOTAL_FAULTS,   \* Combined budget: partitions + crashes + evicts + drains
    MAX_LAZY_CYCLES,    \* Bound on idle-sleep cycles (0 if PodStartup = "active")
    FAULTS_AFTER_OWNED, \* TRUE: inject faults on PAUSED/WAKING/READY (FALSE: any state)
    ASYNC_BOOT,         \* TRUE: cold-boot with un-propagated ELIGIBLE (enables 3-way split!)
    ALLOW_LINK_PARTITION,\* TRUE: include partial-link PartitionLink(u, v) (#33)
    INIT_SPLIT3,        \* TRUE: start directly at reachable 3-way split (A1:1, A2:2, A3:3 in e=1)
    ALLOW_PARTIAL_EOR   \* TRUE: Fix B 1-peer EOR even when 2nd peer is reachable & unsynced

ASSUME /\ Anchors \subseteq Nodes
       /\ Cardinality(Anchors) = 3
       /\ InstalledOn \subseteq Nodes
       /\ InstalledOn # {}
       /\ PodStartup \in {"active", "sleep"}
       /\ DETECT_LAG >= 0
       /\ LEASE_TIME >= 1
       /\ FENCE_TIME >= 1
       /\ TAKEOVER_HOLD >= 1
       /\ BOOT_COOLDOWN >= 0
       /\ GRANT_PIN_GRACE >= 0
       /\ MAX_EPOCH >= 2
       /\ MAX_TOTAL_FAULTS >= 0
       /\ FAULTS_AFTER_OWNED \in BOOLEAN
       /\ ASYNC_BOOT \in BOOLEAN
       /\ ALLOW_LINK_PARTITION \in BOOLEAN
       /\ INIT_SPLIT3 \in BOOLEAN
       /\ ALLOW_PARTIAL_EOR \in BOOLEAN
       /\ INIT_SPLIT3 => (InstalledOn = Anchors /\ Anchors = Nodes)

\* Combined owner stop deadline after losing 2-of-3 grant-backed lease
StopDeadline == DETECT_LAG + LEASE_TIME

\* -------------------------------------------------------------------------
\* Encodings (compact tuples for fast TLC hashing)
\* -------------------------------------------------------------------------
HOST_NONE    == "NONE"
HOST_READY   == "READY"
HOST_STOPPED == "STOPPED"
HostStates   == {HOST_NONE, HOST_READY, HOST_STOPPED}

W_NONE        == "NONE"
W_PAUSED      == "OWNED_PAUSED"
W_WAKING      == "WAKING"
W_RUNNING     == "OWNED_RUNNING"
W_READY       == "READY"
OwnWireStates == {W_NONE, W_PAUSED, W_WAKING, W_RUNNING, W_READY}

PH_STOPPED  == "STOPPED"
PH_STARTING == "STARTING"
PH_PAUSED   == "PAUSED"
PH_WAKING   == "WAKING"
PH_RUNNING  == "RUNNING"
PH_READY    == "READY"
PH_STOPPING == "STOPPING"
PH_FENCING  == "FENCING"
AllPhases   == {
    PH_STOPPED, PH_STARTING, PH_PAUSED, PH_WAKING,
    PH_RUNNING, PH_READY, PH_STOPPING, PH_FENCING
}
ActiveContainerPhases == {
    PH_STARTING, PH_WAKING, PH_RUNNING, PH_READY, PH_STOPPING, PH_FENCING
}

Epochs == 0..MAX_EPOCH
\* Packed wire tuples:
\*   Peer:  <<hostState, eligible, vetoEpoch, claimEpoch>>
\*   Own:   <<ownState, ownEpoch, releasedEpoch>>
\*   Grant: <<grantedSlot, grantEpoch, splitVoidEpoch>>
NO_PEER == <<HOST_NONE, FALSE, 0, 0>>
NO_OWN  == <<W_NONE, 0, 0>>
NO_GRT  == <<0, 0, 0>>
NO_MEM  == <<0, 0>>

PeerDomain == HostStates \X BOOLEAN \X Epochs \X Epochs
OwnDomain  == OwnWireStates \X Epochs \X Epochs
GrtDomain  == ({0} \cup Nodes) \X Epochs \X Epochs
MemDomain  == ({0} \cup Nodes) \X Epochs

\* -------------------------------------------------------------------------
\* Pure helpers (shallow, zero chained LET DAGs)
\* -------------------------------------------------------------------------
Max(a, b) == IF a >= b THEN a ELSE b
MinInt(S) == CHOOSE x \in S : \A y \in S : x <= y
MaxInt(S) == CHOOSE x \in S : \A y \in S : x >= y

\* -------------------------------------------------------------------------
\* State variables (2-channel async RIB: Pod snapshot + monotonic Grant)
\* -------------------------------------------------------------------------
VARIABLES
    \* Physical / network / fault budgets
    alive,            \* [Nodes -> BOOLEAN]
    reachable,        \* [Nodes -> SUBSET Nodes] (bidirectional TCP/BGP links)
    isolated,         \* SUBSET Nodes currently isolated by PartitionIsolate (persists across peer reboots)
    partitionCount,   \* 0..MAX_PARTITIONS
    crashCount,       \* 0..MAX_CRASHES
    evictCount,       \* 0..MAX_EVICTS
    drainCount,       \* 0..MAX_DRAINS
    lazyCount,        \* 0..MAX_LAZY_CYCLES

    \* Originated local SAFI 133 advertisements
    advPeer,          \* [Nodes -> PeerDomain]  <<host, elig, vetoEp, claimEp>>
    advOwn,           \* [Nodes -> OwnDomain]   <<ownSt, ownEp, relEp>>
    advGrt,           \* [Nodes -> GrtDomain]   <<slot, ep, splitVoid>>

    \* Ephemeral /run tmpfs anchor state (WIPED on HostCrash/HostRecover;
    \* survives in-boot quorum loss / partition)
    memGrant,         \* [Anchors -> MemDomain] <<slot, ep>> in current boot
    memSplit,         \* [Anchors -> Epochs]    splitVoid in current boot
    bootGrantHistory, \* [Anchors -> [1..MAX_EPOCH -> ({0} \cup Nodes)]] current boot
    eorSynced,        \* [Anchors -> BOOLEAN]   (FALSE after reboot until EOR synced)
    bootGen,          \* [Anchors -> 0..MAX_CRASHES] per-anchor boot generation counter

    \* Asynchronous per-observer BGP/BMP RIB views (self-view updated sync)
    ribPeer,          \* [Nodes -> [Nodes -> PeerDomain]]
    ribOwn,           \* [Nodes -> [Nodes -> OwnDomain]]
    ribGrt,           \* [Nodes -> [Nodes -> GrtDomain]]

    \* Local host / systemd / container execution state
    drained,          \* [Nodes -> BOOLEAN]
    masked,           \* [Nodes -> BOOLEAN]
    autoUnevict,      \* [Nodes -> BOOLEAN]
    evictEpoch,       \* [Nodes -> Epochs]
    evictPaused,      \* [Nodes -> BOOLEAN] (Fix C: TRUE iff evicted while PH_PAUSED)
    evictWasOwner,    \* [Nodes -> BOOLEAN] (v0.4.1: TRUE iff evicted while active owner on n)
    localPhase,       \* [Nodes -> AllPhases]
    localEpoch,       \* [Nodes -> Epochs]
    myClaimEpoch,     \* [Nodes -> Epochs]

    \* Reconciler timer state (single fencing inequality + boot cooldown + optional pin grace)
    quorumActive,     \* [Nodes -> BOOLEAN]
    leaseElapsed,     \* [Nodes -> 0..StopDeadline]
    fenceTimer,       \* [Nodes -> 0..FENCE_TIME]
    pinElapsed,       \* [Anchors -> 0..GRANT_PIN_GRACE]
    inHold,           \* [Anchors -> BOOLEAN]  (starts ONLY when CLAIM_GRANT withdrawn)
    holdElapsed,      \* [Anchors -> 0..TAKEOVER_HOLD]
    bootCooldown      \* [Anchors -> 0..BOOT_COOLDOWN] (Fix A: per-boot anchor cooldown)

physVars == <<alive, reachable, isolated, partitionCount, crashCount, evictCount, drainCount, lazyCount>>
advVars  == <<advPeer, advOwn, advGrt>>
memVars  == <<memGrant, memSplit, bootGrantHistory, eorSynced, bootGen>>
ribVars  == <<ribPeer, ribOwn, ribGrt>>
locVars  == <<drained, masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner, localPhase, localEpoch, myClaimEpoch>>
tmrVars  == <<quorumActive, leaseElapsed, fenceTimer, pinElapsed, inHold, holdElapsed, bootCooldown>>
vars     == <<physVars, advVars, memVars, ribVars, locVars, tmrVars>>

TotalFaults == partitionCount + crashCount + evictCount + drainCount

\* -------------------------------------------------------------------------
\* View helper operators (fast recursive folds)
\* -------------------------------------------------------------------------
AnchorVotingReady(a) ==
    a \in Anchors /\ alive[a] /\ eorSynced[a] /\ bootCooldown[a] = 0

LiveAnchorCount(o) ==
    Cardinality({ a \in Anchors : ribPeer[o][a][1] # HOST_NONE })

RawQuorum(o) ==
    /\ ribPeer[o][o][1] # HOST_NONE
    /\ 2 * LiveAnchorCount(o) > 3

HasExactGrantMajority(o, h, e) ==
    e > 0 /\ 2 * Cardinality({ a \in Anchors :
        ribPeer[o][a][1] # HOST_NONE /\ ribGrt[o][a][1] = h /\ ribGrt[o][a][2] = e }) > 3

HasGrantMajorityFor(n, e) ==
    HasExactGrantMajority(n, n, e)

\* Grant-backed 2-of-3 quorum lease (Catch 2 & #33):
\* While owning a pod at epoch e, >= 2 live anchors must actively advertise (self, >= e).
HasGrantMajorityGe(n, e) ==
    e > 0 /\ 2 * Cardinality({ a \in Anchors :
        ribPeer[n][a][1] # HOST_NONE /\ ribGrt[n][a][1] = n /\ ribGrt[n][a][2] >= e }) > 3

LeaseQuorum(n) ==
    /\ RawQuorum(n)
    /\ (localPhase[n] = PH_STOPPED \/ HasGrantMajorityGe(n, localEpoch[n]))

RECURSIVE MaxNodeEpoch(_, _)
MaxNodeEpoch(o, S) ==
    IF S = {} THEN 0
    ELSE LET h == CHOOSE x \in S : TRUE
             p == ribPeer[o][h]
             w == ribOwn[o][h]
             g == ribGrt[o][h]
             m == Max(Max(p[3], p[4]), Max(Max(w[2], w[3]), Max(g[2], g[3])))
         IN Max(m, MaxNodeEpoch(o, S \ {h}))

MaxEpochSeen(o) ==
    Max(MaxNodeEpoch(o, Nodes),
        Max(Max(advOwn[o][3], Max(localEpoch[o], myClaimEpoch[o])),
            IF o \in Anchors THEN Max(memGrant[o][2], memSplit[o]) ELSE 0))

RECURSIVE MaxSplitIn(_, _)
MaxSplitIn(o, S) ==
    IF S = {} THEN 0
    ELSE LET a == CHOOSE x \in S : TRUE
         IN Max(ribGrt[o][a][3], MaxSplitIn(o, S \ {a}))

MaxSplitVoidSeen(o) ==
    Max(MaxSplitIn(o, Anchors), IF o \in Anchors THEN memSplit[o] ELSE 0)

HasObservedOwner(o) ==
    \E h \in Nodes :
        /\ ribPeer[o][h][1] # HOST_NONE
        /\ ribOwn[o][h][1] # W_NONE
        /\ ribOwn[o][h][2] > 0
        /\ ribOwn[o][h][3] < ribOwn[o][h][2]

AnchorSeesActiveOwner(a, gEpoch) ==
    \E h \in Nodes :
        /\ ribPeer[a][h][1] # HOST_NONE
        /\ ribOwn[a][h][1] # W_NONE
        /\ ribOwn[a][h][2] >= gEpoch
        /\ ribOwn[a][h][3] < ribOwn[a][h][2]

EligibleLiveHosts(o) ==
    { h \in InstalledOn :
        ribPeer[o][h][1] = HOST_READY /\ ribPeer[o][h][2] /\ ribPeer[o][h][3] = 0 }

ValidClaimants(o) ==
    { h \in InstalledOn :
        /\ ribPeer[o][h][1] = HOST_READY
        /\ ribPeer[o][h][2]
        /\ ribPeer[o][h][3] = 0
        /\ ribPeer[o][h][4] > 0
        /\ ribOwn[o][h][3] < ribPeer[o][h][4] }

\* STRICT 3-way split witness (Catch 1): ALL 3 anchors voted in e for 3 DISTINCT slots!
ThreeWaySplitObserved(a, e) ==
    /\ e > 0
    /\ \A x \in Anchors : ribGrt[a][x][2] = e /\ ribGrt[a][x][1] > 0
    /\ \A x, y \in Anchors : x # y => ribGrt[a][x][1] # ribGrt[a][y][1]

\* 2-anchor conflict in gEpoch (3rd anchor offline/unseen -> NOT a 3-way split!)
TwoWaySplitObserved(a, gSlot, gEpoch) ==
    /\ gSlot > 0 /\ gEpoch > 0
    /\ ~ThreeWaySplitObserved(a, gEpoch)
    /\ \E b \in Anchors \ {a} :
         ribGrt[a][b][2] = gEpoch /\ ribGrt[a][b][1] > 0 /\ ribGrt[a][b][1] # gSlot

\* True when every conflicting slot in gEpoch has emitted RELEASED(gEpoch)
AllSplitSlotsReleased(a, gSlot, gEpoch) ==
    /\ ribOwn[a][gSlot][3] >= gEpoch
    /\ \A b \in Anchors \ {a} :
         (ribGrt[a][b][2] = gEpoch /\ ribGrt[a][b][1] > 0)
         => ribOwn[a][ribGrt[a][b][1]][3] >= gEpoch

\* True when an anchor must finish withdrawing / pinning before Tick advances
PinOverdue ==
    \E a \in Anchors :
        LET gs == memGrant[a][1]
            ge == memGrant[a][2]
        IN /\ AnchorVotingReady(a) /\ RawQuorum(a) /\ localPhase[a] # PH_FENCING
           /\ ~AnchorSeesActiveOwner(a, ge) /\ ~inHold[a]
           /\ gs > 0 /\ advGrt[a] # NO_GRT
           /\ ribOwn[a][gs][3] < ge
           /\ MaxSplitVoidSeen(a) < ge
           /\ ribPeer[a][gs][1] = HOST_NONE
           /\ pinElapsed[a] >= GRANT_PIN_GRACE

FenceOverdue ==
    \E n \in Nodes :
        alive[n] /\ ~LeaseQuorum(n) /\ (
            (quorumActive[n] /\ leaseElapsed[n] >= StopDeadline)
            \/ (localPhase[n] = PH_FENCING /\ fenceTimer[n] = 0)
            \/ (~quorumActive[n] /\ localPhase[n] \notin {PH_STOPPED, PH_FENCING})
        )

\* -------------------------------------------------------------------------
\* Initial state
\* -------------------------------------------------------------------------
Init ==
    /\ alive            = [n \in Nodes |-> TRUE]
    /\ reachable        = [n \in Nodes |-> Nodes]
    /\ isolated         = {}
    /\ partitionCount   = 0
    /\ crashCount       = 0
    /\ evictCount       = 0
    /\ drainCount       = 0
    /\ lazyCount        = 0

    /\ advPeer          = [n \in Nodes |-> <<HOST_READY, (n \in InstalledOn), 0, IF INIT_SPLIT3 THEN 1 ELSE 0>>]
    /\ advOwn           = [n \in Nodes |-> NO_OWN]
    /\ advGrt           = [n \in Nodes |-> IF INIT_SPLIT3 /\ n \in Anchors THEN <<n, 1, 0>> ELSE NO_GRT]

    /\ memGrant         = [a \in Anchors |-> IF INIT_SPLIT3 THEN <<a, 1>> ELSE NO_MEM]
    /\ memSplit         = [a \in Anchors |-> 0]
    /\ bootGrantHistory = [a \in Anchors |-> [e \in 1..MAX_EPOCH |-> IF INIT_SPLIT3 /\ e = 1 THEN a ELSE 0]]
    /\ eorSynced        = [a \in Anchors |-> TRUE]
    /\ bootGen          = [a \in Anchors |-> 0]

    /\ ribPeer          = [o \in Nodes |-> [s \in Nodes |->
                             <<HOST_READY,
                               (s \in InstalledOn /\ (INIT_SPLIT3 \/ ~ASYNC_BOOT \/ o = s)),
                               0,
                               IF INIT_SPLIT3 THEN 1 ELSE 0>>]]
    /\ ribOwn           = [o \in Nodes |-> [s \in Nodes |-> NO_OWN]]
    /\ ribGrt           = [o \in Nodes |-> [s \in Nodes |->
                             IF INIT_SPLIT3 /\ s \in Anchors THEN <<s, 1, 0>> ELSE NO_GRT]]

    /\ drained          = [n \in Nodes |-> FALSE]
    /\ masked           = [n \in Nodes |-> FALSE]
    /\ autoUnevict      = [n \in Nodes |-> FALSE]
    /\ evictEpoch       = [n \in Nodes |-> 0]
    /\ evictPaused      = [n \in Nodes |-> FALSE]
    /\ evictWasOwner    = [n \in Nodes |-> FALSE]
    /\ localPhase       = [n \in Nodes |-> PH_STOPPED]
    /\ localEpoch       = [n \in Nodes |-> 0]
    /\ myClaimEpoch     = [n \in Nodes |-> IF INIT_SPLIT3 THEN 1 ELSE 0]

    /\ quorumActive     = [n \in Nodes |-> TRUE]
    /\ leaseElapsed     = [n \in Nodes |-> 0]
    /\ fenceTimer       = [n \in Nodes |-> 0]
    /\ pinElapsed       = [a \in Anchors |-> 0]
    /\ inHold           = [a \in Anchors |-> FALSE]
    /\ holdElapsed      = [a \in Anchors |-> 0]
    /\ bootCooldown     = [a \in Anchors |-> 0]

\* -------------------------------------------------------------------------
\* Action 1: RefreshQuorum (grant-backed lease renewal)
\* -------------------------------------------------------------------------
RefreshQuorum(n) ==
    /\ alive[n]
    /\ LeaseQuorum(n)
    /\ (~quorumActive[n] \/ leaseElapsed[n] > 0)
    /\ quorumActive' = [quorumActive EXCEPT ![n] = TRUE]
    /\ leaseElapsed' = [leaseElapsed EXCEPT ![n] = 0]
    /\ UNCHANGED <<physVars, advVars, memVars, ribVars, locVars,
                   fenceTimer, pinElapsed, inHold, holdElapsed, bootCooldown>>

\* -------------------------------------------------------------------------
\* Action 2: ReconcileStartFence (grant-backed lease lost & StopDeadline expired)
\* -------------------------------------------------------------------------
ReconcileStartFence(n) ==
    /\ alive[n]
    /\ ~LeaseQuorum(n)
    /\ localPhase[n] # PH_FENCING
    /\ ( (~quorumActive[n] /\ localPhase[n] # PH_STOPPED)
         \/ (quorumActive[n] /\ (drained[n] \/ leaseElapsed[n] >= StopDeadline)) )
    /\ LET relEp == Max(advOwn[n][3], Max(myClaimEpoch[n],
                        IF localPhase[n] = PH_PAUSED THEN localEpoch[n] ELSE 0))
           keepF == localPhase[n] \in {PH_STARTING, PH_WAKING, PH_RUNNING, PH_READY, PH_STOPPING}
           newP  == IF keepF THEN PH_FENCING ELSE PH_STOPPED
           newLE == IF keepF THEN localEpoch[n] ELSE 0
           newO  == IF keepF THEN <<advOwn[n][1], advOwn[n][2], relEp>> ELSE <<W_NONE, 0, relEp>>
           newPr == <<advPeer[n][1], advPeer[n][2], advPeer[n][3], 0>>
       IN /\ quorumActive' = [quorumActive EXCEPT ![n] = FALSE]
          /\ myClaimEpoch' = [myClaimEpoch EXCEPT ![n] = 0]
          /\ advPeer'      = [advPeer      EXCEPT ![n] = newPr]
          /\ ribPeer'      = [ribPeer      EXCEPT ![n][n] = newPr]
          /\ advOwn'       = [advOwn       EXCEPT ![n] = newO]
          /\ ribOwn'       = [ribOwn       EXCEPT ![n][n] = newO]
          /\ advGrt'       = [advGrt       EXCEPT ![n] = NO_GRT]
          /\ ribGrt'       = [ribGrt       EXCEPT ![n][n] = NO_GRT]
          /\ localPhase'   = [localPhase   EXCEPT ![n] = newP]
          /\ localEpoch'   = [localEpoch   EXCEPT ![n] = newLE]
          /\ fenceTimer'   = [fenceTimer   EXCEPT ![n] = IF keepF THEN FENCE_TIME ELSE fenceTimer[n]]
          /\ pinElapsed'   = IF n \in Anchors THEN [pinElapsed EXCEPT ![n] = 0] ELSE pinElapsed
          /\ inHold'       = IF n \in Anchors THEN [inHold EXCEPT ![n] = FALSE] ELSE inHold
          /\ holdElapsed'  = IF n \in Anchors THEN [holdElapsed EXCEPT ![n] = 0] ELSE holdElapsed
    /\ UNCHANGED <<physVars, memVars, drained, masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner,
                   leaseElapsed, bootCooldown>>

\* -------------------------------------------------------------------------
\* Action 3: FinishFence (SIGKILL complete -> withdraw & emit RELEASED(e))
\* -------------------------------------------------------------------------
FinishFence(n) ==
    /\ alive[n]
    /\ localPhase[n] = PH_FENCING
    /\ fenceTimer[n] = 0
    /\ LET newO == <<W_NONE, 0, Max(advOwn[n][3], localEpoch[n])>>
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_STOPPED]
          /\ localEpoch' = [localEpoch EXCEPT ![n] = 0]
          /\ advOwn'     = [advOwn     EXCEPT ![n] = newO]
          /\ ribOwn'     = [ribOwn     EXCEPT ![n][n] = newO]
    /\ UNCHANGED <<physVars, advPeer, advGrt, memVars, ribPeer, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner, myClaimEpoch, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 4a: AnchorDoEor (Fix B: 1-peer-anchor BMP EOR or fallback timeout)
\*            Runs in cmd_bmp before RawQuorum check (f65bdd1:6826-6831, 6968-6992).
\*            Sound POR: since AnchorVotingReady(a) requires bootCooldown[a] = 0
\*            and BgpSyncObserver(a) already delivers RIB updates during cooldown,
\*            gating AnchorDoEor on bootCooldown[a] = 0 preserves 100% of 1-peer
\*            EOR and fallback EOR voting/split-brain behaviors while avoiding
\*            redundant EOR x bootCooldown state-space interleavings.
\* -------------------------------------------------------------------------
AnchorDoEorPeer(a, p) ==
    /\ a \in Anchors /\ alive[a] /\ ~eorSynced[a] /\ bootCooldown[a] = 0
    /\ p \in (reachable[a] \cap Anchors) \ {a}
    /\ alive[p]
    /\ ( ALLOW_PARTIAL_EOR
         \/ \A s \in reachable[a] :
               ribPeer[a][s] = advPeer[s] /\ ribOwn[a][s] = advOwn[s]
               /\ (s \in Anchors =>
                     (ribGrt[a][s][1] = advGrt[s][1] /\ ribGrt[a][s][2] = advGrt[s][2]
                      /\ ribGrt[a][s][3] >= advGrt[s][3])) )
    /\ ribPeer'   = [ribPeer   EXCEPT ![a][p] = advPeer[p]]
    /\ ribOwn'    = [ribOwn    EXCEPT ![a][p] = advOwn[p]]
    /\ ribGrt'    = [ribGrt    EXCEPT ![a][p] =
                       IF advGrt[p][1] = 0 /\ advGrt[p][2] = 0
                       THEN <<0, 0, Max(ribGrt[a][p][3], advGrt[p][3])>>
                       ELSE <<IF advGrt[p][2] > ribGrt[a][p][2] THEN advGrt[p][1] ELSE ribGrt[a][p][1],
                              IF advGrt[p][2] > ribGrt[a][p][2] THEN advGrt[p][2] ELSE ribGrt[a][p][2],
                              Max(ribGrt[a][p][3], advGrt[p][3])>>]
    /\ eorSynced' = [eorSynced EXCEPT ![a] = TRUE]
    /\ UNCHANGED <<physVars, advVars, memGrant, memSplit, bootGrantHistory,
                   bootGen, locVars, tmrVars>>

AnchorDoEorFallback(a) ==
    /\ a \in Anchors /\ alive[a] /\ ~eorSynced[a]
    /\ bootCooldown[a] = 0
    /\ (reachable[a] \cap Anchors) \ {a} = {}
    /\ eorSynced' = [eorSynced EXCEPT ![a] = TRUE]
    /\ UNCHANGED <<physVars, advVars, memGrant, memSplit, bootGrantHistory,
                   bootGen, ribVars, locVars, tmrVars>>

AnchorDoEor(a) ==
    \/ (\E p \in (reachable[a] \cap Anchors) \ {a} : AnchorDoEorPeer(a, p))
    \/ AnchorDoEorFallback(a)

\* -------------------------------------------------------------------------
\* Action 4b: AnchorReconcile (gated on AnchorVotingReady: EOR + bootCooldown=0;
\*            GRANT_PIN_GRACE, grant-withdrawal TAKEOVER_HOLD, strict 3-way
\*            SPLIT_VOID, 0 ms RELEASED handover)
\* -------------------------------------------------------------------------
AnchorCanAdv(a, gSlot, gEpoch, maxSpl, spl3, spl2) ==
    \/ gSlot = 0
    \/ spl3
    \/ (gEpoch > 0 /\ maxSpl >= gEpoch)
    \/ (gSlot > 0 /\ ribOwn[a][gSlot][3] >= gEpoch /\ ~spl2)
    \/ (spl2 /\ AllSplitSlotsReleased(a, gSlot, gEpoch))
    \/ (advGrt[a] = NO_GRT /\ inHold[a] /\ holdElapsed[a] >= TAKEOVER_HOLD)

CanAdoptActiveOwner(a, gEpoch, maxSpl) ==
    \E w \in Nodes :
        /\ ribPeer[a][w][1] = HOST_READY
        /\ ribPeer[a][w][3] = 0
        /\ ribOwn[a][w][1] # W_NONE
        /\ ribOwn[a][w][2] > 0
        /\ ribOwn[a][w][3] < ribOwn[a][w][2]
        /\ gEpoch < ribOwn[a][w][2]
        /\ ribOwn[a][w][2] > maxSpl
        /\ HasExactGrantMajority(a, w, ribOwn[a][w][2])
        /\ ~\E x \in Anchors : ribPeer[a][x][1] # HOST_NONE /\ ribGrt[a][x][2] > ribOwn[a][w][2]

AnchorDoAdoptActiveOwner(a, gEpoch, maxSpl) ==
    \E w \in Nodes :
        /\ ribPeer[a][w][1] = HOST_READY
        /\ ribPeer[a][w][3] = 0
        /\ ribOwn[a][w][1] # W_NONE
        /\ \E ownEp \in {ribOwn[a][w][2]}, newSv \in {Max(memSplit[a], maxSpl)} :
             /\ ownEp > 0
             /\ ribOwn[a][w][3] < ownEp
             /\ gEpoch < ownEp
             /\ ownEp > maxSpl
             /\ HasExactGrantMajority(a, w, ownEp)
             /\ ~\E x \in Anchors : ribPeer[a][x][1] # HOST_NONE /\ ribGrt[a][x][2] > ownEp
             /\ advGrt'           = [advGrt           EXCEPT ![a] = <<w, ownEp, newSv>>]
             /\ ribGrt'           = [ribGrt           EXCEPT ![a][a] = <<w, ownEp, newSv>>]
             /\ memGrant'         = [memGrant         EXCEPT ![a] = <<w, ownEp>>]
             /\ memSplit'         = [memSplit         EXCEPT ![a] = newSv]
             /\ bootGrantHistory' = [bootGrantHistory EXCEPT ![a][ownEp] = w]
             /\ pinElapsed'       = [pinElapsed       EXCEPT ![a] = 0]
             /\ inHold'           = [inHold           EXCEPT ![a] = FALSE]
             /\ holdElapsed'      = [holdElapsed      EXCEPT ![a] = 0]

AnchorDoRestore(a, gSlot, gEpoch, maxSpl, gDown, spl2, canAdv) ==
    /\ gSlot > 0 /\ advGrt[a] = NO_GRT /\ ~canAdv
    /\ ~gDown /\ ~spl2 /\ ~inHold[a]
    /\ ~CanAdoptActiveOwner(a, gEpoch, maxSpl)
    /\ advGrt'       = [advGrt       EXCEPT ![a] = <<gSlot, gEpoch, memSplit[a]>>]
    /\ ribGrt'       = [ribGrt       EXCEPT ![a][a] = <<gSlot, gEpoch, memSplit[a]>>]
    /\ pinElapsed'   = [pinElapsed   EXCEPT ![a] = 0]
    /\ UNCHANGED <<memGrant, memSplit, bootGrantHistory, inHold, holdElapsed>>

AnchorDoSplit3(a, gEpoch, maxSpl, actOwn, spl3) ==
    /\ ~actOwn /\ spl3 /\ memSplit[a] < gEpoch
    /\ \E newEp \in {Max(gEpoch + 1, maxSpl + 1)} :
         /\ newEp <= MAX_EPOCH
         /\ \E splS \in {{ ribGrt[a][x][1] : x \in Anchors }} :
              \E eligS \in {{ s \in splS : s \in InstalledOn /\ ribPeer[a][s][1] = HOST_READY
                                           /\ ribPeer[a][s][2] /\ ribPeer[a][s][3] = 0 }} :
                \E pool \in {IF eligS # {} THEN eligS ELSE ValidClaimants(a)} :
                  /\ pool # {}
                  /\ \E newS \in {MinInt(pool)}, newSv \in {Max(memSplit[a], gEpoch)} :
                       /\ advGrt'           = [advGrt           EXCEPT ![a] = <<newS, newEp, newSv>>]
                       /\ ribGrt'           = [ribGrt           EXCEPT ![a][a] = <<newS, newEp, newSv>>]
                       /\ memGrant'         = [memGrant         EXCEPT ![a] = <<newS, newEp>>]
                       /\ memSplit'         = [memSplit         EXCEPT ![a] = newSv]
                       /\ bootGrantHistory' = [bootGrantHistory EXCEPT ![a][newEp] = newS]
                       /\ pinElapsed'       = [pinElapsed       EXCEPT ![a] = 0]
                       /\ inHold'           = [inHold           EXCEPT ![a] = FALSE]
                       /\ holdElapsed'      = [holdElapsed      EXCEPT ![a] = 0]

AnchorDoWithdraw(a, gSlot, actOwn, gDown, spl2, canAdv) ==
    /\ ~actOwn /\ gSlot > 0 /\ ~canAdv /\ ~inHold[a]
    /\ ( (advGrt[a] # NO_GRT /\ ((gDown /\ pinElapsed[a] >= GRANT_PIN_GRACE) \/ spl2))
         \/ (advGrt[a] = NO_GRT /\ (gDown \/ spl2)) )
    /\ advGrt'       = [advGrt       EXCEPT ![a] = NO_GRT]
    /\ ribGrt'       = [ribGrt       EXCEPT ![a][a] = NO_GRT]
    /\ pinElapsed'   = [pinElapsed   EXCEPT ![a] = 0]
    /\ inHold'       = [inHold       EXCEPT ![a] = TRUE]
    /\ holdElapsed'  = [holdElapsed  EXCEPT ![a] = 0]
    /\ UNCHANGED <<memGrant, memSplit, bootGrantHistory>>

AnchorDoClear(a, gSlot, gEpoch, maxSpl, actOwn, gDown, spl2, canAdv) ==
    /\ ( (pinElapsed[a] > 0 /\ (~gDown \/ actOwn \/ canAdv))
         \/ (inHold[a] /\ (actOwn \/ gSlot = 0
                           \/ (gSlot > 0 /\ ribOwn[a][gSlot][3] >= gEpoch /\ ~spl2)
                           \/ (gEpoch > 0 /\ maxSpl >= gEpoch))) )
    /\ pinElapsed'   = [pinElapsed   EXCEPT ![a] = 0]
    /\ inHold'       = [inHold       EXCEPT ![a] = FALSE]
    /\ holdElapsed'  = [holdElapsed  EXCEPT ![a] = 0]
    /\ UNCHANGED <<advGrt, ribGrt, memGrant, memSplit, bootGrantHistory>>

AnchorDoGrant(a, gEpoch, maxSpl, actOwn, spl3, canAdv) ==
    /\ ~actOwn /\ canAdv /\ ~(spl3 /\ memSplit[a] < gEpoch)
    /\ \E cands \in {ValidClaimants(a)} :
         /\ cands # {}
         /\ \E peers \in {{ b \in Anchors : ribGrt[a][b][2] > gEpoch /\ ribGrt[a][b][1] \in cands }} :
              \E hiEp \in {IF peers # {} THEN MaxInt({ ribGrt[a][b][2] : b \in peers }) ELSE 0} :
                \E tSlot \in {IF peers # {}
                              THEN MinInt({ ribGrt[a][b][1] : b \in { x \in peers : ribGrt[a][x][2] = hiEp } })
                              ELSE MinInt(cands)} :
                  \E newEp \in {IF peers # {} THEN hiEp
                                ELSE Max(gEpoch + 1, Max(maxSpl + 1, ribPeer[a][tSlot][4]))},
                     newSv \in {Max(memSplit[a], maxSpl)} :
                    /\ newEp > gEpoch /\ newEp <= MAX_EPOCH
                    /\ advGrt'           = [advGrt           EXCEPT ![a] = <<tSlot, newEp, newSv>>]
                    /\ ribGrt'           = [ribGrt           EXCEPT ![a][a] = <<tSlot, newEp, newSv>>]
                    /\ memGrant'         = [memGrant         EXCEPT ![a] = <<tSlot, newEp>>]
                    /\ memSplit'         = [memSplit         EXCEPT ![a] = newSv]
                    /\ bootGrantHistory' = [bootGrantHistory EXCEPT ![a][newEp] = tSlot]
                    /\ pinElapsed'       = [pinElapsed       EXCEPT ![a] = 0]
                    /\ inHold'           = [inHold           EXCEPT ![a] = FALSE]
                    /\ holdElapsed'      = [holdElapsed      EXCEPT ![a] = 0]

AnchorDoSameSlotUpgrade(a, gSlot, gEpoch, actOwn, canAdv) ==
    /\ ~actOwn /\ gSlot > 0 /\ ~canAdv
    /\ \E b \in Anchors : ribGrt[a][b][1] = gSlot /\ ribGrt[a][b][2] > gEpoch
    /\ \E upEp \in {MaxInt({ ribGrt[a][b][2] : b \in { x \in Anchors :
                              ribGrt[a][x][1] = gSlot /\ ribGrt[a][x][2] > gEpoch } })} :
         /\ \E sv \in {Max(memSplit[a], advGrt[a][3])} :
              /\ advGrt'           = [advGrt           EXCEPT ![a] = <<gSlot, upEp, sv>>]
              /\ ribGrt'           = [ribGrt           EXCEPT ![a][a] = <<gSlot, upEp, sv>>]
              /\ memGrant'         = [memGrant         EXCEPT ![a] = <<gSlot, upEp>>]
              /\ bootGrantHistory' = [bootGrantHistory EXCEPT ![a][upEp] = gSlot]
              /\ pinElapsed'       = [pinElapsed       EXCEPT ![a] = 0]
              /\ inHold'           = [inHold           EXCEPT ![a] = FALSE]
              /\ holdElapsed'      = [holdElapsed      EXCEPT ![a] = 0]
              /\ UNCHANGED memSplit

AnchorReconcileDispatch(a, gSlot, gEpoch, maxSpl, actOwn, spl3, spl2, gDown) ==
    \E canAdv \in {AnchorCanAdv(a, gSlot, gEpoch, maxSpl, spl3, spl2)} :
      \/ AnchorDoAdoptActiveOwner(a, gEpoch, maxSpl)
      \/ AnchorDoRestore(a, gSlot, gEpoch, maxSpl, gDown, spl2, canAdv)
      \/ AnchorDoSplit3(a, gEpoch, maxSpl, actOwn, spl3)
      \/ AnchorDoSameSlotUpgrade(a, gSlot, gEpoch, actOwn, canAdv)
      \/ AnchorDoWithdraw(a, gSlot, actOwn, gDown, spl2, canAdv)
      \/ AnchorDoClear(a, gSlot, gEpoch, maxSpl, actOwn, gDown, spl2, canAdv)
      \/ AnchorDoGrant(a, gEpoch, maxSpl, actOwn, spl3, canAdv)

AnchorReconcile(a) ==
    /\ AnchorVotingReady(a)
    /\ RawQuorum(a)
    /\ localPhase[a] # PH_FENCING
    /\ \E gSlot \in {memGrant[a][1]}, gEpoch \in {memGrant[a][2]}, maxSpl \in {MaxSplitVoidSeen(a)} :
         AnchorReconcileDispatch(a, gSlot, gEpoch, maxSpl,
             AnchorSeesActiveOwner(a, gEpoch),
             ThreeWaySplitObserved(a, gEpoch),
             TwoWaySplitObserved(a, gSlot, gEpoch),
             (gSlot > 0 /\ ribPeer[a][gSlot][1] = HOST_NONE))
    /\ quorumActive' = IF LeaseQuorum(a) THEN [quorumActive EXCEPT ![a] = TRUE] ELSE quorumActive
    /\ leaseElapsed' = IF LeaseQuorum(a) THEN [leaseElapsed EXCEPT ![a] = 0]    ELSE leaseElapsed
    /\ UNCHANGED <<physVars, advPeer, advOwn, ribPeer, ribOwn, locVars,
                   eorSynced, bootGen, fenceTimer, bootCooldown>>

\* -------------------------------------------------------------------------
\* Action 5: ClaimPod (no new-pod gate -> Bug4 fixed; fresh epoch -> Bug3 fixed;
\*           anchors blocked while ~AnchorVotingReady(n) during EOR/cooldown)
\* -------------------------------------------------------------------------
ClaimPod(n) ==
    /\ alive[n]
    /\ RawQuorum(n)
    /\ (n \in Anchors => AnchorVotingReady(n))
    /\ n \in InstalledOn
    /\ ~drained[n]
    /\ ~masked[n]
    /\ localPhase[n] = PH_STOPPED
    /\ myClaimEpoch[n] = 0
    /\ ~HasObservedOwner(n)
    /\ n \in EligibleLiveHosts(n)
    /\ \A h \in EligibleLiveHosts(n) : n <= h
    /\ ~\E a \in Anchors :
          ribGrt[n][a][1] > 0 /\ ribGrt[n][a][1] # n
          /\ ribPeer[n][ribGrt[n][a][1]][1] = HOST_READY
          /\ ribOwn[n][ribGrt[n][a][1]][3] < ribGrt[n][a][2]
          /\ MaxSplitVoidSeen(n) < ribGrt[n][a][2]
    /\ ~\E a \in Anchors :
          ribGrt[n][a][1] = n /\ ribGrt[n][a][2] > advOwn[n][3]
    /\ (IF n \in Anchors /\ memGrant[n][1] > 0 /\ memGrant[n][1] # n
        THEN LET gs == memGrant[n][1]
                 ge == memGrant[n][2]
             IN \/ ribOwn[n][gs][3] >= ge
                \/ MaxSplitVoidSeen(n) >= ge
                \/ (advGrt[n] = NO_GRT /\ inHold[n] /\ holdElapsed[n] >= TAKEOVER_HOLD)
        ELSE TRUE)
    /\ LET newEp == MaxEpochSeen(n) + 1
           newPr == <<advPeer[n][1], TRUE, advPeer[n][3], newEp>>
       IN /\ newEp <= MAX_EPOCH
          /\ myClaimEpoch' = [myClaimEpoch EXCEPT ![n] = newEp]
          /\ advPeer'      = [advPeer      EXCEPT ![n] = newPr]
          /\ ribPeer'      = [ribPeer      EXCEPT ![n][n] = newPr]
          /\ quorumActive' = [quorumActive EXCEPT ![n] = TRUE]
          /\ leaseElapsed' = [leaseElapsed EXCEPT ![n] = 0]
    /\ UNCHANGED <<physVars, advOwn, advGrt, memVars, ribOwn, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner, localPhase, localEpoch,
                   fenceTimer, pinElapsed, inHold, holdElapsed, bootCooldown>>

\* -------------------------------------------------------------------------
\* Action 6: PromotePod (2-of-3 CLAIM_GRANT(self, e) with e >= myClaimEpoch, e > advReleased)
\* -------------------------------------------------------------------------
PromotePod(n) ==
    /\ alive[n]
    /\ RawQuorum(n)
    /\ ~drained[n]
    /\ ~masked[n]
    /\ localPhase[n] = PH_STOPPED
    /\ myClaimEpoch[n] > 0
    /\ ~HasObservedOwner(n)
    /\ \E e \in myClaimEpoch[n]..MAX_EPOCH : e > advOwn[n][3] /\ HasGrantMajorityFor(n, e)
    /\ LET winEp == MaxInt({ e \in myClaimEpoch[n]..MAX_EPOCH :
                               e > advOwn[n][3] /\ HasGrantMajorityFor(n, e) })
           newP  == IF PodStartup = "sleep" THEN PH_PAUSED ELSE PH_STARTING
           newW  == IF PodStartup = "sleep" THEN W_PAUSED ELSE W_RUNNING
           newO  == <<newW, winEp, advOwn[n][3]>>
           newPr == <<advPeer[n][1], advPeer[n][2], advPeer[n][3], 0>>
       IN /\ localPhase'   = [localPhase   EXCEPT ![n] = newP]
          /\ localEpoch'   = [localEpoch   EXCEPT ![n] = winEp]
          /\ advOwn'       = [advOwn       EXCEPT ![n] = newO]
          /\ ribOwn'       = [ribOwn       EXCEPT ![n][n] = newO]
          /\ myClaimEpoch' = [myClaimEpoch EXCEPT ![n] = 0]
          /\ advPeer'      = [advPeer      EXCEPT ![n] = newPr]
          /\ ribPeer'      = [ribPeer      EXCEPT ![n][n] = newPr]
          /\ quorumActive' = [quorumActive EXCEPT ![n] = TRUE]
          /\ leaseElapsed' = [leaseElapsed EXCEPT ![n] = 0]
    /\ UNCHANGED <<physVars, advGrt, memVars, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner,
                   fenceTimer, pinElapsed, inHold, holdElapsed, bootCooldown>>

\* -------------------------------------------------------------------------
\* Action 7: YieldSplitOrReleaseStale (loser yields; stale self-grants released;
\*           stale RELEASED(e_old) withdrawn once all 3 anchors are live and
\*           moved > e_old or hold a live grant for another host; allowed even
\*           while bootCooldown > 0)
\* -------------------------------------------------------------------------
YieldSplitOrReleaseStale(n) ==
    /\ alive[n]
    /\ RawQuorum(n)
    /\ localPhase[n] = PH_STOPPED
    /\ \/ ( /\ myClaimEpoch[n] > 0
            /\ ( HasObservedOwner(n)
                 \/ ( ~(\E e \in myClaimEpoch[n]..MAX_EPOCH : e > advOwn[n][3] /\ HasGrantMajorityFor(n, e))
                      /\ \E a \in Anchors :
                            ribGrt[n][a][1] > 0 /\ ribGrt[n][a][1] < n
                            /\ ribGrt[n][a][2] >= myClaimEpoch[n]
                            /\ ribPeer[n][ribGrt[n][a][1]][1] = HOST_READY
                            /\ ribOwn[n][ribGrt[n][a][1]][3] < ribGrt[n][a][2]
                            /\ MaxSplitVoidSeen(n) < ribGrt[n][a][2] ) )
            /\ LET gEps  == { ribGrt[n][a][2] : a \in { x \in Anchors : ribGrt[n][x][1] = n } }
                   relEp == Max(advOwn[n][3], Max(myClaimEpoch[n], IF gEps = {} THEN 0 ELSE MaxInt(gEps)))
                   newO  == <<advOwn[n][1], advOwn[n][2], relEp>>
                   newPr == <<advPeer[n][1], advPeer[n][2], advPeer[n][3], 0>>
               IN /\ myClaimEpoch' = [myClaimEpoch EXCEPT ![n] = 0]
                  /\ advPeer'      = [advPeer      EXCEPT ![n] = newPr]
                  /\ ribPeer'      = [ribPeer      EXCEPT ![n][n] = newPr]
                  /\ advOwn'       = [advOwn       EXCEPT ![n] = newO]
                  /\ ribOwn'       = [ribOwn       EXCEPT ![n][n] = newO] )
       \/ ( /\ myClaimEpoch[n] = 0
            /\ \E a \in Anchors : ribGrt[n][a][1] = n /\ ribGrt[n][a][2] > advOwn[n][3]
            /\ LET relEp == MaxInt({ ribGrt[n][a][2] : a \in { x \in Anchors :
                                       ribGrt[n][x][1] = n /\ ribGrt[n][x][2] > advOwn[n][3] } })
                   newO  == <<advOwn[n][1], advOwn[n][2], relEp>>
               IN /\ advOwn' = [advOwn EXCEPT ![n] = newO]
                  /\ ribOwn' = [ribOwn EXCEPT ![n][n] = newO]
                  /\ UNCHANGED <<myClaimEpoch, advPeer, ribPeer>> )
       \/ ( /\ myClaimEpoch[n] > 0
            /\ \E a \in Anchors : ribGrt[n][a][1] = n /\ ribGrt[n][a][2] < myClaimEpoch[n]
                                  /\ ribGrt[n][a][2] > advOwn[n][3]
            /\ LET relEp == MaxInt({ ribGrt[n][a][2] : a \in { x \in Anchors :
                                       ribGrt[n][x][1] = n /\ ribGrt[n][x][2] < myClaimEpoch[n]
                                       /\ ribGrt[n][x][2] > advOwn[n][3] } })
                   newO  == <<advOwn[n][1], advOwn[n][2], relEp>>
               IN /\ advOwn' = [advOwn EXCEPT ![n] = newO]
                  /\ ribOwn' = [ribOwn EXCEPT ![n][n] = newO]
                  /\ UNCHANGED <<myClaimEpoch, advPeer, ribPeer>> )
       \/ \* Catch 4 RIB hygiene + v0.4.1 epoch-reset GC: withdraw stale RELEASED(e_old)
          \* once all 3 anchors are live and each has either moved > e_old or holds a
          \* live grant (ep > 0) for a different host != n.
          ( /\ myClaimEpoch[n] = 0 /\ advOwn[n][1] = W_NONE /\ advOwn[n][3] > 0
            /\ \A a \in Anchors :
                 /\ ribPeer[n][a][1] # HOST_NONE
                 /\ ( ribGrt[n][a][2] > advOwn[n][3]
                      \/ (ribGrt[n][a][2] > 0 /\ ribGrt[n][a][1] # n) )
            /\ advOwn' = [advOwn EXCEPT ![n] = NO_OWN]
            /\ ribOwn' = [ribOwn EXCEPT ![n][n] = NO_OWN]
            /\ UNCHANGED <<myClaimEpoch, advPeer, ribPeer>> )
    /\ quorumActive' = [quorumActive EXCEPT ![n] = TRUE]
    /\ leaseElapsed' = [leaseElapsed EXCEPT ![n] = 0]
    /\ UNCHANGED <<physVars, advGrt, memVars, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner, localPhase, localEpoch,
                   fenceTimer, pinElapsed, inHold, holdElapsed, bootCooldown>>

\* -------------------------------------------------------------------------
\* Action 8: Pod lifecycle (start complete, ready, stop complete -> RELEASED(e))
\* -------------------------------------------------------------------------
PodStartComplete(n) ==
    /\ alive[n]
    /\ localPhase[n] \in {PH_STARTING, PH_WAKING}
    /\ LET newO == <<W_RUNNING, advOwn[n][2], advOwn[n][3]>>
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_RUNNING]
          /\ advOwn'     = [advOwn     EXCEPT ![n] = newO]
          /\ ribOwn'     = [ribOwn     EXCEPT ![n][n] = newO]
    /\ UNCHANGED <<physVars, advPeer, advGrt, memVars, ribPeer, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner, localEpoch, myClaimEpoch, tmrVars>>

PodBecomeReady(n) ==
    /\ alive[n]
    /\ localPhase[n] = PH_RUNNING
    /\ LET newO == <<W_READY, advOwn[n][2], advOwn[n][3]>>
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_READY]
          /\ advOwn'     = [advOwn     EXCEPT ![n] = newO]
          /\ ribOwn'     = [ribOwn     EXCEPT ![n][n] = newO]
    /\ UNCHANGED <<physVars, advPeer, advGrt, memVars, ribPeer, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner, localEpoch, myClaimEpoch, tmrVars>>

PodStopComplete(n) ==
    /\ alive[n]
    /\ localPhase[n] = PH_STOPPING
    /\ LET newO == <<W_NONE, 0, Max(advOwn[n][3], localEpoch[n])>>
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_STOPPED]
          /\ localEpoch' = [localEpoch EXCEPT ![n] = 0]
          /\ advOwn'     = [advOwn     EXCEPT ![n] = newO]
          /\ ribOwn'     = [ribOwn     EXCEPT ![n][n] = newO]
    /\ UNCHANGED <<physVars, advPeer, advGrt, memVars, ribPeer, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner, myClaimEpoch, tmrVars>>

ClusterRibConverged ==
    /\ \A o, s \in Nodes : (alive[o] /\ s \in reachable[o]) => (ribPeer[o][s] = advPeer[s] /\ ribOwn[o][s] = advOwn[s])
    /\ \A o \in Nodes, a \in Anchors : (alive[o] /\ a \in reachable[o]) =>
         (ribGrt[o][a][1] = advGrt[a][1] /\ ribGrt[o][a][2] = advGrt[a][2]
          /\ ribGrt[o][a][3] >= advGrt[a][3])

\* -------------------------------------------------------------------------
\* Action 9: Lazy pod wake / clean idle sleep (PodStartup = "sleep")
\* -------------------------------------------------------------------------
LazyPodWake(n) ==
    /\ PodStartup = "sleep"
    /\ alive[n] /\ quorumActive[n] /\ ~drained[n] /\ ~masked[n]
    /\ localPhase[n] = PH_PAUSED
    /\ (~FAULTS_AFTER_OWNED \/ (ClusterRibConverged /\ (\A m \in Nodes : alive[m]) /\ isolated = {}
                                /\ (TotalFaults < MAX_TOTAL_FAULTS \/ evictCount > 0)
                                /\ (\A a \in Anchors : bootCooldown[a] = 0 /\ ~inHold[a])))
    /\ LET newO == <<W_WAKING, advOwn[n][2], advOwn[n][3]>>
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_WAKING]
          /\ advOwn'     = [advOwn     EXCEPT ![n] = newO]
          /\ ribOwn'     = [ribOwn     EXCEPT ![n][n] = newO]
    /\ UNCHANGED <<physVars, advPeer, advGrt, memVars, ribPeer, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner, localEpoch, myClaimEpoch, tmrVars>>

LazyPodIdleSleep(n) ==
    /\ PodStartup = "sleep"
    /\ lazyCount < MAX_LAZY_CYCLES
    /\ (~FAULTS_AFTER_OWNED \/ (TotalFaults = 0 /\ ClusterRibConverged))
    /\ alive[n] /\ quorumActive[n] /\ ~drained[n] /\ ~masked[n]
    /\ localPhase[n] = PH_READY
    /\ LET newO == <<W_PAUSED, advOwn[n][2], advOwn[n][3]>>
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_PAUSED]
          /\ advOwn'     = [advOwn     EXCEPT ![n] = newO]
          /\ ribOwn'     = [ribOwn     EXCEPT ![n][n] = newO]
          /\ lazyCount'  = lazyCount + 1
    /\ UNCHANGED <<alive, reachable, isolated, partitionCount, crashCount, evictCount, drainCount,
                   advPeer, advGrt, memVars, ribPeer, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner, localEpoch, myClaimEpoch, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 10: EvictPod & CausalAutoUnevict (Bug7, Bug8, Fix C & v0.4.1)
\* -------------------------------------------------------------------------
EvictPod(n) ==
    /\ evictCount < MAX_EVICTS
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ (~FAULTS_AFTER_OWNED \/ (ClusterRibConverged /\ (\A a \in Anchors : alive[a] => (bootCooldown[a] = 0 /\ eorSynced[a] /\ ~inHold[a]))
                                /\ localPhase[n] \in {PH_PAUSED, PH_WAKING, PH_READY}))
    /\ alive[n] /\ n \in InstalledOn /\ ~masked[n]
    /\ localPhase[n] \in {PH_STARTING, PH_PAUSED, PH_WAKING, PH_RUNNING, PH_READY}
    /\ LET evEp     == Max(1, localEpoch[n])
           isPaused == localPhase[n] = PH_PAUSED
           newPr    == <<advPeer[n][1], FALSE, evEp, advPeer[n][4]>>
           newO     == IF isPaused THEN <<W_NONE, 0, Max(advOwn[n][3], localEpoch[n])>> ELSE advOwn[n]
       IN /\ masked'        = [masked        EXCEPT ![n] = TRUE]
          /\ autoUnevict'   = [autoUnevict   EXCEPT ![n] = TRUE]
          /\ evictEpoch'    = [evictEpoch    EXCEPT ![n] = evEp]
          /\ evictPaused'   = [evictPaused   EXCEPT ![n] = isPaused]
          /\ evictWasOwner' = [evictWasOwner EXCEPT ![n] = TRUE]
          /\ advPeer'       = [advPeer       EXCEPT ![n] = newPr]
          /\ ribPeer'       = [ribPeer       EXCEPT ![n][n] = newPr]
          /\ localPhase'    = [localPhase    EXCEPT ![n] = IF isPaused THEN PH_STOPPED ELSE PH_STOPPING]
          /\ localEpoch'    = [localEpoch    EXCEPT ![n] = IF isPaused THEN 0 ELSE localEpoch[n]]
          /\ advOwn'        = [advOwn        EXCEPT ![n] = newO]
          /\ ribOwn'        = [ribOwn        EXCEPT ![n][n] = newO]
          /\ evictCount'    = evictCount + 1
    /\ UNCHANGED <<alive, reachable, isolated, partitionCount, crashCount, drainCount, lazyCount,
                   advGrt, memVars, ribGrt, drained, myClaimEpoch, tmrVars>>

CausalAutoUnevict(n) ==
    /\ alive[n] /\ autoUnevict[n] /\ masked[n] /\ ~drained[n]
    /\ localPhase[n] = PH_STOPPED
    /\ ( \/ \E h \in Nodes \ {n} :
              /\ ribPeer[n][h][1] # HOST_NONE
              /\ ribOwn[n][h][1] = W_READY
              /\ ribOwn[n][h][3] < ribOwn[n][h][2]
              /\ ( ribOwn[n][h][2] > evictEpoch[n]
                   \/ (evictWasOwner[n] /\ HasExactGrantMajority(n, h, ribOwn[n][h][2])) )
         \/ /\ evictPaused[n]
            /\ \E h \in Nodes \ {n} :
                 /\ ribPeer[n][h][1] # HOST_NONE
                 /\ ribOwn[n][h][1] = W_PAUSED
                 /\ ribOwn[n][h][3] < ribOwn[n][h][2]
                 /\ ( ribOwn[n][h][2] > evictEpoch[n]
                      \/ (evictWasOwner[n] /\ HasExactGrantMajority(n, h, ribOwn[n][h][2])) ) )
    /\ LET newPr == <<advPeer[n][1], TRUE, 0, advPeer[n][4]>>
       IN /\ masked'        = [masked        EXCEPT ![n] = FALSE]
          /\ autoUnevict'   = [autoUnevict   EXCEPT ![n] = FALSE]
          /\ evictEpoch'    = [evictEpoch    EXCEPT ![n] = 0]
          /\ evictPaused'   = [evictPaused   EXCEPT ![n] = FALSE]
          /\ evictWasOwner' = [evictWasOwner EXCEPT ![n] = FALSE]
          /\ advPeer'       = [advPeer       EXCEPT ![n] = newPr]
          /\ ribPeer'       = [ribPeer       EXCEPT ![n][n] = newPr]
    /\ UNCHANGED <<physVars, advOwn, advGrt, memVars, ribOwn, ribGrt,
                   drained, localPhase, localEpoch, myClaimEpoch, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 11: DrainNode & UndrainNode (Bug7 fixed!)
\* -------------------------------------------------------------------------
FaultAllowed ==
    ~FAULTS_AFTER_OWNED \/ (ClusterRibConverged /\ (\A a \in Anchors : alive[a] => (bootCooldown[a] = 0 /\ eorSynced[a] /\ ~inHold[a]))
                            /\ \E h \in Nodes : localPhase[h] \in {PH_PAUSED, PH_READY})

DrainNode(n) ==
    /\ drainCount < MAX_DRAINS
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ alive[n] /\ ~drained[n]
    /\ LET isPaused == localPhase[n] = PH_PAUSED
           isActive == localPhase[n] \in {PH_STARTING, PH_WAKING, PH_RUNNING, PH_READY}
           newP     == IF isPaused THEN PH_STOPPED ELSE IF isActive THEN PH_STOPPING ELSE localPhase[n]
           relEp    == IF isPaused THEN Max(advOwn[n][3], Max(localEpoch[n], myClaimEpoch[n]))
                       ELSE Max(advOwn[n][3], myClaimEpoch[n])
           newO     == IF isPaused THEN <<W_NONE, 0, relEp>> ELSE <<advOwn[n][1], advOwn[n][2], relEp>>
           newPr    == <<HOST_STOPPED, advPeer[n][2], advPeer[n][3], 0>>
       IN /\ drained'      = [drained      EXCEPT ![n] = TRUE]
          /\ myClaimEpoch' = [myClaimEpoch EXCEPT ![n] = 0]
          /\ advPeer'      = [advPeer      EXCEPT ![n] = newPr]
          /\ ribPeer'      = [ribPeer      EXCEPT ![n][n] = newPr]
          /\ localPhase'   = [localPhase   EXCEPT ![n] = newP]
          /\ localEpoch'   = [localEpoch   EXCEPT ![n] = IF isPaused THEN 0 ELSE localEpoch[n]]
          /\ advOwn'       = [advOwn       EXCEPT ![n] = newO]
          /\ ribOwn'       = [ribOwn       EXCEPT ![n][n] = newO]
          /\ drainCount'   = drainCount + 1
    /\ UNCHANGED <<alive, reachable, isolated, partitionCount, crashCount, evictCount, lazyCount,
                   advGrt, memVars, ribGrt, masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner, tmrVars>>

UndrainNode(n) ==
    /\ alive[n] /\ drained[n] /\ localPhase[n] = PH_STOPPED
    /\ (~FAULTS_AFTER_OWNED \/ (ClusterRibConverged /\ (
          (\E m \in Nodes \ {n} : alive[m] /\ localPhase[m] \in {PH_PAUSED, PH_READY})
          \/ ~(\E m \in InstalledOn \ {n} : alive[m] /\ ~drained[m] /\ ~masked[m] /\ RawQuorum(m)) )))
    /\ LET newPr == <<HOST_READY, advPeer[n][2], advPeer[n][3], advPeer[n][4]>>
       IN /\ drained' = [drained EXCEPT ![n] = FALSE]
          /\ advPeer' = [advPeer EXCEPT ![n] = newPr]
          /\ ribPeer' = [ribPeer EXCEPT ![n][n] = newPr]
    /\ UNCHANGED <<physVars, advOwn, advGrt, memVars, ribOwn, ribGrt,
                   masked, autoUnevict, evictEpoch, evictPaused, evictWasOwner, localPhase, localEpoch, myClaimEpoch, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 12: Async per-observer BGP/BMP RIB snapshot sync (matches cmd_bmp
\*            full bgpd.vty point-in-time snapshot; retains monotonic grant
\*            epoch updates, splitVoid propagation, and explicit NO_GRT
\*            withdrawal propagation while cutting redundant 2-channel bloat).
\* -------------------------------------------------------------------------
BgpSyncObserver(o) ==
    /\ alive[o]
    /\ \E s \in reachable[o] \ {o} :
          \/ ribPeer[o][s] # advPeer[s]
          \/ ribOwn[o][s] # advOwn[s]
          \/ (s \in Anchors /\ (
                advGrt[s][2] > ribGrt[o][s][2]
                \/ advGrt[s][3] > ribGrt[o][s][3]
                \/ (advGrt[s][1] = 0 /\ advGrt[s][2] = 0
                    /\ (ribGrt[o][s][1] # 0 \/ ribGrt[o][s][2] # 0))))
    /\ ribPeer' = [ribPeer EXCEPT ![o] = [s \in Nodes |->
                     IF s \in reachable[o] \ {o} THEN advPeer[s] ELSE ribPeer[o][s]]]
    /\ ribOwn'  = [ribOwn  EXCEPT ![o] = [s \in Nodes |->
                     IF s \in reachable[o] \ {o} THEN advOwn[s]  ELSE ribOwn[o][s]]]
    /\ ribGrt'  = [ribGrt  EXCEPT ![o] = [s \in Nodes |->
                     IF s \in (reachable[o] \cap Anchors) \ {o}
                     THEN IF advGrt[s][1] = 0 /\ advGrt[s][2] = 0
                          THEN <<0, 0, Max(ribGrt[o][s][3], advGrt[s][3])>>
                          ELSE <<IF advGrt[s][2] > ribGrt[o][s][2] THEN advGrt[s][1] ELSE ribGrt[o][s][1],
                                 IF advGrt[s][2] > ribGrt[o][s][2] THEN advGrt[s][2] ELSE ribGrt[o][s][2],
                                 Max(ribGrt[o][s][3], advGrt[s][3])>>
                     ELSE ribGrt[o][s]]]
    /\ UNCHANGED <<physVars, advVars, memVars, locVars, tmrVars>>

\* SAFI 133 BGP GR stale-path DISABLED: immediate symmetric withdrawal on link loss
ClearUnreachableRib(newReach) ==
    /\ ribPeer' = [o \in Nodes |-> [s \in Nodes |-> IF s \in newReach[o] THEN ribPeer[o][s] ELSE NO_PEER]]
    /\ ribOwn'  = [o \in Nodes |-> [s \in Nodes |-> IF s \in newReach[o] THEN ribOwn[o][s]  ELSE NO_OWN]]
    /\ ribGrt'  = [o \in Nodes |-> [s \in Nodes |-> IF s \in newReach[o] THEN ribGrt[o][s]  ELSE NO_GRT]]

\* -------------------------------------------------------------------------
\* Action 13: Faults (symmetric isolate, partial-link asymmetric, heal, crash, recover)
\* -------------------------------------------------------------------------
PartitionIsolate(n) ==
    /\ partitionCount < MAX_PARTITIONS
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ alive[n] /\ n \notin isolated /\ reachable[n] = { x \in Nodes : alive[x] /\ x \notin isolated }
    /\ LET newReach == [x \in Nodes |-> IF x = n THEN {n} ELSE reachable[x] \ {n}]
       IN /\ reachable' = newReach
          /\ ClearUnreachableRib(newReach)
    /\ isolated'       = isolated \cup {n}
    /\ partitionCount' = partitionCount + 1
    /\ UNCHANGED <<alive, crashCount, evictCount, drainCount, lazyCount,
                   advVars, memVars, locVars, tmrVars>>

PartitionLink(u, v) ==
    /\ ALLOW_LINK_PARTITION
    /\ partitionCount < MAX_PARTITIONS
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ u < v /\ u \in Anchors /\ v \in Anchors
    /\ alive[u] /\ alive[v] /\ v \in reachable[u]
    /\ LET newReach == [x \in Nodes |->
                           IF x = u THEN reachable[u] \ {v}
                           ELSE IF x = v THEN reachable[v] \ {u}
                           ELSE reachable[x]]
       IN /\ reachable' = newReach
          /\ ClearUnreachableRib(newReach)
    /\ partitionCount' = partitionCount + 1
    /\ UNCHANGED <<alive, isolated, crashCount, evictCount, drainCount, lazyCount,
                   advVars, memVars, locVars, tmrVars>>

PartitionSettled ==
    /\ ClusterRibConverged
    /\ ( (\E h \in Nodes : alive[h] /\ localPhase[h] \in {PH_PAUSED, PH_READY})
         \/ ~(\E h \in InstalledOn : alive[h] /\ ~drained[h] /\ ~masked[h] /\ RawQuorum(h)) )
    /\ ~\E n \in Nodes : alive[n] /\ localPhase[n] = PH_FENCING
    /\ ~\E n \in Nodes : alive[n] /\ quorumActive[n] /\ ~LeaseQuorum(n) /\ leaseElapsed[n] < StopDeadline
    /\ ~\E a \in Anchors : alive[a] /\ inHold[a] /\ holdElapsed[a] < TAKEOVER_HOLD
    /\ ~\E a \in Anchors : alive[a] /\ bootCooldown[a] > 0
    /\ ~\E a \in Anchors :
          AnchorVotingReady(a) /\ RawQuorum(a) /\ localPhase[a] # PH_FENCING
          /\ ~AnchorSeesActiveOwner(a, memGrant[a][2]) /\ ~inHold[a]
          /\ memGrant[a][1] > 0 /\ advGrt[a] # NO_GRT
          /\ ribPeer[a][memGrant[a][1]][1] = HOST_NONE
          /\ pinElapsed[a] < GRANT_PIN_GRACE

HealNetwork ==
    /\ ( (\E x, y \in Nodes : alive[x] /\ alive[y] /\ y \notin reachable[x])
         \/ isolated # {} )
    /\ (~FAULTS_AFTER_OWNED \/ PartitionSettled)
    /\ reachable' = [x \in Nodes |-> IF alive[x] THEN { y \in Nodes : alive[y] } ELSE {}]
    /\ isolated'  = {}
    /\ UNCHANGED <<alive, partitionCount, crashCount, evictCount, drainCount, lazyCount,
                   advVars, memVars, ribVars, locVars, tmrVars>>

\* Stateless crash: wipes ALL ephemeral /run tmpfs state (including memGrant,
\* memSplit, bootGrantHistory, owned/released/evict state) on the crashed host.
HostCrash(n) ==
    /\ crashCount < MAX_CRASHES
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ alive[n]
    /\ LET newReach == [x \in Nodes |-> IF x = n THEN {} ELSE reachable[x] \ {n}]
       IN /\ alive'            = [alive            EXCEPT ![n] = FALSE]
          /\ reachable'        = newReach
          /\ ClearUnreachableRib(newReach)
          /\ advPeer'          = [advPeer          EXCEPT ![n] = NO_PEER]
          /\ advOwn'           = [advOwn           EXCEPT ![n] = NO_OWN]
          /\ advGrt'           = [advGrt           EXCEPT ![n] = NO_GRT]
          /\ drained'          = [drained          EXCEPT ![n] = FALSE]
          /\ masked'           = [masked           EXCEPT ![n] = FALSE]
          /\ autoUnevict'      = [autoUnevict      EXCEPT ![n] = FALSE]
          /\ evictEpoch'       = [evictEpoch       EXCEPT ![n] = 0]
          /\ evictPaused'      = [evictPaused      EXCEPT ![n] = FALSE]
          /\ evictWasOwner'    = [evictWasOwner    EXCEPT ![n] = FALSE]
          /\ localPhase'       = [localPhase       EXCEPT ![n] = PH_STOPPED]
          /\ localEpoch'       = [localEpoch       EXCEPT ![n] = 0]
          /\ myClaimEpoch'     = [myClaimEpoch     EXCEPT ![n] = 0]
          /\ quorumActive'     = [quorumActive     EXCEPT ![n] = FALSE]
          /\ leaseElapsed'     = [leaseElapsed     EXCEPT ![n] = 0]
          /\ fenceTimer'       = [fenceTimer       EXCEPT ![n] = 0]
          /\ pinElapsed'       = IF n \in Anchors THEN [pinElapsed       EXCEPT ![n] = 0]      ELSE pinElapsed
          /\ inHold'           = IF n \in Anchors THEN [inHold           EXCEPT ![n] = FALSE]  ELSE inHold
          /\ holdElapsed'      = IF n \in Anchors THEN [holdElapsed      EXCEPT ![n] = 0]      ELSE holdElapsed
          /\ bootCooldown'     = IF n \in Anchors THEN [bootCooldown     EXCEPT ![n] = 0]      ELSE bootCooldown
          /\ memGrant'         = IF n \in Anchors THEN [memGrant         EXCEPT ![n] = NO_MEM] ELSE memGrant
          /\ memSplit'         = IF n \in Anchors THEN [memSplit         EXCEPT ![n] = 0]      ELSE memSplit
          /\ bootGrantHistory' = IF n \in Anchors
                                 THEN [bootGrantHistory EXCEPT ![n] = [e \in 1..MAX_EPOCH |-> 0]]
                                 ELSE bootGrantHistory
          /\ eorSynced'        = IF n \in Anchors THEN [eorSynced        EXCEPT ![n] = FALSE]  ELSE eorSynced
          /\ crashCount'       = crashCount + 1
    /\ UNCHANGED <<isolated, partitionCount, evictCount, drainCount, lazyCount, bootGen>>

\* Stateless reboot (v0.4.0 f65bdd1, Fix A/B):
\*   - Anchor starts with wiped /run tmpfs (memGrant = NO_MEM, memSplit = 0,
\*     bootGrantHistory = all 0s), eorSynced = FALSE, bootCooldown = BOOT_COOLDOWN,
\*     and incremented bootGen.
\*   - Preserves any active PartitionIsolate (rebooting a host does not heal an
\*     isolated peer's network partition until HealNetwork fires).
\*   - Immediately advertises HOST_READY + ELIGIBLE (counts in live_anchors/RawQuorum),
\*     while AnchorReconcile and anchor ClaimPod stay gated until AnchorVotingReady.
\*   - Always recovers immediately when ~FAULTS_AFTER_OWNED, when <2 anchors are alive,
\*     when another anchor is still mid-boot (~eorSynced or bootCooldown > 0), when no
\*     live eligible installed host has quorum, or while a live owner is PAUSED/READY
\*     (preserving full bootCooldown vs StopDeadline+FENCE_TIME races and staggered/
\*     simultaneous 2-anchor reboots).
HostRecover(n) ==
    /\ ~alive[n]
    /\ ( ~FAULTS_AFTER_OWNED
         \/ (2 * Cardinality({ a \in Anchors : alive[a] }) <= 3 /\ ClusterRibConverged
             /\ \A m \in Nodes : alive[m] => (localPhase[m] = PH_STOPPED \/ (localPhase[m] # PH_FENCING /\ leaseElapsed[m] = 0)))
         \/ (\E a \in Anchors : alive[a] /\ ~eorSynced[a] /\ bootCooldown[a] = BOOT_COOLDOWN)
         \/ (ClusterRibConverged /\ (
               (\E m \in Nodes \ {n} : alive[m] /\ localPhase[m] \in {PH_PAUSED, PH_READY} /\ leaseElapsed[m] = 0)
               \/ ~(\E m \in InstalledOn : alive[m] /\ ~drained[m] /\ ~masked[m] /\ RawQuorum(m)) )) )
    /\ LET livePeers == IF n \in isolated THEN {n}
                        ELSE { x \in Nodes : (alive[x] /\ x \notin isolated) \/ x = n }
           pPr       == <<HOST_READY, (n \in InstalledOn), 0, 0>>
       IN /\ alive'            = [alive            EXCEPT ![n] = TRUE]
          /\ reachable'        = [x \in Nodes |-> IF x = n THEN livePeers
                                                  ELSE IF alive[x] /\ x \in livePeers THEN reachable[x] \cup {n}
                                                  ELSE reachable[x]]
          /\ advPeer'          = [advPeer          EXCEPT ![n] = pPr]
          /\ advGrt'           = [advGrt           EXCEPT ![n] = NO_GRT]
          /\ ribPeer'          = [ribPeer          EXCEPT ![n] = [s \in Nodes |-> IF s = n THEN pPr ELSE NO_PEER]]
          /\ ribOwn'           = [ribOwn           EXCEPT ![n] = [s \in Nodes |-> NO_OWN]]
          /\ ribGrt'           = [ribGrt           EXCEPT ![n] = [s \in Nodes |-> NO_GRT]]
          /\ memGrant'         = IF n \in Anchors THEN [memGrant         EXCEPT ![n] = NO_MEM] ELSE memGrant
          /\ memSplit'         = IF n \in Anchors THEN [memSplit         EXCEPT ![n] = 0]      ELSE memSplit
          /\ bootGrantHistory' = IF n \in Anchors
                                 THEN [bootGrantHistory EXCEPT ![n] = [e \in 1..MAX_EPOCH |-> 0]]
                                 ELSE bootGrantHistory
          /\ eorSynced'        = IF n \in Anchors THEN [eorSynced        EXCEPT ![n] = FALSE]  ELSE eorSynced
          /\ bootGen'          = IF n \in Anchors THEN [bootGen          EXCEPT ![n] = bootGen[n] + 1] ELSE bootGen
          /\ bootCooldown'     = IF n \in Anchors THEN [bootCooldown     EXCEPT ![n] = BOOT_COOLDOWN]  ELSE bootCooldown
    /\ UNCHANGED <<isolated, partitionCount, crashCount, evictCount, drainCount, lazyCount,
                   advOwn, locVars,
                   quorumActive, leaseElapsed, fenceTimer, pinElapsed, inHold, holdElapsed>>

\* -------------------------------------------------------------------------
\* Action 14: Global bounded relative time Tick (fencing inequality +
\*            per-boot anchor cooldown + optional pin grace)
\* -------------------------------------------------------------------------
\* In the timing inequality DETECT_LAG + LEASE_TIME + FENCE_TIME < TAKEOVER_HOLD,
\* DETECT_LAG bounds the delay for a live owner to observe a reachable anchor's
\* withdrawal/reassignment of its grant (already included in StopDeadline).
GrantRevokeUnseen ==
    \E o \in Nodes :
        alive[o] /\ (localPhase[o] # PH_STOPPED \/ myClaimEpoch[o] > 0)
        /\ LET targetEp == IF localPhase[o] # PH_STOPPED THEN localEpoch[o] ELSE myClaimEpoch[o]
           IN \E a \in (reachable[o] \cap Anchors) \ {o} :
                 /\ ribGrt[o][a][1] = o /\ ribGrt[o][a][2] >= targetEp
                 /\ (advGrt[a][1] # o \/ advGrt[a][2] < targetEp)

\* Once a rebooted anchor finishes bootCooldown and completes 1-peer EOR,
\* unpartitioned reachable peers deliver their initial BGP hello within 1 tick
\* (preserving the full 0-tick 1-peer EOR voting window while preventing live
\* unpartitioned peers from staying permanently blind across unbounded Ticks).
PeerHelloUnseen ==
    \E a \in Anchors :
        AnchorVotingReady(a)
        /\ \E q \in reachable[a] \ {a} :
              alive[q] /\ advPeer[q][1] # HOST_NONE /\ ribPeer[a][q][1] = HOST_NONE

Tick ==
    /\ ~FenceOverdue
    /\ ~PinOverdue
    /\ ~GrantRevokeUnseen
    /\ ~PeerHelloUnseen
    /\ ( (\E n \in Nodes : alive[n] /\ quorumActive[n] /\ ~LeaseQuorum(n) /\ leaseElapsed[n] < StopDeadline)
         \/ (\E n \in Nodes : alive[n] /\ localPhase[n] = PH_FENCING /\ fenceTimer[n] > 0)
         \/ (\E a \in Anchors : AnchorVotingReady(a) /\ RawQuorum(a) /\ localPhase[a] # PH_FENCING
                                /\ ~AnchorSeesActiveOwner(a, memGrant[a][2]) /\ ~inHold[a]
                                /\ memGrant[a][1] > 0 /\ advGrt[a] # NO_GRT
                                /\ ribPeer[a][memGrant[a][1]][1] = HOST_NONE
                                /\ pinElapsed[a] < GRANT_PIN_GRACE)
         \/ (\E a \in Anchors : alive[a] /\ inHold[a] /\ holdElapsed[a] < TAKEOVER_HOLD)
         \/ (\E a \in Anchors : alive[a] /\ bootCooldown[a] > 0) )
    /\ leaseElapsed' = [n \in Nodes |->
                          IF alive[n] /\ quorumActive[n] /\ ~LeaseQuorum(n) /\ leaseElapsed[n] < StopDeadline
                          THEN leaseElapsed[n] + 1 ELSE leaseElapsed[n]]
    /\ fenceTimer'   = [n \in Nodes |->
                          IF alive[n] /\ localPhase[n] = PH_FENCING /\ fenceTimer[n] > 0
                          THEN fenceTimer[n] - 1 ELSE fenceTimer[n]]
    /\ pinElapsed'   = [a \in Anchors |->
                          IF AnchorVotingReady(a) /\ RawQuorum(a) /\ localPhase[a] # PH_FENCING
                             /\ ~AnchorSeesActiveOwner(a, memGrant[a][2]) /\ ~inHold[a]
                             /\ memGrant[a][1] > 0 /\ advGrt[a] # NO_GRT
                             /\ ribPeer[a][memGrant[a][1]][1] = HOST_NONE
                             /\ pinElapsed[a] < GRANT_PIN_GRACE
                          THEN pinElapsed[a] + 1 ELSE pinElapsed[a]]
    /\ holdElapsed'  = [a \in Anchors |->
                          IF alive[a] /\ inHold[a] /\ holdElapsed[a] < TAKEOVER_HOLD
                          THEN holdElapsed[a] + 1 ELSE holdElapsed[a]]
    \* Unconditional per-boot cooldown decrement for every alive anchor
    \* (ticks even while ~RawQuorum or ~eorSynced, matching f65bdd1:2528-2532).
    /\ bootCooldown' = [a \in Anchors |->
                          IF alive[a] /\ bootCooldown[a] > 0
                          THEN bootCooldown[a] - 1 ELSE bootCooldown[a]]
    /\ UNCHANGED <<physVars, advVars, memVars, ribVars, locVars, quorumActive, inHold>>

\* Terminal converged healthy state (avoids false bounded-model deadlocks;
\* FALSE whenever any node is down, partitioned, drained, masked, cooling down,
\* unconverged, or the pod is not in READY/PAUSED).
QuiescentDone ==
    /\ \E n \in Nodes : alive[n] /\ localPhase[n] \in {PH_READY, PH_PAUSED}
    /\ \A n \in Nodes : alive[n] /\ ~drained[n] /\ ~masked[n]
    /\ isolated = {}
    /\ \A a \in Anchors : eorSynced[a] /\ bootCooldown[a] = 0
    /\ \A x, y \in Nodes : y \in reachable[x]
    /\ \A o, s \in Nodes : ribPeer[o][s] = advPeer[s] /\ ribOwn[o][s] = advOwn[s]
    /\ \A o \in Nodes, a \in Anchors :
         ribGrt[o][a][1] = advGrt[a][1] /\ ribGrt[o][a][2] = advGrt[a][2]
         /\ ribGrt[o][a][3] >= advGrt[a][3]
    /\ UNCHANGED vars

\* -------------------------------------------------------------------------
\* Next-state relation, Fairness & Spec
\* -------------------------------------------------------------------------
Next ==
    \/ \E n \in Nodes :
         \/ RefreshQuorum(n)
         \/ ReconcileStartFence(n)
         \/ FinishFence(n)
         \/ ClaimPod(n)
         \/ PromotePod(n)
         \/ YieldSplitOrReleaseStale(n)
         \/ PodStartComplete(n)
         \/ PodBecomeReady(n)
         \/ PodStopComplete(n)
         \/ LazyPodWake(n)
         \/ LazyPodIdleSleep(n)
         \/ EvictPod(n)
         \/ CausalAutoUnevict(n)
         \/ DrainNode(n)
         \/ UndrainNode(n)
         \/ PartitionIsolate(n)
         \/ HostCrash(n)
         \/ HostRecover(n)
         \/ BgpSyncObserver(n)
    \/ \E a \in Anchors : AnchorDoEor(a)
    \/ \E a \in Anchors : AnchorReconcile(a)
    \/ \E u, v \in Anchors : PartitionLink(u, v)
    \/ HealNetwork
    \/ Tick
    \/ QuiescentDone

NodeProgress(n) ==
    \/ RefreshQuorum(n)
    \/ ReconcileStartFence(n)
    \/ FinishFence(n)
    \/ ClaimPod(n)
    \/ PromotePod(n)
    \/ YieldSplitOrReleaseStale(n)
    \/ PodStartComplete(n)
    \/ PodBecomeReady(n)
    \/ PodStopComplete(n)
    \/ LazyPodWake(n)
    \/ CausalAutoUnevict(n)
    \/ UndrainNode(n)
    \/ HostRecover(n)

Fairness ==
    /\ \A n \in Nodes :
         /\ WF_vars(NodeProgress(n))
         /\ WF_vars(BgpSyncObserver(n))
    /\ \A a \in Anchors :
         /\ WF_vars(AnchorDoEor(a))
         /\ WF_vars(AnchorReconcile(a))
    /\ WF_vars(HealNetwork)
    /\ WF_vars(Tick)

Spec == Init /\ [][Next]_vars /\ Fairness

\* Finite-horizon constraint for safety configs with ALLOW_LINK_PARTITION = TRUE
\* (stops exploration at MAX_EPOCH without weakening QuiescentDone or deadlock checks)
EpochConstraint ==
    \A a \in Anchors : memGrant[a][2] < MAX_EPOCH

\* Finite-horizon constraint for MC_V04Hybrid_StatelessReboot.cfg:
\* explores full 2-crash staggered/simultaneous stateless reboots (crashCount <= 2),
\* partition + stateless crash/reboot (partitionCount = 1, crashCount = 1), and
\* Fix C paused + waking/ready voluntary eviction (evictCount = 1) while bounding
\* epoch growth at MAX_EPOCH so exhaustive -coverage 1 completes in <3 min.
StatelessRebootConstraint ==
    /\ EpochConstraint
    /\ ~(evictCount > 0 /\ TotalFaults > 1)

\* -------------------------------------------------------------------------
\* Safety Invariants
\* -------------------------------------------------------------------------
TypeOK ==
    /\ alive \in [Nodes -> BOOLEAN]
    /\ reachable \in [Nodes -> SUBSET Nodes]
    /\ isolated \subseteq Nodes
    /\ partitionCount \in 0..MAX_PARTITIONS
    /\ crashCount \in 0..MAX_CRASHES
    /\ evictCount \in 0..MAX_EVICTS
    /\ drainCount \in 0..MAX_DRAINS
    /\ lazyCount \in 0..MAX_LAZY_CYCLES
    /\ advPeer \in [Nodes -> PeerDomain]
    /\ advOwn \in [Nodes -> OwnDomain]
    /\ advGrt \in [Nodes -> GrtDomain]
    /\ memGrant \in [Anchors -> MemDomain]
    /\ memSplit \in [Anchors -> Epochs]
    /\ bootGrantHistory \in [Anchors -> [1..MAX_EPOCH -> ({0} \cup Nodes)]]
    /\ eorSynced \in [Anchors -> BOOLEAN]
    /\ bootGen \in [Anchors -> 0..MAX_CRASHES]
    /\ drained \in [Nodes -> BOOLEAN]
    /\ masked \in [Nodes -> BOOLEAN]
    /\ autoUnevict \in [Nodes -> BOOLEAN]
    /\ evictEpoch \in [Nodes -> Epochs]
    /\ evictPaused \in [Nodes -> BOOLEAN]
    /\ evictWasOwner \in [Nodes -> BOOLEAN]
    /\ localPhase \in [Nodes -> AllPhases]
    /\ localEpoch \in [Nodes -> Epochs]
    /\ myClaimEpoch \in [Nodes -> Epochs]
    /\ quorumActive \in [Nodes -> BOOLEAN]
    /\ leaseElapsed \in [Nodes -> 0..StopDeadline]
    /\ fenceTimer \in [Nodes -> 0..FENCE_TIME]
    /\ pinElapsed \in [Anchors -> 0..GRANT_PIN_GRACE]
    /\ inHold \in [Anchors -> BOOLEAN]
    /\ holdElapsed \in [Anchors -> 0..TAKEOVER_HOLD]
    /\ bootCooldown \in [Anchors -> 0..BOOT_COOLDOWN]

AtMostOneRunningOwner ==
    \A n1, n2 \in Nodes :
        (localPhase[n1] \in ActiveContainerPhases /\ localPhase[n2] \in ActiveContainerPhases)
        => n1 = n2

AtMostOneExclusiveOwner ==
    \A n1, n2 \in Nodes :
        (localPhase[n1] # PH_STOPPED /\ localPhase[n2] # PH_STOPPED)
        => n1 = n2

\* Single-majority-per-epoch invariant for non-reboot configs (MAX_CRASHES = 0, e.g.
\* PinGrace and Split3, where bootGrantHistory equals all-time grant history).
\* Under stateless anchor reboots (MAX_CRASHES >= 1 with Fix B 1-peer EOR), cross-boot
\* epoch reuse is expected after the prior owner fences during BOOT_COOLDOWN, while
\* AtMostOneRunningOwner, AtMostOneExclusiveOwner, and SingleGrantPerAnchorPerBootEpoch
\* hold strictly via BOOT_COOLDOWN >= TAKEOVER_HOLD > DETECT_LAG + LEASE_TIME + FENCE_TIME.
AtMostOneMajorityPerEpoch ==
    \A e \in 1..MAX_EPOCH, s1, s2 \in Nodes :
        ( 2 * Cardinality({ a \in Anchors : bootGrantHistory[a][e] = s1 }) > 3
          /\ 2 * Cardinality({ a \in Anchors : bootGrantHistory[a][e] = s2 }) > 3 )
        => s1 = s2

DrainedHostAcquiresNoNewPods ==
    \A n \in Nodes : drained[n] => myClaimEpoch[n] = 0

NoRunningWithoutQuorumAfterLease ==
    \A n \in Nodes :
        (~quorumActive[n] /\ fenceTimer[n] = 0 /\ localPhase[n] # PH_FENCING)
        => localPhase[n] = PH_STOPPED

\* Per-boot single-vote monotonicity: within the same boot (bootGen'[a] = bootGen[a]),
\* an anchor never regresses its granted epoch or votes for two distinct slots in the same epoch.
SingleGrantPerAnchorPerBootEpoch ==
    [][ \A a \in Anchors :
          (alive[a] /\ alive'[a] /\ bootGen'[a] = bootGen[a]) => (
            /\ memGrant'[a][2] >= memGrant[a][2]
            /\ (memGrant'[a][2] = memGrant[a][2] => memGrant'[a][1] = memGrant[a][1])
            /\ \A e \in 1..MAX_EPOCH :
                 bootGrantHistory[a][e] # 0 => bootGrantHistory'[a][e] = bootGrantHistory[a][e]
          )
      ]_vars

\* Fix C + v0.4.1 epoch-reset causal auto-unevict safety: clearing eviction requires peer
\* W_READY(e') (or peer W_PAUSED(e') ONLY when evicted while PH_PAUSED — never on active/waking
\* evict) with EITHER e' > evictEpoch[n] OR (evictWasOwner[n] /\ HasExactGrantMajority(n, h, e')).
CausalAutoUnevictOnlyOnNewerReadyOrPausedEvict ==
    [][ \A n \in Nodes :
          (alive[n] /\ alive'[n] /\ evictEpoch[n] > 0 /\ evictEpoch'[n] = 0)
          => \E h \in Nodes \ {n} :
               /\ ribPeer[n][h][1] # HOST_NONE
               /\ (ribOwn[n][h][1] = W_READY
                   \/ (evictPaused[n] /\ ribOwn[n][h][1] = W_PAUSED))
               /\ ribOwn[n][h][3] < ribOwn[n][h][2]
               /\ ( ribOwn[n][h][2] > evictEpoch[n]
                    \/ (evictWasOwner[n] /\ HasExactGrantMajority(n, h, ribOwn[n][h][2])) )
      ]_vars

\* -------------------------------------------------------------------------
\* Liveness / Temporal Properties
\* -------------------------------------------------------------------------
EventuallyOwned ==
    <>(\E n \in Nodes : localPhase[n] \in {PH_READY, PH_PAUSED})

EventuallyConvergedSingleOwner ==
    <>[](\A n1, n2 \in Nodes :
            (localPhase[n1] # PH_STOPPED /\ localPhase[n2] # PH_STOPPED) => n1 = n2)

EventuallyStableOwnership ==
    <>[](\E n \in Nodes : localPhase[n] \in {PH_READY, PH_PAUSED})

EventuallyAutoUnevicts ==
    [](\A n \in Nodes : evictEpoch[n] > 0 ~> evictEpoch[n] = 0)

=============================================================================
