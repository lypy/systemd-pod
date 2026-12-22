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
(*     VETOED(e_evict) ONLY upon observing READY(e') with e' > e_evict.    *)
(*                                                                         *)
(* Durable & rebooted anchor assumption (Catch 5):                         *)
(*   - Anchors persist (slot, epoch) + splitVoid (write->fsync->rename->   *)
(*     dir-fsync) BEFORE advertising on BGP.                               *)
(*   - On reboot, anchors wait for EOR (all reachable peers synced), never *)
(*     double-vote in a persisted epoch, and run a fresh full              *)
(*     TAKEOVER_HOLD after withdrawing any un-released grant before e+1.   *)
(*   - Explicit operational assumption: a DISK-WIPED anchor (lost durable  *)
(*     state) MUST sync e_max from 2 surviving anchors (or wait            *)
(*     > TAKEOVER_HOLD) before casting any vote.                           *)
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
    TAKEOVER_HOLD,      \* ONLY hold-down timer (safe iff > DETECT_LAG + LEASE_TIME + FENCE_TIME)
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
    INIT_SPLIT3         \* TRUE: start directly at reachable 3-way split (A1:1, A2:2, A3:3 in e=1)

ASSUME /\ Anchors \subseteq Nodes
       /\ Cardinality(Anchors) = 3
       /\ InstalledOn \subseteq Nodes
       /\ InstalledOn # {}
       /\ PodStartup \in {"active", "sleep"}
       /\ DETECT_LAG >= 0
       /\ LEASE_TIME >= 1
       /\ FENCE_TIME >= 1
       /\ TAKEOVER_HOLD >= 1
       /\ GRANT_PIN_GRACE >= 0
       /\ MAX_EPOCH >= 2
       /\ MAX_TOTAL_FAULTS >= 0
       /\ FAULTS_AFTER_OWNED \in BOOLEAN
       /\ ASYNC_BOOT \in BOOLEAN
       /\ ALLOW_LINK_PARTITION \in BOOLEAN
       /\ INIT_SPLIT3 \in BOOLEAN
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
NO_DUR  == <<0, 0>>

PeerDomain == HostStates \X BOOLEAN \X Epochs \X Epochs
OwnDomain  == OwnWireStates \X Epochs \X Epochs
GrtDomain  == ({0} \cup Nodes) \X Epochs \X Epochs
DurDomain  == ({0} \cup Nodes) \X Epochs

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
    alive,          \* [Nodes -> BOOLEAN]
    reachable,      \* [Nodes -> SUBSET Nodes] (bidirectional TCP/BGP links)
    partitionCount, \* 0..MAX_PARTITIONS
    crashCount,     \* 0..MAX_CRASHES
    evictCount,     \* 0..MAX_EVICTS
    drainCount,     \* 0..MAX_DRAINS
    lazyCount,      \* 0..MAX_LAZY_CYCLES

    \* Originated local SAFI 133 advertisements
    advPeer,        \* [Nodes -> PeerDomain]  <<host, elig, vetoEp, claimEp>>
    advOwn,         \* [Nodes -> OwnDomain]   <<ownSt, ownEp, relEp>>
    advGrt,         \* [Nodes -> GrtDomain]   <<slot, ep, splitVoid>>

    \* Durable anchor state (persisted before BGP advertise; survives crash/reboot)
    persistedGrant, \* [Anchors -> DurDomain] <<slot, ep>>
    persistedSplit, \* [Anchors -> Epochs]
    grantHistory,   \* [Anchors -> [1..MAX_EPOCH -> ({0} \cup Nodes)]]
    eorSynced,      \* [Anchors -> BOOLEAN]   (FALSE after reboot until EOR synced)

    \* Asynchronous per-observer BGP/BMP RIB views (self-view updated sync)
    ribPeer,        \* [Nodes -> [Nodes -> PeerDomain]]
    ribOwn,         \* [Nodes -> [Nodes -> OwnDomain]]
    ribGrt,         \* [Nodes -> [Nodes -> GrtDomain]]

    \* Local host / systemd / container execution state
    drained,        \* [Nodes -> BOOLEAN]
    masked,         \* [Nodes -> BOOLEAN]
    autoUnevict,    \* [Nodes -> BOOLEAN]
    evictEpoch,     \* [Nodes -> Epochs]
    localPhase,     \* [Nodes -> AllPhases]
    localEpoch,     \* [Nodes -> Epochs]
    myClaimEpoch,   \* [Nodes -> Epochs]

    \* Reconciler timer state (ONLY the single fencing inequality + optional GRANT_PIN_GRACE)
    quorumActive,   \* [Nodes -> BOOLEAN]
    leaseElapsed,   \* [Nodes -> 0..StopDeadline]
    fenceTimer,     \* [Nodes -> 0..FENCE_TIME]
    pinElapsed,     \* [Anchors -> 0..GRANT_PIN_GRACE]
    inHold,         \* [Anchors -> BOOLEAN]  (starts ONLY when CLAIM_GRANT withdrawn)
    holdElapsed     \* [Anchors -> 0..TAKEOVER_HOLD]

physVars == <<alive, reachable, partitionCount, crashCount, evictCount, drainCount, lazyCount>>
advVars  == <<advPeer, advOwn, advGrt>>
durVars  == <<persistedGrant, persistedSplit, grantHistory, eorSynced>>
ribVars  == <<ribPeer, ribOwn, ribGrt>>
locVars  == <<drained, masked, autoUnevict, evictEpoch, localPhase, localEpoch, myClaimEpoch>>
tmrVars  == <<quorumActive, leaseElapsed, fenceTimer, pinElapsed, inHold, holdElapsed>>
vars     == <<physVars, advVars, durVars, ribVars, locVars, tmrVars>>

TotalFaults == partitionCount + crashCount + evictCount + drainCount

\* -------------------------------------------------------------------------
\* View helper operators (fast recursive folds)
\* -------------------------------------------------------------------------
LiveAnchorCount(o) ==
    Cardinality({ a \in Anchors : ribPeer[o][a][1] # HOST_NONE })

RawQuorum(o) ==
    /\ ribPeer[o][o][1] # HOST_NONE
    /\ 2 * LiveAnchorCount(o) > 3

HasGrantMajorityFor(n, e) ==
    e > 0 /\ 2 * Cardinality({ a \in Anchors :
        ribPeer[n][a][1] # HOST_NONE /\ ribGrt[n][a][1] = n /\ ribGrt[n][a][2] = e }) > 3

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
            IF o \in Anchors THEN Max(persistedGrant[o][2], persistedSplit[o]) ELSE 0))

RECURSIVE MaxSplitIn(_, _)
MaxSplitIn(o, S) ==
    IF S = {} THEN 0
    ELSE LET a == CHOOSE x \in S : TRUE
         IN Max(ribGrt[o][a][3], MaxSplitIn(o, S \ {a}))

MaxSplitVoidSeen(o) ==
    Max(MaxSplitIn(o, Anchors), IF o \in Anchors THEN persistedSplit[o] ELSE 0)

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
        LET gs == persistedGrant[a][1]
            ge == persistedGrant[a][2]
        IN /\ alive[a] /\ eorSynced[a] /\ RawQuorum(a)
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
    /\ alive          = [n \in Nodes |-> TRUE]
    /\ reachable      = [n \in Nodes |-> Nodes]
    /\ partitionCount = 0
    /\ crashCount     = 0
    /\ evictCount     = 0
    /\ drainCount     = 0
    /\ lazyCount      = 0

    /\ advPeer        = [n \in Nodes |-> <<HOST_READY, (n \in InstalledOn), 0, IF INIT_SPLIT3 THEN 1 ELSE 0>>]
    /\ advOwn         = [n \in Nodes |-> NO_OWN]
    /\ advGrt         = [n \in Nodes |-> IF INIT_SPLIT3 /\ n \in Anchors THEN <<n, 1, 0>> ELSE NO_GRT]

    /\ persistedGrant = [a \in Anchors |-> IF INIT_SPLIT3 THEN <<a, 1>> ELSE NO_DUR]
    /\ persistedSplit = [a \in Anchors |-> 0]
    /\ grantHistory   = [a \in Anchors |-> [e \in 1..MAX_EPOCH |-> IF INIT_SPLIT3 /\ e = 1 THEN a ELSE 0]]
    /\ eorSynced      = [a \in Anchors |-> TRUE]

    /\ ribPeer        = [o \in Nodes |-> [s \in Nodes |->
                           <<HOST_READY,
                             (s \in InstalledOn /\ (INIT_SPLIT3 \/ ~ASYNC_BOOT \/ o = s)),
                             0,
                             IF INIT_SPLIT3 THEN 1 ELSE 0>>]]
    /\ ribOwn         = [o \in Nodes |-> [s \in Nodes |-> NO_OWN]]
    /\ ribGrt         = [o \in Nodes |-> [s \in Nodes |->
                           IF INIT_SPLIT3 /\ s \in Anchors THEN <<s, 1, 0>> ELSE NO_GRT]]

    /\ drained        = [n \in Nodes |-> FALSE]
    /\ masked         = [n \in Nodes |-> FALSE]
    /\ autoUnevict    = [n \in Nodes |-> FALSE]
    /\ evictEpoch     = [n \in Nodes |-> 0]
    /\ localPhase     = [n \in Nodes |-> PH_STOPPED]
    /\ localEpoch     = [n \in Nodes |-> 0]
    /\ myClaimEpoch   = [n \in Nodes |-> IF INIT_SPLIT3 THEN 1 ELSE 0]

    /\ quorumActive   = [n \in Nodes |-> TRUE]
    /\ leaseElapsed   = [n \in Nodes |-> 0]
    /\ fenceTimer     = [n \in Nodes |-> 0]
    /\ pinElapsed     = [a \in Anchors |-> 0]
    /\ inHold         = [a \in Anchors |-> FALSE]
    /\ holdElapsed    = [a \in Anchors |-> 0]

\* -------------------------------------------------------------------------
\* Action 1: RefreshQuorum (grant-backed lease renewal)
\* -------------------------------------------------------------------------
RefreshQuorum(n) ==
    /\ alive[n]
    /\ LeaseQuorum(n)
    /\ (~quorumActive[n] \/ leaseElapsed[n] > 0)
    /\ quorumActive' = [quorumActive EXCEPT ![n] = TRUE]
    /\ leaseElapsed' = [leaseElapsed EXCEPT ![n] = 0]
    /\ UNCHANGED <<physVars, advVars, durVars, ribVars, locVars, fenceTimer, pinElapsed, inHold, holdElapsed>>

\* -------------------------------------------------------------------------
\* Action 2: ReconcileStartFence (grant-backed lease lost & StopDeadline expired)
\* -------------------------------------------------------------------------
ReconcileStartFence(n) ==
    /\ alive[n]
    /\ ~LeaseQuorum(n)
    /\ ( (~quorumActive[n] /\ localPhase[n] \notin {PH_STOPPED, PH_FENCING})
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
    /\ UNCHANGED <<physVars, durVars, drained, masked, autoUnevict, evictEpoch, leaseElapsed>>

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
    /\ UNCHANGED <<physVars, advPeer, advGrt, durVars, ribPeer, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, myClaimEpoch, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 4: AnchorReconcile (EOR gate, GRANT_PIN_GRACE, grant-withdrawal
\*           TAKEOVER_HOLD, strict 3-way SPLIT_VOID, 0 ms RELEASED handover)
\* -------------------------------------------------------------------------
AnchorCanAdv(a, gSlot, gEpoch, maxSpl, spl3, spl2) ==
    \/ gSlot = 0
    \/ spl3
    \/ (gEpoch > 0 /\ maxSpl >= gEpoch)
    \/ (gSlot > 0 /\ ribOwn[a][gSlot][3] >= gEpoch /\ ~spl2)
    \/ (spl2 /\ AllSplitSlotsReleased(a, gSlot, gEpoch))
    \/ (advGrt[a] = NO_GRT /\ inHold[a] /\ holdElapsed[a] >= TAKEOVER_HOLD)

AnchorDoEor(a) ==
    /\ ~eorSynced[a]
    /\ \A s \in reachable[a] :
          ribPeer[a][s] = advPeer[s] /\ ribOwn[a][s] = advOwn[s]
          /\ (s \in Anchors =>
                (ribGrt[a][s][1] = advGrt[s][1] /\ ribGrt[a][s][2] = advGrt[s][2]
                 /\ ribGrt[a][s][3] >= advGrt[s][3]))
    /\ eorSynced'    = [eorSynced    EXCEPT ![a] = TRUE]
    /\ quorumActive' = [quorumActive EXCEPT ![a] = TRUE]
    /\ leaseElapsed' = [leaseElapsed EXCEPT ![a] = 0]
    /\ UNCHANGED <<advGrt, ribGrt, persistedGrant, persistedSplit, grantHistory,
                   pinElapsed, inHold, holdElapsed>>

AnchorDoRestore(a, gSlot, gEpoch, gDown, spl2, canAdv) ==
    /\ eorSynced[a] /\ gSlot > 0 /\ advGrt[a] = NO_GRT /\ ~canAdv
    /\ ~gDown /\ ~spl2 /\ ~inHold[a]
    /\ advGrt'       = [advGrt       EXCEPT ![a] = <<gSlot, gEpoch, persistedSplit[a]>>]
    /\ ribGrt'       = [ribGrt       EXCEPT ![a][a] = <<gSlot, gEpoch, persistedSplit[a]>>]
    /\ pinElapsed'   = [pinElapsed   EXCEPT ![a] = 0]
    /\ quorumActive' = [quorumActive EXCEPT ![a] = TRUE]
    /\ leaseElapsed' = [leaseElapsed EXCEPT ![a] = 0]
    /\ UNCHANGED <<durVars, inHold, holdElapsed>>

AnchorDoSplit3(a, gEpoch, maxSpl, actOwn, spl3) ==
    /\ eorSynced[a] /\ ~actOwn /\ spl3 /\ persistedSplit[a] < gEpoch
    /\ \E newEp \in {Max(gEpoch + 1, maxSpl + 1)} :
         /\ newEp <= MAX_EPOCH /\ grantHistory[a][newEp] = 0
         /\ \E splS \in {{ ribGrt[a][x][1] : x \in Anchors }} :
              \E eligS \in {{ s \in splS : s \in InstalledOn /\ ribPeer[a][s][1] = HOST_READY
                                           /\ ribPeer[a][s][2] /\ ribPeer[a][s][3] = 0 }} :
                \E pool \in {IF eligS # {} THEN eligS ELSE ValidClaimants(a)} :
                  /\ pool # {}
                  /\ \E newS \in {MinInt(pool)}, newSv \in {Max(persistedSplit[a], gEpoch)} :
                       /\ advGrt'         = [advGrt         EXCEPT ![a] = <<newS, newEp, newSv>>]
                       /\ ribGrt'         = [ribGrt         EXCEPT ![a][a] = <<newS, newEp, newSv>>]
                       /\ persistedGrant' = [persistedGrant EXCEPT ![a] = <<newS, newEp>>]
                       /\ persistedSplit' = [persistedSplit EXCEPT ![a] = newSv]
                       /\ grantHistory'   = [grantHistory   EXCEPT ![a][newEp] = newS]
                       /\ pinElapsed'     = [pinElapsed     EXCEPT ![a] = 0]
                       /\ inHold'         = [inHold         EXCEPT ![a] = FALSE]
                       /\ holdElapsed'    = [holdElapsed    EXCEPT ![a] = 0]
                       /\ quorumActive'   = [quorumActive   EXCEPT ![a] = TRUE]
                       /\ leaseElapsed'   = [leaseElapsed   EXCEPT ![a] = 0]
                       /\ UNCHANGED eorSynced

AnchorDoWithdraw(a, gSlot, actOwn, gDown, spl2, canAdv) ==
    /\ eorSynced[a] /\ ~actOwn /\ gSlot > 0 /\ ~canAdv /\ ~inHold[a]
    /\ ( (advGrt[a] # NO_GRT /\ ((gDown /\ pinElapsed[a] >= GRANT_PIN_GRACE) \/ spl2))
         \/ (advGrt[a] = NO_GRT /\ (gDown \/ spl2)) )
    /\ advGrt'       = [advGrt       EXCEPT ![a] = NO_GRT]
    /\ ribGrt'       = [ribGrt       EXCEPT ![a][a] = NO_GRT]
    /\ pinElapsed'   = [pinElapsed   EXCEPT ![a] = 0]
    /\ inHold'       = [inHold       EXCEPT ![a] = TRUE]
    /\ holdElapsed'  = [holdElapsed  EXCEPT ![a] = 0]
    /\ quorumActive' = [quorumActive EXCEPT ![a] = TRUE]
    /\ leaseElapsed' = [leaseElapsed EXCEPT ![a] = 0]
    /\ UNCHANGED durVars

AnchorDoClear(a, gSlot, gEpoch, maxSpl, actOwn, gDown, spl2, canAdv) ==
    /\ eorSynced[a]
    /\ ( (pinElapsed[a] > 0 /\ (~gDown \/ actOwn \/ canAdv))
         \/ (inHold[a] /\ (actOwn \/ gSlot = 0
                           \/ (gSlot > 0 /\ ribOwn[a][gSlot][3] >= gEpoch /\ ~spl2)
                           \/ (gEpoch > 0 /\ maxSpl >= gEpoch))) )
    /\ pinElapsed'   = [pinElapsed   EXCEPT ![a] = 0]
    /\ inHold'       = [inHold       EXCEPT ![a] = FALSE]
    /\ holdElapsed'  = [holdElapsed  EXCEPT ![a] = 0]
    /\ quorumActive' = [quorumActive EXCEPT ![a] = TRUE]
    /\ leaseElapsed' = [leaseElapsed EXCEPT ![a] = 0]
    /\ UNCHANGED <<advGrt, ribGrt, durVars>>

AnchorDoGrant(a, gEpoch, maxSpl, actOwn, spl3, canAdv) ==
    /\ eorSynced[a] /\ ~actOwn /\ canAdv /\ ~(spl3 /\ persistedSplit[a] < gEpoch)
    /\ \E cands \in {ValidClaimants(a)} :
         /\ cands # {}
         /\ \E peers \in {{ b \in Anchors : ribGrt[a][b][2] > gEpoch /\ ribGrt[a][b][1] \in cands }} :
              \E hiEp \in {IF peers # {} THEN MaxInt({ ribGrt[a][b][2] : b \in peers }) ELSE 0} :
                \E tSlot \in {IF peers # {}
                              THEN MinInt({ ribGrt[a][b][1] : b \in { x \in peers : ribGrt[a][x][2] = hiEp } })
                              ELSE MinInt(cands)} :
                  \E newEp \in {IF peers # {} THEN hiEp
                                ELSE Max(gEpoch + 1, Max(maxSpl + 1, ribPeer[a][tSlot][4]))},
                     newSv \in {Max(persistedSplit[a], maxSpl)} :
                    /\ newEp > gEpoch /\ newEp <= MAX_EPOCH /\ grantHistory[a][newEp] = 0
                    /\ advGrt'         = [advGrt         EXCEPT ![a] = <<tSlot, newEp, newSv>>]
                    /\ ribGrt'         = [ribGrt         EXCEPT ![a][a] = <<tSlot, newEp, newSv>>]
                    /\ persistedGrant' = [persistedGrant EXCEPT ![a] = <<tSlot, newEp>>]
                    /\ persistedSplit' = [persistedSplit EXCEPT ![a] = newSv]
                    /\ grantHistory'   = [grantHistory   EXCEPT ![a][newEp] = tSlot]
                    /\ pinElapsed'     = [pinElapsed     EXCEPT ![a] = 0]
                    /\ inHold'         = [inHold         EXCEPT ![a] = FALSE]
                    /\ holdElapsed'    = [holdElapsed    EXCEPT ![a] = 0]
                    /\ quorumActive'   = [quorumActive   EXCEPT ![a] = TRUE]
                    /\ leaseElapsed'   = [leaseElapsed   EXCEPT ![a] = 0]
                    /\ UNCHANGED eorSynced

AnchorDoSameSlotUpgrade(a, gSlot, gEpoch, actOwn, canAdv) ==
    /\ eorSynced[a] /\ ~actOwn /\ gSlot > 0 /\ ~canAdv
    /\ \E b \in Anchors : ribGrt[a][b][1] = gSlot /\ ribGrt[a][b][2] > gEpoch
    /\ \E upEp \in {MaxInt({ ribGrt[a][b][2] : b \in { x \in Anchors :
                              ribGrt[a][x][1] = gSlot /\ ribGrt[a][x][2] > gEpoch } })} :
         /\ grantHistory[a][upEp] = 0
         /\ \E sv \in {Max(persistedSplit[a], advGrt[a][3])} :
              /\ advGrt'         = [advGrt         EXCEPT ![a] = <<gSlot, upEp, sv>>]
              /\ ribGrt'         = [ribGrt         EXCEPT ![a][a] = <<gSlot, upEp, sv>>]
              /\ persistedGrant' = [persistedGrant EXCEPT ![a] = <<gSlot, upEp>>]
              /\ grantHistory'   = [grantHistory   EXCEPT ![a][upEp] = gSlot]
              /\ pinElapsed'     = [pinElapsed     EXCEPT ![a] = 0]
              /\ inHold'         = [inHold         EXCEPT ![a] = FALSE]
              /\ holdElapsed'    = [holdElapsed    EXCEPT ![a] = 0]
              /\ quorumActive'   = [quorumActive   EXCEPT ![a] = TRUE]
              /\ leaseElapsed'   = [leaseElapsed   EXCEPT ![a] = 0]
              /\ UNCHANGED <<persistedSplit, eorSynced>>

AnchorReconcileDispatch(a, gSlot, gEpoch, maxSpl, actOwn, spl3, spl2, gDown) ==
    \E canAdv \in {AnchorCanAdv(a, gSlot, gEpoch, maxSpl, spl3, spl2)} :
      \/ AnchorDoEor(a)
      \/ AnchorDoRestore(a, gSlot, gEpoch, gDown, spl2, canAdv)
      \/ AnchorDoSplit3(a, gEpoch, maxSpl, actOwn, spl3)
      \/ AnchorDoSameSlotUpgrade(a, gSlot, gEpoch, actOwn, canAdv)
      \/ AnchorDoWithdraw(a, gSlot, actOwn, gDown, spl2, canAdv)
      \/ AnchorDoClear(a, gSlot, gEpoch, maxSpl, actOwn, gDown, spl2, canAdv)
      \/ AnchorDoGrant(a, gEpoch, maxSpl, actOwn, spl3, canAdv)

AnchorReconcile(a) ==
    /\ a \in Anchors
    /\ alive[a]
    /\ RawQuorum(a)
    /\ \E gSlot \in {persistedGrant[a][1]}, gEpoch \in {persistedGrant[a][2]}, maxSpl \in {MaxSplitVoidSeen(a)} :
         AnchorReconcileDispatch(a, gSlot, gEpoch, maxSpl,
             AnchorSeesActiveOwner(a, gEpoch),
             ThreeWaySplitObserved(a, gEpoch),
             TwoWaySplitObserved(a, gSlot, gEpoch),
             (gSlot > 0 /\ ribPeer[a][gSlot][1] = HOST_NONE))
    /\ UNCHANGED <<physVars, advPeer, advOwn, ribPeer, ribOwn, locVars, fenceTimer>>

\* -------------------------------------------------------------------------
\* Action 5: ClaimPod (no new-pod gate -> Bug4 fixed; fresh epoch -> Bug3 fixed)
\* -------------------------------------------------------------------------
ClaimPod(n) ==
    /\ alive[n]
    /\ RawQuorum(n)
    /\ (IF n \in Anchors THEN eorSynced[n] ELSE TRUE)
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
    /\ (IF n \in Anchors /\ persistedGrant[n][1] > 0 /\ persistedGrant[n][1] # n
        THEN LET gs == persistedGrant[n][1]
                 ge == persistedGrant[n][2]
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
    /\ UNCHANGED <<physVars, advOwn, advGrt, durVars, ribOwn, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, localPhase, localEpoch,
                   fenceTimer, pinElapsed, inHold, holdElapsed>>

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
    /\ UNCHANGED <<physVars, advGrt, durVars, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, fenceTimer, pinElapsed, inHold, holdElapsed>>

\* -------------------------------------------------------------------------
\* Action 7: YieldSplitOrReleaseStale (loser yields; stale self-grants released;
\*           stale RELEASED(e_old) withdrawn once all anchors advance > e_old)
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
       \/ \* Catch 4 RIB hygiene: withdraw stale RELEASED(e_old) once all anchors moved > e_old
          ( /\ myClaimEpoch[n] = 0 /\ advOwn[n][1] = W_NONE /\ advOwn[n][3] > 0
            /\ \A a \in Anchors : ribPeer[n][a][1] # HOST_NONE /\ ribGrt[n][a][2] > advOwn[n][3]
            /\ advOwn' = [advOwn EXCEPT ![n] = NO_OWN]
            /\ ribOwn' = [ribOwn EXCEPT ![n][n] = NO_OWN]
            /\ UNCHANGED <<myClaimEpoch, advPeer, ribPeer>> )
    /\ quorumActive' = [quorumActive EXCEPT ![n] = TRUE]
    /\ leaseElapsed' = [leaseElapsed EXCEPT ![n] = 0]
    /\ UNCHANGED <<physVars, advGrt, durVars, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, localPhase, localEpoch,
                   fenceTimer, pinElapsed, inHold, holdElapsed>>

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
    /\ UNCHANGED <<physVars, advPeer, advGrt, durVars, ribPeer, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, localEpoch, myClaimEpoch, tmrVars>>

PodBecomeReady(n) ==
    /\ alive[n]
    /\ localPhase[n] = PH_RUNNING
    /\ LET newO == <<W_READY, advOwn[n][2], advOwn[n][3]>>
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_READY]
          /\ advOwn'     = [advOwn     EXCEPT ![n] = newO]
          /\ ribOwn'     = [ribOwn     EXCEPT ![n][n] = newO]
    /\ UNCHANGED <<physVars, advPeer, advGrt, durVars, ribPeer, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, localEpoch, myClaimEpoch, tmrVars>>

PodStopComplete(n) ==
    /\ alive[n]
    /\ localPhase[n] = PH_STOPPING
    /\ LET newO == <<W_NONE, 0, Max(advOwn[n][3], localEpoch[n])>>
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_STOPPED]
          /\ localEpoch' = [localEpoch EXCEPT ![n] = 0]
          /\ advOwn'     = [advOwn     EXCEPT ![n] = newO]
          /\ ribOwn'     = [ribOwn     EXCEPT ![n][n] = newO]
    /\ UNCHANGED <<physVars, advPeer, advGrt, durVars, ribPeer, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, myClaimEpoch, tmrVars>>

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
    /\ (~FAULTS_AFTER_OWNED \/ ClusterRibConverged)
    /\ LET newO == <<W_WAKING, advOwn[n][2], advOwn[n][3]>>
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_WAKING]
          /\ advOwn'     = [advOwn     EXCEPT ![n] = newO]
          /\ ribOwn'     = [ribOwn     EXCEPT ![n][n] = newO]
    /\ UNCHANGED <<physVars, advPeer, advGrt, durVars, ribPeer, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, localEpoch, myClaimEpoch, tmrVars>>

LazyPodIdleSleep(n) ==
    /\ PodStartup = "sleep"
    /\ lazyCount < MAX_LAZY_CYCLES
    /\ (~FAULTS_AFTER_OWNED \/ (evictCount = 0 /\ drainCount = 0 /\ ClusterRibConverged))
    /\ alive[n] /\ quorumActive[n] /\ ~drained[n] /\ ~masked[n]
    /\ localPhase[n] = PH_READY
    /\ LET newO == <<W_PAUSED, advOwn[n][2], advOwn[n][3]>>
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_PAUSED]
          /\ advOwn'     = [advOwn     EXCEPT ![n] = newO]
          /\ ribOwn'     = [ribOwn     EXCEPT ![n][n] = newO]
          /\ lazyCount'  = lazyCount + 1
    /\ UNCHANGED <<alive, reachable, partitionCount, crashCount, evictCount, drainCount,
                   advPeer, advGrt, durVars, ribPeer, ribGrt,
                   drained, masked, autoUnevict, evictEpoch, localEpoch, myClaimEpoch, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 10: EvictPod & CausalAutoUnevict (Bug7 & Bug8 fixed!)
\* -------------------------------------------------------------------------
EvictPod(n) ==
    /\ evictCount < MAX_EVICTS
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ (~FAULTS_AFTER_OWNED \/ (ClusterRibConverged /\ localPhase[n] \in {PH_PAUSED, PH_WAKING, PH_READY}))
    /\ alive[n] /\ n \in InstalledOn /\ ~masked[n]
    /\ localPhase[n] \in {PH_STARTING, PH_PAUSED, PH_WAKING, PH_RUNNING, PH_READY}
    /\ LET evEp     == Max(1, localEpoch[n])
           isPaused == localPhase[n] = PH_PAUSED
           newPr    == <<advPeer[n][1], FALSE, evEp, advPeer[n][4]>>
           newO     == IF isPaused THEN <<W_NONE, 0, Max(advOwn[n][3], localEpoch[n])>> ELSE advOwn[n]
       IN /\ masked'      = [masked      EXCEPT ![n] = TRUE]
          /\ autoUnevict' = [autoUnevict EXCEPT ![n] = TRUE]
          /\ evictEpoch'  = [evictEpoch  EXCEPT ![n] = evEp]
          /\ advPeer'     = [advPeer     EXCEPT ![n] = newPr]
          /\ ribPeer'     = [ribPeer     EXCEPT ![n][n] = newPr]
          /\ localPhase'  = [localPhase  EXCEPT ![n] = IF isPaused THEN PH_STOPPED ELSE PH_STOPPING]
          /\ localEpoch'  = [localEpoch  EXCEPT ![n] = IF isPaused THEN 0 ELSE localEpoch[n]]
          /\ advOwn'      = [advOwn      EXCEPT ![n] = newO]
          /\ ribOwn'      = [ribOwn      EXCEPT ![n][n] = newO]
          /\ evictCount'  = evictCount + 1
    /\ UNCHANGED <<alive, reachable, partitionCount, crashCount, drainCount, lazyCount,
                   advGrt, durVars, ribGrt, drained, myClaimEpoch, tmrVars>>

CausalAutoUnevict(n) ==
    /\ alive[n] /\ autoUnevict[n] /\ masked[n] /\ ~drained[n]
    /\ localPhase[n] = PH_STOPPED
    /\ \E h \in Nodes \ {n} :
          /\ ribPeer[n][h][1] # HOST_NONE
          /\ ribOwn[n][h][1] = W_READY
          /\ ribOwn[n][h][2] > evictEpoch[n]
          /\ ribOwn[n][h][3] < ribOwn[n][h][2]
    /\ LET newPr == <<advPeer[n][1], TRUE, 0, advPeer[n][4]>>
       IN /\ masked'      = [masked      EXCEPT ![n] = FALSE]
          /\ autoUnevict' = [autoUnevict EXCEPT ![n] = FALSE]
          /\ evictEpoch'  = [evictEpoch  EXCEPT ![n] = 0]
          /\ advPeer'     = [advPeer     EXCEPT ![n] = newPr]
          /\ ribPeer'     = [ribPeer     EXCEPT ![n][n] = newPr]
    /\ UNCHANGED <<physVars, advOwn, advGrt, durVars, ribOwn, ribGrt,
                   drained, localPhase, localEpoch, myClaimEpoch, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 11: DrainNode & UndrainNode (Bug7 fixed!)
\* -------------------------------------------------------------------------
FaultAllowed ==
    ~FAULTS_AFTER_OWNED \/ (ClusterRibConverged /\ \E h \in Nodes : localPhase[h] \in {PH_PAUSED, PH_WAKING, PH_READY})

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
    /\ UNCHANGED <<alive, reachable, partitionCount, crashCount, evictCount, lazyCount,
                   advGrt, durVars, ribGrt, masked, autoUnevict, evictEpoch, tmrVars>>

UndrainNode(n) ==
    /\ alive[n] /\ drained[n] /\ localPhase[n] = PH_STOPPED
    /\ (~FAULTS_AFTER_OWNED \/ (ClusterRibConverged /\ \E m \in Nodes \ {n} : localPhase[m] \in {PH_PAUSED, PH_READY}))
    /\ LET newPr == <<HOST_READY, advPeer[n][2], advPeer[n][3], advPeer[n][4]>>
       IN /\ drained' = [drained EXCEPT ![n] = FALSE]
          /\ advPeer' = [advPeer EXCEPT ![n] = newPr]
          /\ ribPeer' = [ribPeer EXCEPT ![n][n] = newPr]
    /\ UNCHANGED <<physVars, advOwn, advGrt, durVars, ribOwn, ribGrt,
                   masked, autoUnevict, evictEpoch, localPhase, localEpoch, myClaimEpoch, tmrVars>>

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
    /\ UNCHANGED <<physVars, advVars, durVars, locVars, tmrVars>>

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
    /\ alive[n] /\ reachable[n] = Nodes
    /\ LET newReach == [x \in Nodes |-> IF x = n THEN {n} ELSE reachable[x] \ {n}]
       IN /\ reachable' = newReach
          /\ ClearUnreachableRib(newReach)
    /\ partitionCount' = partitionCount + 1
    /\ UNCHANGED <<alive, crashCount, evictCount, drainCount, lazyCount,
                   advVars, durVars, locVars, tmrVars>>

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
    /\ UNCHANGED <<alive, crashCount, evictCount, drainCount, lazyCount,
                   advVars, durVars, locVars, tmrVars>>

PartitionSettled ==
    /\ ClusterRibConverged
    /\ \E h \in Nodes : alive[h] /\ localPhase[h] \in {PH_PAUSED, PH_READY}
    /\ ~\E n \in Nodes : alive[n] /\ localPhase[n] = PH_FENCING
    /\ ~\E n \in Nodes : alive[n] /\ quorumActive[n] /\ ~LeaseQuorum(n) /\ leaseElapsed[n] < StopDeadline
    /\ ~\E a \in Anchors : alive[a] /\ inHold[a] /\ holdElapsed[a] < TAKEOVER_HOLD
    /\ ~\E a \in Anchors :
          alive[a] /\ eorSynced[a] /\ RawQuorum(a)
          /\ persistedGrant[a][1] > 0 /\ advGrt[a] # NO_GRT
          /\ ribPeer[a][persistedGrant[a][1]][1] = HOST_NONE
          /\ pinElapsed[a] < GRANT_PIN_GRACE

HealNetwork ==
    /\ \E x, y \in Nodes : alive[x] /\ alive[y] /\ y \notin reachable[x]
    /\ (~FAULTS_AFTER_OWNED \/ PartitionSettled)
    /\ reachable' = [x \in Nodes |-> IF alive[x] THEN { y \in Nodes : alive[y] } ELSE {}]
    /\ UNCHANGED <<alive, partitionCount, crashCount, evictCount, drainCount, lazyCount,
                   advVars, durVars, ribVars, locVars, tmrVars>>

HostCrash(n) ==
    /\ crashCount < MAX_CRASHES
    /\ TotalFaults < MAX_TOTAL_FAULTS
    /\ FaultAllowed
    /\ alive[n]
    /\ LET newReach == [x \in Nodes |-> IF x = n THEN {} ELSE reachable[x] \ {n}]
       IN /\ alive'        = [alive        EXCEPT ![n] = FALSE]
          /\ reachable'    = newReach
          /\ ClearUnreachableRib(newReach)
          /\ advPeer'      = [advPeer      EXCEPT ![n] = NO_PEER]
          /\ advOwn'       = [advOwn       EXCEPT ![n] = NO_OWN]
          /\ advGrt'       = [advGrt       EXCEPT ![n] = NO_GRT]
          /\ drained'      = [drained      EXCEPT ![n] = FALSE]
          /\ masked'       = [masked       EXCEPT ![n] = FALSE]
          /\ autoUnevict'  = [autoUnevict  EXCEPT ![n] = FALSE]
          /\ evictEpoch'   = [evictEpoch   EXCEPT ![n] = 0]
          /\ localPhase'   = [localPhase   EXCEPT ![n] = PH_STOPPED]
          /\ localEpoch'   = [localEpoch   EXCEPT ![n] = 0]
          /\ myClaimEpoch' = [myClaimEpoch EXCEPT ![n] = 0]
          /\ quorumActive' = [quorumActive EXCEPT ![n] = FALSE]
          /\ leaseElapsed' = [leaseElapsed EXCEPT ![n] = 0]
          /\ fenceTimer'   = [fenceTimer   EXCEPT ![n] = 0]
          /\ pinElapsed'   = IF n \in Anchors THEN [pinElapsed  EXCEPT ![n] = 0]     ELSE pinElapsed
          /\ inHold'       = IF n \in Anchors THEN [inHold      EXCEPT ![n] = FALSE] ELSE inHold
          /\ holdElapsed'  = IF n \in Anchors THEN [holdElapsed EXCEPT ![n] = 0]     ELSE holdElapsed
          /\ eorSynced'    = IF n \in Anchors THEN [eorSynced   EXCEPT ![n] = FALSE] ELSE eorSynced
          /\ crashCount'   = crashCount + 1
    /\ UNCHANGED <<partitionCount, evictCount, drainCount, lazyCount,
                   persistedGrant, persistedSplit, grantHistory>>

\* On reboot (Catch 5): anchors start with eorSynced = FALSE and advGrt = NO_GRT;
\* they must complete EOR before voting, never double-vote in persistedGrant,
\* and run a fresh full TAKEOVER_HOLD if withdrawing an un-released grant.
HostRecover(n) ==
    /\ ~alive[n]
    /\ (~FAULTS_AFTER_OWNED \/ (ClusterRibConverged /\ \E m \in Nodes \ {n} : alive[m] /\ localPhase[m] \in {PH_PAUSED, PH_READY}))
    /\ LET liveNow == { x \in Nodes : alive[x] \/ x = n }
           pPr     == <<HOST_READY, (n \in InstalledOn), 0, 0>>
       IN /\ alive'     = [alive     EXCEPT ![n] = TRUE]
          /\ reachable' = [x \in Nodes |-> IF x = n THEN liveNow
                                           ELSE IF alive[x] THEN reachable[x] \cup {n}
                                           ELSE {}]
          /\ advPeer'   = [advPeer   EXCEPT ![n] = pPr]
          /\ advGrt'    = [advGrt    EXCEPT ![n] = NO_GRT]
          /\ ribPeer'   = [ribPeer   EXCEPT ![n] = [s \in Nodes |-> IF s = n THEN pPr ELSE NO_PEER]]
          /\ ribOwn'    = [ribOwn    EXCEPT ![n] = [s \in Nodes |-> NO_OWN]]
          /\ ribGrt'    = [ribGrt    EXCEPT ![n] = [s \in Nodes |-> NO_GRT]]
    /\ UNCHANGED <<partitionCount, crashCount, evictCount, drainCount, lazyCount,
                   advOwn, durVars, locVars, tmrVars>>

\* -------------------------------------------------------------------------
\* Action 14: Global bounded relative time Tick (fencing inequality + pin grace)
\* -------------------------------------------------------------------------
\* In the timing inequality DETECT_LAG + LEASE_TIME + FENCE_TIME < TAKEOVER_HOLD,
\* DETECT_LAG bounds the delay for a live owner to observe a reachable anchor's
\* withdrawal/reassignment of its grant (already included in StopDeadline).
GrantRevokeUnseen ==
    \E o \in Nodes :
        alive[o] /\ (localPhase[o] # PH_STOPPED \/ myClaimEpoch[o] > 0)
        /\ \E a \in (reachable[o] \cap Anchors) \ {o} :
              /\ ribGrt[o][a][1] = o
              /\ (advGrt[a][1] # o
                  \/ advGrt[a][2] < (IF localPhase[o] # PH_STOPPED THEN localEpoch[o] ELSE myClaimEpoch[o]))

Tick ==
    /\ ~FenceOverdue
    /\ ~PinOverdue
    /\ ~GrantRevokeUnseen
    /\ ( (\E n \in Nodes : alive[n] /\ quorumActive[n] /\ ~LeaseQuorum(n) /\ leaseElapsed[n] < StopDeadline)
         \/ (\E n \in Nodes : alive[n] /\ localPhase[n] = PH_FENCING /\ fenceTimer[n] > 0)
         \/ (\E a \in Anchors : alive[a] /\ eorSynced[a] /\ RawQuorum(a)
                                /\ persistedGrant[a][1] > 0 /\ advGrt[a] # NO_GRT
                                /\ ribPeer[a][persistedGrant[a][1]][1] = HOST_NONE
                                /\ pinElapsed[a] < GRANT_PIN_GRACE)
         \/ (\E a \in Anchors : alive[a] /\ inHold[a] /\ holdElapsed[a] < TAKEOVER_HOLD) )
    /\ leaseElapsed' = [n \in Nodes |->
                          IF alive[n] /\ quorumActive[n] /\ ~LeaseQuorum(n) /\ leaseElapsed[n] < StopDeadline
                          THEN leaseElapsed[n] + 1 ELSE leaseElapsed[n]]
    /\ fenceTimer'   = [n \in Nodes |->
                          IF alive[n] /\ localPhase[n] = PH_FENCING /\ fenceTimer[n] > 0
                          THEN fenceTimer[n] - 1 ELSE fenceTimer[n]]
    /\ pinElapsed'   = [a \in Anchors |->
                          IF alive[a] /\ eorSynced[a] /\ RawQuorum(a)
                             /\ persistedGrant[a][1] > 0 /\ advGrt[a] # NO_GRT
                             /\ ribPeer[a][persistedGrant[a][1]][1] = HOST_NONE
                             /\ pinElapsed[a] < GRANT_PIN_GRACE
                          THEN pinElapsed[a] + 1 ELSE pinElapsed[a]]
    /\ holdElapsed'  = [a \in Anchors |->
                          IF alive[a] /\ inHold[a] /\ holdElapsed[a] < TAKEOVER_HOLD
                          THEN holdElapsed[a] + 1 ELSE holdElapsed[a]]
    /\ UNCHANGED <<physVars, advVars, durVars, ribVars, locVars, quorumActive, inHold>>

\* Terminal converged healthy state (avoids false bounded-model deadlocks;
\* FALSE whenever any node is down, partitioned, drained, masked, unconverged,
\* or the pod is not in READY/PAUSED).
QuiescentDone ==
    /\ \E n \in Nodes : alive[n] /\ localPhase[n] \in {PH_READY, PH_PAUSED}
    /\ \A n \in Nodes : alive[n] /\ ~drained[n] /\ ~masked[n]
    /\ \A a \in Anchors : eorSynced[a]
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
    /\ \A a \in Anchors : WF_vars(AnchorReconcile(a))
    /\ WF_vars(HealNetwork)
    /\ WF_vars(Tick)

Spec == Init /\ [][Next]_vars /\ Fairness

\* Finite-horizon constraint for safety configs with ALLOW_LINK_PARTITION = TRUE
\* (stops exploration at MAX_EPOCH without weakening QuiescentDone or deadlock checks)
EpochConstraint ==
    \A a \in Anchors : persistedGrant[a][2] < MAX_EPOCH

\* -------------------------------------------------------------------------
\* Safety Invariants
\* -------------------------------------------------------------------------
TypeOK ==
    /\ alive \in [Nodes -> BOOLEAN]
    /\ reachable \in [Nodes -> SUBSET Nodes]
    /\ partitionCount \in 0..MAX_PARTITIONS
    /\ crashCount \in 0..MAX_CRASHES
    /\ evictCount \in 0..MAX_EVICTS
    /\ drainCount \in 0..MAX_DRAINS
    /\ lazyCount \in 0..MAX_LAZY_CYCLES
    /\ advPeer \in [Nodes -> PeerDomain]
    /\ advOwn \in [Nodes -> OwnDomain]
    /\ advGrt \in [Nodes -> GrtDomain]
    /\ persistedGrant \in [Anchors -> DurDomain]
    /\ persistedSplit \in [Anchors -> Epochs]
    /\ grantHistory \in [Anchors -> [1..MAX_EPOCH -> ({0} \cup Nodes)]]
    /\ eorSynced \in [Anchors -> BOOLEAN]
    /\ drained \in [Nodes -> BOOLEAN]
    /\ masked \in [Nodes -> BOOLEAN]
    /\ autoUnevict \in [Nodes -> BOOLEAN]
    /\ evictEpoch \in [Nodes -> Epochs]
    /\ localPhase \in [Nodes -> AllPhases]
    /\ localEpoch \in [Nodes -> Epochs]
    /\ myClaimEpoch \in [Nodes -> Epochs]
    /\ quorumActive \in [Nodes -> BOOLEAN]
    /\ leaseElapsed \in [Nodes -> 0..StopDeadline]
    /\ fenceTimer \in [Nodes -> 0..FENCE_TIME]
    /\ pinElapsed \in [Anchors -> 0..GRANT_PIN_GRACE]
    /\ inHold \in [Anchors -> BOOLEAN]
    /\ holdElapsed \in [Anchors -> 0..TAKEOVER_HOLD]

AtMostOneRunningOwner ==
    \A n1, n2 \in Nodes :
        (localPhase[n1] \in ActiveContainerPhases /\ localPhase[n2] \in ActiveContainerPhases)
        => n1 = n2

AtMostOneExclusiveOwner ==
    \A n1, n2 \in Nodes :
        (localPhase[n1] # PH_STOPPED /\ localPhase[n2] # PH_STOPPED)
        => n1 = n2

AtMostOneMajorityPerEpoch ==
    \A e \in 1..MAX_EPOCH, s1, s2 \in Nodes :
        ( 2 * Cardinality({ a \in Anchors : grantHistory[a][e] = s1 }) > 3
          /\ 2 * Cardinality({ a \in Anchors : grantHistory[a][e] = s2 }) > 3 )
        => s1 = s2

DrainedHostAcquiresNoNewPods ==
    \A n \in Nodes : drained[n] => myClaimEpoch[n] = 0

NoRunningWithoutQuorumAfterLease ==
    \A n \in Nodes :
        (~quorumActive[n] /\ fenceTimer[n] = 0 /\ localPhase[n] # PH_FENCING)
        => localPhase[n] = PH_STOPPED

SingleGrantPerAnchorPerEpoch ==
    [][ \A a \in Anchors :
          /\ persistedGrant'[a][2] >= persistedGrant[a][2]
          /\ (persistedGrant'[a][2] = persistedGrant[a][2] => persistedGrant'[a][1] = persistedGrant[a][1])
          /\ \A e \in 1..MAX_EPOCH :
               grantHistory[a][e] # 0 => grantHistory'[a][e] = grantHistory[a][e]
      ]_vars

CausalAutoUnevictOnlyOnNewerReady ==
    [][ \A n \in Nodes :
          (alive[n] /\ alive'[n] /\ evictEpoch[n] > 0 /\ evictEpoch'[n] = 0)
          => \E h \in Nodes \ {n} :
               ribPeer[n][h][1] # HOST_NONE /\ ribOwn[n][h][1] = W_READY
               /\ ribOwn[n][h][2] > evictEpoch[n]
               /\ ribOwn[n][h][3] < ribOwn[n][h][2]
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
