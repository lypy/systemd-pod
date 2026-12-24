--------------------------- MODULE PodMeshV05Core ---------------------------
(***************************************************************************)
(* systemd-pod v0.5.0 Anchorless Deterministic Leaderless Protocol         *)
(* (100% Facts-Only SAFI 133 + Pure Local Silent SETTLE_TICKS +            *)
(*  Socket Activation + Unconditional Watchdog/BMP Local Fencing)          *)
(*                                                                         *)
(* Completely self-contained (EXTENDS Integers, FiniteSets only).          *)
(* Determinism over coordination:                                          *)
(*   Zero anchors, zero CLAIM_GRANT, zero W_CLAIMING on the wire, zero     *)
(*   epochs, zero SPLIT_VOID, zero boot cooldown, zero SAFI 1 REAL_VIP     *)
(*   interlock, zero periodic idle BGP ticks.                              *)
(*                                                                         *)
(* Architecture modeled:                                                   *)
(*   1. Facts-Only SAFI 133 Fabric & Core Route Reflectors (USE_CORE_RR):  *)
(*      - Hosts dual-homed to core switches (cr-00/cr-01) reflecting       *)
(*        SAFI 133 (factual HOST_CAPACITY/drained + factual pod states     *)
(*        {NONE, OWNED_PAUSED, WAKING, OWNED_RUNNING, READY, VETOED}) with *)
(*        BGP Graceful Restart DISABLED.                                   *)
(*      - Socket-activated pods maintain SAFI 1 WAKE_VIP (4294967295:196:10*)
(*        LOCAL_PREF 10) + kernel table-196 wake route while PAUSED/WAKING *)
(*        and during idle exit; WAKE_VIP never blocks failover.            *)
(*      - Bounded asynchronous BGP propagation (PROP_DELAY ticks).         *)
(*      - USE_CORE_RR = TRUE structurally forbids non-transitive lateral   *)
(*        splits; USE_CORE_RR = FALSE /\ ALLOW_LATERAL_SPLIT = TRUE        *)
(*        enables lateral pair splits for adversarial verification.        *)
(*   2. Orthogonal Ownership vs Local Execution (IS_LAZY):                 *)
(*      - Solver treats OWNED_PAUSED, WAKING, OWNED_RUNNING, READY         *)
(*        identically as OWNED (no pre-emption, tie-break).                *)
(*      - Socket-activated lifecycle (OWNED_PAUSED <-> WAKING <->          *)
(*        OWNED_RUNNING <-> READY) runs locally on owner with zero         *)
(*        election/settle and strict make-before-break wake/table-196      *)
(*        handoffs in both directions.                                     *)
(*   3. Pure Local Silent SETTLE_TICKS (> 2 * PROP_DELAY) + No Pre-emption:*)
(*      - Zero BGP wire messages during settle. Each host runs a purely    *)
(*        local silent settleTimer whenever deterministic place()          *)
(*        continuously selects self (quorum held, eligible, ~drained,      *)
(*        ~vetoed, no peer OWNED, uniform TAKEOVER_HOLD elapsed,           *)
(*        BestHost = self).                                                *)
(*      - Any observed fact change where place() no longer selects self    *)
(*        silently resets settleTimer := 0 (zero wire churn).              *)
(*      - At settleTimer = SETTLE_TICKS continuously, host promotes        *)
(*        directly from W_NONE -> W_OWNED_PAUSED (lazy) or                 *)
(*        W_OWNED_RUNNING (active).                                        *)
(*      - Simplified DualOwnedTieBreakYield withdraws advPod/advWakeVip/   *)
(*        hasWakeRoute immediately and fences locally if ever dual-owned.  *)
(*   4. Drain / Evict / Self-Fence / Watchdog / BMP Crash from ALL 4       *)
(*      Sub-States:                                                        *)
(*      - Voluntary drain/evict cancels mid-WAKING cleanly when            *)
(*        CLEAN_MIDWAKE_CANCEL = TRUE (FALSE reproduces orphaned BUG).     *)
(*      - Quorum-loss self-fence, systemd WatchdogSec fence, and           *)
(*        mesh-bmp crash (~bmpAlive / exit-code) unconditionally fence all *)
(*        owned sub-states including PH_READY, flushing table-196 wake     *)
(*        route and withdrawing WAKE_VIP.                                  *)
(*   5. Uniform Ungraceful TAKEOVER_HOLD on PAUSED & Silent Promote:       *)
(*      - Same TAKEOVER_HOLD applies whenever an observed OWNED peer       *)
(*        disappears ungracefully (including OWNED_PAUSED when             *)
(*        HOLD_ON_PAUSED = TRUE) AND whenever any live eligible peer       *)
(*        disappears ungracefully while the pod is unowned (sealing the    *)
(*        <PROP_DELAY silent-promote-then-partition window).               *)
(*      - Fencing inequality:                                              *)
(*          DETECT_LAG + Max(LEASE_TICKS, WATCHDOG_TICKS) + FENCE_TICKS    *)
(*            < TAKEOVER_HOLD                                              *)
(*   6. Epochless Veto Kinds (HEALTH vs VOLUNTARY vs STICKY):              *)
(*      - Wire advertises VETOED (zero epochs); local vetoKind distinguishes*)
(*        "HEALTH" (runtime mask; clears ONLY when a peer reaches READY),  *)
(*        "VOLUNTARY" (runtime mask; clears on any peer OWNED sub-state),  *)
(*        and "STICKY" (persistent /etc mask; survives reboot and never    *)
(*        auto-unevicts).                                                  *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Hosts,                           \* Ordered set of integer host IDs (e.g. {1, 2, 3})
    IS_LAZY,                         \* TRUE: socket-activated pod; FALSE: always-active pod
    USE_CORE_RR,                     \* TRUE: core switch RRs (symmetric partitions only)
    PROP_DELAY,                      \* Bounded async BGP propagation delay in ticks (>= 0)
    SETTLE_TICKS,                    \* Pure local silent settle window in ticks (>= 0)
    DETECT_LAG,                      \* BGP hold + detection lag ticks (>= 0)
    LEASE_TICKS,                     \* Owner quorum-loss lease ticks (>= 1)
    WATCHDOG_TICKS,                  \* Systemd WatchdogSec timeout ticks (>= 1)
    FENCE_TICKS,                     \* Container SIGKILL / fence completion ticks (>= 1)
    TAKEOVER_HOLD,                   \* Ungraceful disappearance hold-down ticks (>= 0)
    HOLD_ON_PAUSED,                  \* TRUE: uniform hold even if last seen OWNED_PAUSED
    WATCHDOG_FENCE_ENABLED,          \* TRUE: systemd WatchdogSec fences hung reconciler
    UNSAFE_HEALTH_UNEVICT_ON_PAUSED, \* FALSE: HEALTH veto never clears on peer OWNED_PAUSED
    CLEAN_MIDWAKE_CANCEL,            \* TRUE: mid-WAKING drain/evict cleans OWNED/WAKE_VIP/route
    ALLOW_LATERAL_SPLIT,             \* TRUE (with ~USE_CORE_RR): non-transitive lateral split
    ALLOW_RECONCILER_HANG,           \* TRUE: inject mesh-bmp reconciler hang faults
    ALLOW_BMP_CRASH,                 \* TRUE: inject mesh-bmp daemon crash faults
    ALLOW_HEALTH_FAIL,               \* TRUE: inject container health failure (mesh-stepdown@)
    ALLOW_STICKY_VETO,               \* TRUE: inject persistent /etc mask (STICKY veto)
    POD_ALWAYS_UNHEALTHY,            \* TRUE: broken pod never reaches READY (tests no ping-pong)
    MAX_FAULTS,                      \* Fault budget (partitions, crashes, hangs, bmp, health)
    MAX_DRAINS,                      \* Voluntary drain + voluntary evict budget
    MAX_WAKES,                       \* Lazy pod NFLOG wake budget
    ASYNC_BOOT                       \* TRUE: cold boot with initially empty peer RIBs

ASSUME /\ Hosts # {}
       /\ \A h \in Hosts : h \in Int /\ h > 0
       /\ Cardinality(Hosts) >= 2
       /\ IS_LAZY \in BOOLEAN
       /\ USE_CORE_RR \in BOOLEAN
       /\ PROP_DELAY \in Int /\ PROP_DELAY >= 0
       /\ SETTLE_TICKS \in Int /\ SETTLE_TICKS >= 0
       /\ DETECT_LAG \in Int /\ DETECT_LAG >= 0
       /\ LEASE_TICKS \in Int /\ LEASE_TICKS >= 1
       /\ WATCHDOG_TICKS \in Int /\ WATCHDOG_TICKS >= 1
       /\ FENCE_TICKS \in Int /\ FENCE_TICKS >= 1
       /\ TAKEOVER_HOLD \in Int /\ TAKEOVER_HOLD >= 0
       /\ HOLD_ON_PAUSED \in BOOLEAN
       /\ WATCHDOG_FENCE_ENABLED \in BOOLEAN
       /\ UNSAFE_HEALTH_UNEVICT_ON_PAUSED \in BOOLEAN
       /\ CLEAN_MIDWAKE_CANCEL \in BOOLEAN
       /\ ALLOW_LATERAL_SPLIT \in BOOLEAN
       /\ ALLOW_RECONCILER_HANG \in BOOLEAN
       /\ ALLOW_BMP_CRASH \in BOOLEAN
       /\ ALLOW_HEALTH_FAIL \in BOOLEAN
       /\ ALLOW_STICKY_VETO \in BOOLEAN
       /\ POD_ALWAYS_UNHEALTHY \in BOOLEAN
       /\ MAX_FAULTS \in Int /\ MAX_FAULTS >= 0
       /\ MAX_DRAINS \in Int /\ MAX_DRAINS >= 0
       /\ MAX_WAKES \in Int /\ MAX_WAKES >= 0
       /\ ASYNC_BOOT \in BOOLEAN

\* -------------------------------------------------------------------------
\* 100% Facts-Only Wire-State & Local Execution-Phase Encodings
\* (ZERO W_CLAIMING on the wire!)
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

PodWireStates   == {
    W_NONE, W_OWNED_PAUSED, W_WAKING, W_OWNED_RUNNING, W_READY, W_VETOED
}
OwnedWireStates == {W_OWNED_PAUSED, W_WAKING, W_OWNED_RUNNING, W_READY}

PH_STOPPED  == "STOPPED"
PH_PAUSED   == "PAUSED"
PH_WAKING   == "WAKING"
PH_RUNNING  == "RUNNING"
PH_READY    == "READY"
PH_STOPPING == "STOPPING"
PH_FENCING  == "FENCING"

AllPhases             == {
    PH_STOPPED, PH_PAUSED, PH_WAKING, PH_RUNNING,
    PH_READY, PH_STOPPING, PH_FENCING
}
OwnedPhases           == {PH_PAUSED, PH_WAKING, PH_RUNNING, PH_READY}
ActiveContainerPhases == {PH_WAKING, PH_RUNNING, PH_READY, PH_STOPPING, PH_FENCING}

VetoKinds == {"NONE", "HEALTH", "VOLUNTARY", "STICKY"}

\* Combined fencing deadlines
LeaseDeadline    == DETECT_LAG + LEASE_TICKS
WatchdogDeadline == DETECT_LAG + WATCHDOG_TICKS

\* -------------------------------------------------------------------------
\* Exact HostBetter / BestHost deterministic placement comparator
\* (verbatim from PodMeshCommon.tla; uniform single-pod headroom breaks ties
\*  by h1 < h2)
\* -------------------------------------------------------------------------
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

HostMaxMem == [h \in Hosts |-> 4]
HostMaxCpu == [h \in Hosts |-> 4]
HostRemMem == [h \in Hosts |-> 4]
HostRemCpu == [h \in Hosts |-> 4]

HostBetterId(h1, h2) ==
    HostBetter(h1, HostRemMem[h1], HostRemCpu[h1], HostMaxMem[h1], HostMaxCpu[h1],
               h2, HostRemMem[h2], HostRemCpu[h2], HostMaxMem[h2], HostMaxCpu[h2])

BestEligibleHost(Cands) ==
    BestHost(Cands, HostRemMem, HostRemCpu, HostMaxMem, HostMaxCpu)

\* -------------------------------------------------------------------------
\* State variables
\* -------------------------------------------------------------------------
VARIABLES
    \* Physical / network / daemon health & fault budgets
    alive,            \* [Hosts -> BOOLEAN] host OS powered on
    bmpAlive,         \* [Hosts -> BOOLEAN] host mesh-bmp daemon running
    reconcilerHung,   \* [Hosts -> BOOLEAN] mesh-bmp event loop frozen
    reachable,        \* [Hosts -> SUBSET Hosts] bidirectional BGP reachability
    isolated,         \* SUBSET Hosts symmetrically isolated from core RRs
    faultCount,       \* 0..MAX_FAULTS
    drainCount,       \* 0..MAX_DRAINS
    wakeCount,        \* 0..MAX_WAKES

    \* Originated facts-only advertisements (SAFI 133 + SAFI 1 WAKE_VIP)
    advHost,          \* [Hosts -> HostStates]    SAFI 133 HOST_CAPACITY
    advPod,           \* [Hosts -> PodWireStates] SAFI 133 POD_RECORD (NO W_CLAIMING!)
    advWakeVip,       \* [Hosts -> BOOLEAN]       SAFI 1 WAKE_VIP (4294967295:196:10, LP 10)

    \* Per-observer asynchronous RIB views + bounded propagation age
    ribHost,          \* [Hosts -> [Hosts -> HostStates]]
    ribPod,           \* [Hosts -> [Hosts -> PodWireStates]]
    ribWakeVip,       \* [Hosts -> [Hosts -> BOOLEAN]]
    dirtyAge,         \* [Hosts -> [Hosts -> 0..PROP_DELAY]]

    \* Local execution, wake route (table 196), drain & epochless veto state
    drained,          \* [Hosts -> BOOLEAN]
    vetoKind,         \* [Hosts -> VetoKinds] ("NONE" | "HEALTH" | "VOLUNTARY" | "STICKY")
    failedSinceReady, \* [Hosts -> BOOLEAN] ghost tracker for HealthVetoNoPingPong
    localPhase,       \* [Hosts -> AllPhases]
    hasWakeRoute,     \* [Hosts -> BOOLEAN] kernel table 196 -> pod-wake0/NFLOG
    idleExiting,      \* [Hosts -> BOOLEAN] make-before-break READY -> PAUSED handoff

    \* Pure local timers (silent settleTimer never advertised on wire!)
    quorumActive,     \* [Hosts -> BOOLEAN]
    settleTimer,      \* [Hosts -> 0..SETTLE_TICKS] PURE LOCAL SILENT TIMER
    leaseTimer,       \* [Hosts -> 0..LeaseDeadline]
    watchdogTimer,    \* [Hosts -> 0..WatchdogDeadline]
    fenceTimer,       \* [Hosts -> 0..FENCE_TICKS]
    inHold,           \* [Hosts -> BOOLEAN]
    holdTimer         \* [Hosts -> 0..TAKEOVER_HOLD]

physVars == <<alive, bmpAlive, reconcilerHung, reachable, isolated,
              faultCount, drainCount, wakeCount>>
advVars  == <<advHost, advPod, advWakeVip>>
ribVars  == <<ribHost, ribPod, ribWakeVip, dirtyAge>>
locVars  == <<drained, vetoKind, failedSinceReady, localPhase, hasWakeRoute, idleExiting>>
tmrVars  == <<quorumActive, settleTimer, leaseTimer, watchdogTimer,
              fenceTimer, inHold, holdTimer>>
vars     == <<physVars, advVars, ribVars, locVars, tmrVars>>

\* -------------------------------------------------------------------------
\* View, quorum, interlock, deterministic place() & propagation helpers
\* -------------------------------------------------------------------------
PeerDirty(o, s) ==
    \/ ribHost[o][s]    # advHost[s]
    \/ ribPod[o][s]     # advPod[s]
    \/ ribWakeVip[o][s] # advWakeVip[s]

DirtyAfter(o, s, rH, rP, rW, aH, aP, aW, reach) ==
    /\ o # s
    /\ s \in reach[o]
    /\ ( \/ rH[o][s] # aH[s]
         \/ rP[o][s] # aP[s]
         \/ rW[o][s] # aW[s] )

CleanDirtyAge(rH, rP, rW, aH, aP, aW, reach) ==
    IF PROP_DELAY = 0 THEN dirtyAge
    ELSE [o \in Hosts |-> [s \in Hosts |->
        IF DirtyAfter(o, s, rH, rP, rW, aH, aP, aW, reach)
        THEN dirtyAge[o][s]
        ELSE 0]]

VisibleLiveHosts(h) ==
    { s \in Hosts : ribHost[h][s] \in {HOST_READY, HOST_STOPPED} }

HasQuorum(h) ==
    /\ ribHost[h][h] \in {HOST_READY, HOST_STOPPED}
    /\ 2 * Cardinality(VisibleLiveHosts(h)) > Cardinality(Hosts)

ConnectedToCore(h) ==
    /\ alive[h]
    /\ h \notin isolated
    /\ \E p \in Hosts \ {h} : alive[p] /\ p \in reachable[h]

ObservedOwners(h) ==
    { s \in Hosts :
        ribHost[h][s] \in {HOST_READY, HOST_STOPPED}
        /\ ribPod[h][s] \in OwnedWireStates }

HasObservedOwner(h) == ObservedOwners(h) # {}

\* Pure local deterministic placement function evaluated on observed facts ONLY
PlaceSelectsSelfWith(o, al, ba, rh, rH, rP, dr, vk, lp, ih) ==
    /\ al[o] /\ ba[o] /\ ~rh[o]
    /\ rH[o][o] \in {HOST_READY, HOST_STOPPED}
    /\ 2 * Cardinality({ s \in Hosts : rH[o][s] \in {HOST_READY, HOST_STOPPED} }) > Cardinality(Hosts)
    /\ ~dr[o]
    /\ vk[o] = "NONE"
    /\ lp[o] = PH_STOPPED
    /\ ~\E s \in Hosts : rH[o][s] \in {HOST_READY, HOST_STOPPED} /\ rP[o][s] \in OwnedWireStates
    /\ ~ih[o]
    /\ LET elig == { s \in Hosts : rH[o][s] = HOST_READY /\ rP[o][s] # W_VETOED }
       IN o \in elig /\ BestEligibleHost(elig) = o

PlaceSelectsSelf(h) ==
    PlaceSelectsSelfWith(h, alive, bmpAlive, reconcilerHung,
                         ribHost, ribPod,
                         drained, vetoKind, localPhase, inHold)

\* Synchronous silent settleTimer reset whenever observed facts change so
\* place() no longer selects self (zero wire traffic; guarantees continuous settle!)
SyncSettleTimers(al, ba, rh, rH, rP, dr, vk, lp, ih) ==
    [o \in Hosts |->
        IF settleTimer[o] = 0 THEN 0
        ELSE IF PlaceSelectsSelfWith(o, al, ba, rh, rH, rP, dr, vk, lp, ih)
             THEN settleTimer[o]
             ELSE 0]

\* Uniform ungraceful TAKEOVER_HOLD trigger (Admin Detail 3 + silent-settle safety):
\* Fires on observer o when any peer s disappears ungracefully from SAFI 133 whose
\* last observed state was:
\*   - W_WAKING / W_OWNED_RUNNING / W_READY, OR
\*   - W_OWNED_PAUSED (when HOLD_ON_PAUSED = TRUE), OR
\*   - an eligible HOST_READY peer while the pod was unowned (~HasObservedOwner(o)),
\*     sealing the <PROP_DELAY silent-promote-then-partition window with zero W_CLAIMING!
NeedsHoldOnLoss(o, lostSet) ==
    \E s \in lostSet \ {o} :
        /\ ribHost[o][s] \in {HOST_READY, HOST_STOPPED}
        /\ ( ribPod[o][s] \in {W_WAKING, W_OWNED_RUNNING, W_READY}
             \/ (HOLD_ON_PAUSED /\ ribPod[o][s] = W_OWNED_PAUSED)
             \/ (~HasObservedOwner(o) /\ ribHost[o][s] = HOST_READY /\ ribPod[o][s] # W_VETOED) )

\* WatchdogSec armed whenever reconciler is hung, quorum is lost while owning
\* (runs in parallel with leaseTimer so partition-then-hang stays within
\* DETECT_LAG + Max(LEASE_TICKS, WATCHDOG_TICKS) + FENCE_TICKS), or mesh-bmp
\* exited/crashed (~bmpAlive, e.g. exit-code) while owning any sub-state
\* including PH_READY.
WatchdogArmed(h) ==
    /\ alive[h]
    /\ WATCHDOG_FENCE_ENABLED
    /\ localPhase[h] # PH_FENCING
    /\ ( reconcilerHung[h]
         \/ (bmpAlive[h] /\ quorumActive[h] /\ ~HasQuorum(h)
             /\ localPhase[h] \in (OwnedPhases \cup {PH_STOPPING}))
         \/ (~bmpAlive[h]
             /\ localPhase[h] \in (OwnedPhases \cup {PH_STOPPING})) )

CanTickSettle(h) ==
    /\ PlaceSelectsSelf(h)
    /\ settleTimer[h] < SETTLE_TICKS

NeedLeaseTick(h) ==
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ quorumActive[h] /\ ~HasQuorum(h)
    /\ localPhase[h] \in (OwnedPhases \cup {PH_STOPPING})
    /\ leaseTimer[h] < LeaseDeadline

PropOverdue ==
    \E o \in Hosts :
        alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
        /\ \E s \in reachable[o] \ {o} :
             PeerDirty(o, s) /\ dirtyAge[o][s] >= PROP_DELAY

LeaseFenceOverdue(h) ==
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ ~HasQuorum(h)
    /\ ( (quorumActive[h] /\ localPhase[h] \in (OwnedPhases \cup {PH_STOPPING})
          /\ leaseTimer[h] >= LeaseDeadline)
         \/ (~quorumActive[h] /\ localPhase[h] \in (OwnedPhases \cup {PH_STOPPING})) )

WatchdogOverdue(h) ==
    WatchdogArmed(h) /\ watchdogTimer[h] >= WatchdogDeadline

FinishFenceOverdue(h) ==
    alive[h] /\ localPhase[h] = PH_FENCING /\ fenceTimer[h] = 0

ClusterConverged ==
    \A o \in Hosts :
        (alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]) =>
            \A s \in reachable[o] \ {o} : ~PeerDirty(o, s)

\* -------------------------------------------------------------------------
\* Initial state
\* -------------------------------------------------------------------------
Init ==
    /\ alive            = [h \in Hosts |-> TRUE]
    /\ bmpAlive         = [h \in Hosts |-> TRUE]
    /\ reconcilerHung   = [h \in Hosts |-> FALSE]
    /\ reachable        = [h \in Hosts |-> Hosts]
    /\ isolated         = {}
    /\ faultCount       = 0
    /\ drainCount       = 0
    /\ wakeCount        = 0

    /\ advHost          = [h \in Hosts |-> HOST_READY]
    /\ advPod           = [h \in Hosts |-> W_NONE]
    /\ advWakeVip       = [h \in Hosts |-> FALSE]

    /\ ribHost          = [o \in Hosts |-> [s \in Hosts |->
                             IF ~ASYNC_BOOT \/ o = s THEN HOST_READY ELSE HOST_NONE]]
    /\ ribPod           = [o \in Hosts |-> [s \in Hosts |-> W_NONE]]
    /\ ribWakeVip       = [o \in Hosts |-> [s \in Hosts |-> FALSE]]
    /\ dirtyAge         = [o \in Hosts |-> [s \in Hosts |-> 0]]

    /\ drained          = [h \in Hosts |-> FALSE]
    /\ vetoKind         = [h \in Hosts |-> "NONE"]
    /\ failedSinceReady = [h \in Hosts |-> FALSE]
    /\ localPhase       = [h \in Hosts |-> PH_STOPPED]
    /\ hasWakeRoute     = [h \in Hosts |-> FALSE]
    /\ idleExiting      = [h \in Hosts |-> FALSE]

    /\ quorumActive     = [h \in Hosts |-> TRUE]
    /\ settleTimer      = [h \in Hosts |-> 0]
    /\ leaseTimer       = [h \in Hosts |-> 0]
    /\ watchdogTimer    = [h \in Hosts |-> 0]
    /\ fenceTimer       = [h \in Hosts |-> 0]
    /\ inHold           = [h \in Hosts |-> FALSE]
    /\ holdTimer        = [h \in Hosts |-> 0]

\* -------------------------------------------------------------------------
\* Action 1: RefreshQuorum (restore active quorum & pet lease/watchdog timers)
\* -------------------------------------------------------------------------
RefreshQuorum(h) ==
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ HasQuorum(h)
    /\ (~quorumActive[h] \/ leaseTimer[h] > 0 \/ watchdogTimer[h] > 0)
    /\ quorumActive'  = [quorumActive  EXCEPT ![h] = TRUE]
    /\ leaseTimer'    = [leaseTimer    EXCEPT ![h] = 0]
    /\ watchdogTimer' = [watchdogTimer EXCEPT ![h] = 0]
    /\ UNCHANGED <<physVars, advVars, ribVars, locVars,
                   settleTimer, fenceTimer, inHold, holdTimer>>

\* -------------------------------------------------------------------------
\* Action 2: ReconcileOwnership (direct promotion after continuous silent
\*           SETTLE_TICKS, plus defensive DualOwnedTieBreakYield safety valve)
\* -------------------------------------------------------------------------
PromotePod(h) ==
    /\ PlaceSelectsSelf(h)
    /\ settleTimer[h] >= SETTLE_TICKS
    /\ LET newPhase == IF IS_LAZY THEN PH_PAUSED      ELSE PH_RUNNING
           newWire  == IF IS_LAZY THEN W_OWNED_PAUSED ELSE W_OWNED_RUNNING
           newWake  == IS_LAZY
           newAdvP  == [advPod     EXCEPT ![h] = newWire]
           newRibP  == [ribPod     EXCEPT ![h][h] = newWire]
           newAdvW  == [advWakeVip EXCEPT ![h] = newWake]
           newRibW  == [ribWakeVip EXCEPT ![h][h] = newWake]
       IN /\ localPhase'   = [localPhase   EXCEPT ![h] = newPhase]
          /\ hasWakeRoute' = [hasWakeRoute EXCEPT ![h] = newWake]
          /\ advPod'       = newAdvP
          /\ ribPod'       = newRibP
          /\ advWakeVip'   = newAdvW
          /\ ribWakeVip'   = newRibW
          /\ dirtyAge'     = CleanDirtyAge(ribHost, newRibP, newRibW,
                                           advHost, newAdvP, newAdvW, reachable)
          /\ settleTimer'  = [settleTimer  EXCEPT ![h] = 0]
          /\ quorumActive' = [quorumActive EXCEPT ![h] = TRUE]
          /\ leaseTimer'   = [leaseTimer   EXCEPT ![h] = 0]
          /\ watchdogTimer'= [watchdogTimer EXCEPT ![h] = 0]
    /\ UNCHANGED <<physVars, advHost, ribHost,
                   drained, vetoKind, failedSinceReady, idleExiting, fenceTimer, inHold, holdTimer>>

DualOwnedTieBreakYield(h) ==
    /\ localPhase[h] \in OwnedPhases
    /\ \E p \in Hosts \ {h} :
         /\ ribHost[h][p] \in {HOST_READY, HOST_STOPPED}
         /\ ribPod[h][p] \in OwnedWireStates
         /\ HostBetterId(p, h)
    /\ LET isPaused == localPhase[h] = PH_PAUSED
           newPhase == IF isPaused THEN PH_STOPPED ELSE PH_FENCING
           newW     == IF vetoKind[h] # "NONE" THEN W_VETOED ELSE W_NONE
           newAdvP  == [advPod     EXCEPT ![h] = newW]
           newRibP  == [ribPod     EXCEPT ![h][h] = newW]
           newAdvW  == [advWakeVip EXCEPT ![h] = FALSE]
           newRibW  == [ribWakeVip EXCEPT ![h][h] = FALSE]
       IN /\ localPhase'   = [localPhase   EXCEPT ![h] = newPhase]
          /\ hasWakeRoute' = [hasWakeRoute EXCEPT ![h] = FALSE]
          /\ idleExiting'  = [idleExiting  EXCEPT ![h] = FALSE]
          /\ advPod'       = newAdvP
          /\ ribPod'       = newRibP
          /\ advWakeVip'   = newAdvW
          /\ ribWakeVip'   = newRibW
          /\ dirtyAge'     = CleanDirtyAge(ribHost, newRibP, newRibW,
                                           advHost, newAdvP, newAdvW, reachable)
          /\ fenceTimer'   = [fenceTimer   EXCEPT ![h] = IF isPaused THEN fenceTimer[h] ELSE FENCE_TICKS]
    /\ UNCHANGED <<physVars, advHost, ribHost,
                   drained, vetoKind, failedSinceReady,
                   quorumActive, settleTimer, leaseTimer, watchdogTimer, inHold, holdTimer>>

ReconcileOwnership(h) ==
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ (PromotePod(h) \/ DualOwnedTieBreakYield(h))

\* -------------------------------------------------------------------------
\* Actions 3-9: Local Pod Execution & Make-Before-Break Socket Lifecycle
\*              (purely local on owner; zero election / zero settleTimer!)
\* -------------------------------------------------------------------------
NflogWake(h) ==
    /\ IS_LAZY
    /\ wakeCount < MAX_WAKES
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ quorumActive[h] /\ ~drained[h] /\ vetoKind[h] = "NONE"
    /\ localPhase[h] = PH_PAUSED
    /\ hasWakeRoute[h]
    /\ LET newAdvP == [advPod EXCEPT ![h] = W_WAKING]
           newRibP == [ribPod EXCEPT ![h][h] = W_WAKING]
       IN /\ localPhase' = [localPhase EXCEPT ![h] = PH_WAKING]
          /\ advPod'     = newAdvP
          /\ ribPod'     = newRibP
          /\ dirtyAge'   = CleanDirtyAge(ribHost, newRibP, ribWakeVip,
                                         advHost, newAdvP, advWakeVip, reachable)
          /\ wakeCount'  = wakeCount + 1
    /\ UNCHANGED <<alive, bmpAlive, reconcilerHung, reachable, isolated, faultCount, drainCount,
                   advHost, advWakeVip, ribHost, ribWakeVip,
                   drained, vetoKind, failedSinceReady, hasWakeRoute, idleExiting, tmrVars>>

ContainerStarted(h) ==
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ localPhase[h] = PH_WAKING
    /\ ~drained[h] /\ vetoKind[h] = "NONE"
    /\ LET newAdvP == [advPod EXCEPT ![h] = W_OWNED_RUNNING]
           newRibP == [ribPod EXCEPT ![h][h] = W_OWNED_RUNNING]
       IN /\ localPhase' = [localPhase EXCEPT ![h] = PH_RUNNING]
          /\ advPod'     = newAdvP
          /\ ribPod'     = newRibP
          /\ dirtyAge'   = CleanDirtyAge(ribHost, newRibP, ribWakeVip,
                                         advHost, newAdvP, advWakeVip, reachable)
    /\ UNCHANGED <<physVars, advHost, advWakeVip,
                   ribHost, ribWakeVip,
                   drained, vetoKind, failedSinceReady, hasWakeRoute, idleExiting, tmrVars>>

\* Make-before-break Step 1 (RUNNING -> READY):
\* Enter PH_READY / W_READY FIRST while WAKE_VIP & table-196 remain active.
ContainerBecomeReady(h) ==
    /\ ~POD_ALWAYS_UNHEALTHY
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ localPhase[h] = PH_RUNNING
    /\ ~drained[h] /\ vetoKind[h] = "NONE"
    /\ LET newAdvP == [advPod EXCEPT ![h] = W_READY]
           newRibP == [ribPod EXCEPT ![h][h] = W_READY]
       IN /\ localPhase'       = [localPhase EXCEPT ![h] = PH_READY]
          /\ advPod'           = newAdvP
          /\ ribPod'           = newRibP
          /\ dirtyAge'         = CleanDirtyAge(ribHost, newRibP, ribWakeVip,
                                               advHost, newAdvP, advWakeVip, reachable)
          /\ failedSinceReady' = [x \in Hosts |-> IF x = h THEN failedSinceReady[x] ELSE FALSE]
    /\ UNCHANGED <<physVars, advHost, advWakeVip, ribHost, ribWakeVip,
                   drained, vetoKind, hasWakeRoute, idleExiting, tmrVars>>

\* Make-before-break Step 2 (READY):
\* ONLY AFTER container is PH_READY, withdraw WAKE_VIP and flush table-196 route.
DropWakeAfterReady(h) ==
    /\ IS_LAZY
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ localPhase[h] = PH_READY
    /\ ~idleExiting[h]
    /\ (advWakeVip[h] \/ hasWakeRoute[h])
    /\ LET newAdvW == [advWakeVip EXCEPT ![h] = FALSE]
           newRibW == [ribWakeVip EXCEPT ![h][h] = FALSE]
       IN /\ hasWakeRoute' = [hasWakeRoute EXCEPT ![h] = FALSE]
          /\ advWakeVip'   = newAdvW
          /\ ribWakeVip'   = newRibW
          /\ dirtyAge'     = CleanDirtyAge(ribHost, ribPod, newRibW,
                                           advHost, advPod, newAdvW, reachable)
    /\ UNCHANGED <<physVars, advHost, advPod, ribHost, ribPod,
                   drained, vetoKind, failedSinceReady, localPhase, idleExiting, tmrVars>>

\* Make-before-break Clean Idle Exit Step 1 (READY -> preparing PAUSED):
\* Install table-196 wake route + advertise WAKE_VIP FIRST while container stays READY.
BeginIdleExit(h) ==
    /\ IS_LAZY
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ quorumActive[h] /\ ~drained[h] /\ vetoKind[h] = "NONE"
    /\ localPhase[h] = PH_READY
    /\ ~idleExiting[h]
    /\ ~advWakeVip[h] /\ ~hasWakeRoute[h]
    /\ \A o \in reachable[h] \ {h} :
         (alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]) => ~PeerDirty(o, h)
    /\ LET newAdvW == [advWakeVip EXCEPT ![h] = TRUE]
           newRibW == [ribWakeVip EXCEPT ![h][h] = TRUE]
       IN /\ idleExiting'  = [idleExiting  EXCEPT ![h] = TRUE]
          /\ hasWakeRoute' = [hasWakeRoute EXCEPT ![h] = TRUE]
          /\ advWakeVip'   = newAdvW
          /\ ribWakeVip'   = newRibW
          /\ dirtyAge'     = CleanDirtyAge(ribHost, ribPod, newRibW,
                                           advHost, advPod, newAdvW, reachable)
    /\ UNCHANGED <<physVars, advHost, advPod, ribHost, ribPod,
                   drained, vetoKind, failedSinceReady, localPhase, tmrVars>>

\* Make-before-break Clean Idle Exit Step 2 (READY -> OWNED_PAUSED):
\* Stop container while keeping WAKE_VIP + table 196; stays OWNED_PAUSED with zero election.
FinishIdleExit(h) ==
    /\ IS_LAZY
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ localPhase[h] = PH_READY
    /\ idleExiting[h]
    /\ hasWakeRoute[h] /\ advWakeVip[h]
    /\ LET newAdvP == [advPod EXCEPT ![h] = W_OWNED_PAUSED]
           newRibP == [ribPod EXCEPT ![h][h] = W_OWNED_PAUSED]
       IN /\ localPhase'  = [localPhase  EXCEPT ![h] = PH_PAUSED]
          /\ idleExiting' = [idleExiting EXCEPT ![h] = FALSE]
          /\ advPod'      = newAdvP
          /\ ribPod'      = newRibP
          /\ dirtyAge'    = CleanDirtyAge(ribHost, newRibP, ribWakeVip,
                                          advHost, newAdvP, advWakeVip, reachable)
    /\ UNCHANGED <<physVars, advHost, advWakeVip, ribHost, ribWakeVip,
                   drained, vetoKind, failedSinceReady, hasWakeRoute, tmrVars>>

PodStopComplete(h) ==
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ localPhase[h] = PH_STOPPING
    /\ LET newW    == IF vetoKind[h] # "NONE" THEN W_VETOED ELSE W_NONE
           newAdvP == [advPod     EXCEPT ![h] = newW]
           newRibP == [ribPod     EXCEPT ![h][h] = newW]
           newAdvW == [advWakeVip EXCEPT ![h] = FALSE]
           newRibW == [ribWakeVip EXCEPT ![h][h] = FALSE]
       IN /\ localPhase'   = [localPhase   EXCEPT ![h] = PH_STOPPED]
          /\ hasWakeRoute' = [hasWakeRoute EXCEPT ![h] = FALSE]
          /\ idleExiting'  = [idleExiting  EXCEPT ![h] = FALSE]
          /\ advPod'       = newAdvP
          /\ ribPod'       = newRibP
          /\ advWakeVip'   = newAdvW
          /\ ribWakeVip'   = newRibW
          /\ dirtyAge'     = CleanDirtyAge(ribHost, newRibP, newRibW,
                                           advHost, newAdvP, newAdvW, reachable)
    /\ UNCHANGED <<physVars, advHost, ribHost,
                   drained, vetoKind, failedSinceReady, tmrVars>>

\* -------------------------------------------------------------------------
\* Actions 10-12: Self-Fencing (Quorum Loss) & WatchdogSec Fencing
\*                from ALL 4 Sub-States (flushing wake route + VIPs!)
\* -------------------------------------------------------------------------
StartSelfFence(h) ==
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ ~HasQuorum(h)
    /\ localPhase[h] \in (OwnedPhases \cup {PH_STOPPING})
    /\ (~quorumActive[h] \/ leaseTimer[h] >= LeaseDeadline)
    /\ LET needsKill == localPhase[h] \in {PH_WAKING, PH_RUNNING, PH_READY, PH_STOPPING}
           newPhase  == IF needsKill THEN PH_FENCING ELSE PH_STOPPED
           newW      == IF needsKill THEN advPod[h]
                        ELSE IF vetoKind[h] # "NONE" THEN W_VETOED ELSE W_NONE
           newAdvP   == [advPod     EXCEPT ![h] = newW]
           newRibP   == [ribPod     EXCEPT ![h][h] = newW]
           newAdvW   == [advWakeVip EXCEPT ![h] = FALSE]
           newRibW   == [ribWakeVip EXCEPT ![h][h] = FALSE]
       IN /\ quorumActive'  = [quorumActive  EXCEPT ![h] = FALSE]
          /\ leaseTimer'    = [leaseTimer    EXCEPT ![h] = 0]
          /\ watchdogTimer' = [watchdogTimer EXCEPT ![h] = 0]
          /\ settleTimer'   = [settleTimer   EXCEPT ![h] = 0]
          /\ inHold'        = [inHold        EXCEPT ![h] = FALSE]
          /\ holdTimer'     = [holdTimer     EXCEPT ![h] = 0]
          /\ fenceTimer'    = [fenceTimer    EXCEPT ![h] = IF needsKill THEN FENCE_TICKS ELSE 0]
          /\ localPhase'    = [localPhase    EXCEPT ![h] = newPhase]
          /\ hasWakeRoute'  = [hasWakeRoute  EXCEPT ![h] = FALSE]
          /\ idleExiting'   = [idleExiting   EXCEPT ![h] = FALSE]
          /\ advPod'        = newAdvP
          /\ ribPod'        = newRibP
          /\ advWakeVip'    = newAdvW
          /\ ribWakeVip'    = newRibW
          /\ dirtyAge'      = CleanDirtyAge(ribHost, newRibP, newRibW,
                                            advHost, newAdvP, newAdvW, reachable)
    /\ UNCHANGED <<physVars, advHost, ribHost,
                   drained, vetoKind, failedSinceReady>>

WatchdogFence(h) ==
    /\ WatchdogArmed(h)
    /\ watchdogTimer[h] >= WatchdogDeadline
    /\ LET needsKill == localPhase[h] \in {PH_WAKING, PH_RUNNING, PH_READY, PH_STOPPING}
           newPhase  == IF needsKill THEN PH_FENCING ELSE PH_STOPPED
           newBA     == [bmpAlive       EXCEPT ![h] = FALSE]
           newRH     == [reconcilerHung EXCEPT ![h] = FALSE]
           newLP     == [localPhase     EXCEPT ![h] = newPhase]
           newAdvH   == [advHost        EXCEPT ![h] = HOST_NONE]
           newAdvP   == [advPod         EXCEPT ![h] = W_NONE]
           newAdvW   == [advWakeVip     EXCEPT ![h] = FALSE]
           newRibH   == [o \in Hosts |-> [s \in Hosts |->
                           IF s = h THEN HOST_NONE ELSE ribHost[o][s]]]
           newRibP   == [o \in Hosts |-> [s \in Hosts |->
                           IF s = h THEN W_NONE ELSE ribPod[o][s]]]
           newRibW   == [o \in Hosts |-> [s \in Hosts |->
                           IF s = h THEN FALSE ELSE ribWakeVip[o][s]]]
           newInHold == [o \in Hosts |->
                           IF o = h THEN FALSE
                           ELSE IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                                   /\ NeedsHoldOnLoss(o, {h}) /\ TAKEOVER_HOLD > 0
                                THEN TRUE ELSE inHold[o]]
           newHoldT  == [o \in Hosts |->
                           IF o = h THEN 0
                           ELSE IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                                   /\ NeedsHoldOnLoss(o, {h}) /\ TAKEOVER_HOLD > 0
                                THEN 0 ELSE holdTimer[o]]
       IN /\ bmpAlive'       = newBA
          /\ reconcilerHung' = newRH
          /\ localPhase'     = newLP
          /\ hasWakeRoute'   = [hasWakeRoute   EXCEPT ![h] = FALSE]
          /\ idleExiting'    = [idleExiting    EXCEPT ![h] = FALSE]
          /\ advHost'        = newAdvH
          /\ advPod'         = newAdvP
          /\ advWakeVip'     = newAdvW
          /\ ribHost'        = newRibH
          /\ ribPod'         = newRibP
          /\ ribWakeVip'     = newRibW
          /\ dirtyAge'       = CleanDirtyAge(newRibH, newRibP, newRibW,
                                             newAdvH, newAdvP, newAdvW, reachable)
          /\ quorumActive'   = [quorumActive   EXCEPT ![h] = FALSE]
          /\ settleTimer'    = SyncSettleTimers(alive, newBA, newRH, newRibH, newRibP,
                                                drained, vetoKind,
                                                newLP, newInHold)
          /\ leaseTimer'     = [leaseTimer     EXCEPT ![h] = 0]
          /\ watchdogTimer'  = [watchdogTimer  EXCEPT ![h] = 0]
          /\ fenceTimer'     = [fenceTimer     EXCEPT ![h] = IF needsKill THEN FENCE_TICKS ELSE 0]
          /\ inHold'         = newInHold
          /\ holdTimer'      = newHoldT
    /\ UNCHANGED <<alive, reachable, isolated, faultCount, drainCount, wakeCount,
                   drained, vetoKind, failedSinceReady>>

FinishFence(h) ==
    /\ alive[h]
    /\ localPhase[h] = PH_FENCING
    /\ fenceTimer[h] = 0
    /\ LET newW    == IF ~bmpAlive[h] THEN W_NONE
                      ELSE IF vetoKind[h] # "NONE" THEN W_VETOED ELSE W_NONE
           newAdvP == [advPod     EXCEPT ![h] = newW]
           newRibP == [ribPod     EXCEPT ![h][h] = newW]
           newAdvW == [advWakeVip EXCEPT ![h] = FALSE]
           newRibW == [ribWakeVip EXCEPT ![h][h] = FALSE]
       IN /\ localPhase'   = [localPhase   EXCEPT ![h] = PH_STOPPED]
          /\ hasWakeRoute' = [hasWakeRoute EXCEPT ![h] = FALSE]
          /\ idleExiting'  = [idleExiting  EXCEPT ![h] = FALSE]
          /\ advPod'       = newAdvP
          /\ ribPod'       = newRibP
          /\ advWakeVip'   = newAdvW
          /\ ribWakeVip'   = newRibW
          /\ dirtyAge'     = CleanDirtyAge(ribHost, newRibP, newRibW,
                                           advHost, newAdvP, newAdvW, reachable)
    /\ UNCHANGED <<physVars, advHost, ribHost,
                   drained, vetoKind, failedSinceReady, tmrVars>>

\* -------------------------------------------------------------------------
\* Actions 13-17: Voluntary Drain / Evict (from ALL 4 sub-states, with
\*                CLEAN_MIDWAKE_CANCEL), PodHealthFail & Epochless AutoUnevict
\* -------------------------------------------------------------------------
DrainHost(h) ==
    /\ drainCount < MAX_DRAINS
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ ~drained[h]
    /\ localPhase[h] \in {PH_STOPPED, PH_PAUSED, PH_WAKING, PH_RUNNING, PH_READY}
    /\ LET isPaused    == localPhase[h] = PH_PAUSED
           isWaking    == localPhase[h] = PH_WAKING
           skipMidWake == isWaking /\ ~CLEAN_MIDWAKE_CANCEL
           isStoppable == (isWaking /\ CLEAN_MIDWAKE_CANCEL)
                          \/ localPhase[h] \in {PH_RUNNING, PH_READY}
           newPhase    == IF isPaused THEN PH_STOPPED
                          ELSE IF isStoppable THEN PH_STOPPING
                          ELSE localPhase[h]
           newW        == IF skipMidWake THEN advPod[h]
                          ELSE IF isStoppable THEN W_OWNED_RUNNING
                          ELSE IF vetoKind[h] # "NONE" THEN W_VETOED
                          ELSE W_NONE
           newWakeV    == IF skipMidWake THEN advWakeVip[h] ELSE FALSE
           newWakeR    == IF skipMidWake THEN hasWakeRoute[h] ELSE FALSE
           newAdvH     == [advHost    EXCEPT ![h] = HOST_STOPPED]
           newRibH     == [ribHost    EXCEPT ![h][h] = HOST_STOPPED]
           newAdvP     == [advPod     EXCEPT ![h] = newW]
           newRibP     == [ribPod     EXCEPT ![h][h] = newW]
           newAdvW     == [advWakeVip EXCEPT ![h] = newWakeV]
           newRibW     == [ribWakeVip EXCEPT ![h][h] = newWakeV]
       IN /\ drained'      = [drained      EXCEPT ![h] = TRUE]
          /\ localPhase'   = [localPhase   EXCEPT ![h] = newPhase]
          /\ hasWakeRoute' = [hasWakeRoute EXCEPT ![h] = newWakeR]
          /\ idleExiting'  = [idleExiting  EXCEPT ![h] = FALSE]
          /\ advHost'      = newAdvH
          /\ ribHost'      = newRibH
          /\ advPod'       = newAdvP
          /\ ribPod'       = newRibP
          /\ advWakeVip'   = newAdvW
          /\ ribWakeVip'   = newRibW
          /\ dirtyAge'     = CleanDirtyAge(newRibH, newRibP, newRibW,
                                           newAdvH, newAdvP, newAdvW, reachable)
          /\ settleTimer'  = [settleTimer  EXCEPT ![h] = 0]
          /\ drainCount'   = drainCount + 1
    /\ UNCHANGED <<alive, bmpAlive, reconcilerHung, reachable, isolated, faultCount, wakeCount,
                   vetoKind, failedSinceReady,
                   quorumActive, leaseTimer, watchdogTimer, fenceTimer, inHold, holdTimer>>

UndrainHost(h) ==
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ drained[h]
    /\ localPhase[h] = PH_STOPPED
    /\ LET newAdvH == [advHost EXCEPT ![h] = HOST_READY]
           newRibH == [ribHost EXCEPT ![h][h] = HOST_READY]
       IN /\ drained'  = [drained  EXCEPT ![h] = FALSE]
          /\ advHost'  = newAdvH
          /\ ribHost'  = newRibH
          /\ dirtyAge' = CleanDirtyAge(newRibH, ribPod, ribWakeVip,
                                       newAdvH, advPod, advWakeVip, reachable)
    /\ UNCHANGED <<physVars, advPod, advWakeVip,
                   ribPod, ribWakeVip,
                   vetoKind, failedSinceReady, localPhase, hasWakeRoute, idleExiting, tmrVars>>

VoluntaryEvict(h) ==
    /\ drainCount < MAX_DRAINS
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ ~drained[h]
    /\ vetoKind[h] = "NONE"
    /\ localPhase[h] \in OwnedPhases
    /\ LET isPaused    == localPhase[h] = PH_PAUSED
           isWaking    == localPhase[h] = PH_WAKING
           skipMidWake == isWaking /\ ~CLEAN_MIDWAKE_CANCEL
           isStoppable == (isWaking /\ CLEAN_MIDWAKE_CANCEL)
                          \/ localPhase[h] \in {PH_RUNNING, PH_READY}
           newPhase    == IF isPaused THEN PH_STOPPED
                          ELSE IF isStoppable THEN PH_STOPPING
                          ELSE localPhase[h]
           newW        == IF skipMidWake THEN advPod[h]
                          ELSE IF isStoppable THEN W_OWNED_RUNNING
                          ELSE W_VETOED
           newWakeV    == IF skipMidWake THEN advWakeVip[h] ELSE FALSE
           newWakeR    == IF skipMidWake THEN hasWakeRoute[h] ELSE FALSE
           newAdvP     == [advPod     EXCEPT ![h] = newW]
           newRibP     == [ribPod     EXCEPT ![h][h] = newW]
           newAdvW     == [advWakeVip EXCEPT ![h] = newWakeV]
           newRibW     == [ribWakeVip EXCEPT ![h][h] = newWakeV]
       IN /\ vetoKind'     = [vetoKind     EXCEPT ![h] = "VOLUNTARY"]
          /\ localPhase'   = [localPhase   EXCEPT ![h] = newPhase]
          /\ hasWakeRoute' = [hasWakeRoute EXCEPT ![h] = newWakeR]
          /\ idleExiting'  = [idleExiting  EXCEPT ![h] = FALSE]
          /\ advPod'       = newAdvP
          /\ ribPod'       = newRibP
          /\ advWakeVip'   = newAdvW
          /\ ribWakeVip'   = newRibW
          /\ dirtyAge'     = CleanDirtyAge(ribHost, newRibP, newRibW,
                                           advHost, newAdvP, newAdvW, reachable)
          /\ settleTimer'  = [settleTimer  EXCEPT ![h] = 0]
          /\ drainCount'   = drainCount + 1
    /\ UNCHANGED <<alive, bmpAlive, reconcilerHung, reachable, isolated, faultCount, wakeCount,
                   advHost, ribHost, drained, failedSinceReady,
                   quorumActive, leaseTimer, watchdogTimer, fenceTimer, inHold, holdTimer>>

\* Persistent /etc mask (STICKY): survives HostCrash/HostRecover and never auto-unevicts.
StickyEvict(h) ==
    /\ ALLOW_STICKY_VETO
    /\ drainCount < MAX_DRAINS
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ ~drained[h]
    /\ vetoKind[h] # "STICKY"
    /\ localPhase[h] \in {PH_STOPPED, PH_PAUSED, PH_WAKING, PH_RUNNING, PH_READY}
    /\ LET isPaused    == localPhase[h] = PH_PAUSED
           isWaking    == localPhase[h] = PH_WAKING
           skipMidWake == isWaking /\ ~CLEAN_MIDWAKE_CANCEL
           isStoppable == (isWaking /\ CLEAN_MIDWAKE_CANCEL)
                          \/ localPhase[h] \in {PH_RUNNING, PH_READY}
           newPhase    == IF isPaused THEN PH_STOPPED
                          ELSE IF isStoppable THEN PH_STOPPING
                          ELSE localPhase[h]
           newW        == IF skipMidWake THEN advPod[h]
                          ELSE IF isStoppable THEN W_OWNED_RUNNING
                          ELSE W_VETOED
           newWakeV    == IF skipMidWake THEN advWakeVip[h] ELSE FALSE
           newWakeR    == IF skipMidWake THEN hasWakeRoute[h] ELSE FALSE
           newAdvP     == [advPod     EXCEPT ![h] = newW]
           newRibP     == [ribPod     EXCEPT ![h][h] = newW]
           newAdvW     == [advWakeVip EXCEPT ![h] = newWakeV]
           newRibW     == [ribWakeVip EXCEPT ![h][h] = newWakeV]
       IN /\ vetoKind'         = [vetoKind         EXCEPT ![h] = "STICKY"]
          /\ failedSinceReady' = [failedSinceReady EXCEPT ![h] = FALSE]
          /\ localPhase'       = [localPhase       EXCEPT ![h] = newPhase]
          /\ hasWakeRoute'     = [hasWakeRoute     EXCEPT ![h] = newWakeR]
          /\ idleExiting'      = [idleExiting      EXCEPT ![h] = FALSE]
          /\ advPod'           = newAdvP
          /\ ribPod'           = newRibP
          /\ advWakeVip'       = newAdvW
          /\ ribWakeVip'       = newRibW
          /\ dirtyAge'         = CleanDirtyAge(ribHost, newRibP, newRibW,
                                               advHost, newAdvP, newAdvW, reachable)
          /\ settleTimer'      = [settleTimer      EXCEPT ![h] = 0]
          /\ drainCount'       = drainCount + 1
    /\ UNCHANGED <<alive, bmpAlive, reconcilerHung, reachable, isolated, faultCount, wakeCount,
                   advHost, ribHost, drained,
                   quorumActive, leaseTimer, watchdogTimer, fenceTimer, inHold, holdTimer>>

\* Health failure (mesh-stepdown@) on WAKING / RUNNING / READY -> HEALTH veto
PodHealthFail(h) ==
    /\ ALLOW_HEALTH_FAIL
    /\ (POD_ALWAYS_UNHEALTHY \/ faultCount < MAX_FAULTS)
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ ~drained[h]
    /\ vetoKind[h] = "NONE"
    /\ localPhase[h] \in {PH_WAKING, PH_RUNNING, PH_READY}
    /\ LET newAdvP == [advPod     EXCEPT ![h] = W_OWNED_RUNNING]
           newRibP == [ribPod     EXCEPT ![h][h] = W_OWNED_RUNNING]
           newAdvW == [advWakeVip EXCEPT ![h] = FALSE]
           newRibW == [ribWakeVip EXCEPT ![h][h] = FALSE]
       IN /\ vetoKind'         = [vetoKind         EXCEPT ![h] = "HEALTH"]
          /\ failedSinceReady' = [failedSinceReady EXCEPT ![h] = TRUE]
          /\ localPhase'       = [localPhase       EXCEPT ![h] = PH_STOPPING]
          /\ hasWakeRoute'     = [hasWakeRoute     EXCEPT ![h] = FALSE]
          /\ idleExiting'      = [idleExiting      EXCEPT ![h] = FALSE]
          /\ advPod'           = newAdvP
          /\ ribPod'           = newRibP
          /\ advWakeVip'       = newAdvW
          /\ ribWakeVip'       = newRibW
          /\ dirtyAge'         = CleanDirtyAge(ribHost, newRibP, newRibW,
                                               advHost, newAdvP, newAdvW, reachable)
          /\ settleTimer'      = [settleTimer      EXCEPT ![h] = 0]
          /\ faultCount'       = IF POD_ALWAYS_UNHEALTHY THEN faultCount ELSE faultCount + 1
    /\ UNCHANGED <<alive, bmpAlive, reconcilerHung, reachable, isolated, drainCount, wakeCount,
                   advHost, ribHost, drained,
                   quorumActive, leaseTimer, watchdogTimer, fenceTimer, inHold, holdTimer>>

\* Epochless AutoUnevict (Admin Detail 4):
\*   - VOLUNTARY clears safely on ANY peer OWNED sub-state (no-pre-emption holds pod there).
\*   - HEALTH clears ONLY on peer W_READY (NEVER on W_OWNED_PAUSED unless unsafe ablation enabled!).
AutoUnevict(h) ==
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ ~drained[h]
    /\ localPhase[h] = PH_STOPPED
    /\ vetoKind[h] \in {"HEALTH", "VOLUNTARY"}
    /\ ( (vetoKind[h] = "VOLUNTARY"
          /\ \E p \in Hosts \ {h} :
               ribHost[h][p] \in {HOST_READY, HOST_STOPPED}
               /\ ribPod[h][p] \in OwnedWireStates)
         \/ (vetoKind[h] = "HEALTH"
             /\ \E p \in Hosts \ {h} :
                  ribHost[h][p] \in {HOST_READY, HOST_STOPPED}
                  /\ ( ribPod[h][p] = W_READY
                       \/ (UNSAFE_HEALTH_UNEVICT_ON_PAUSED /\ ribPod[h][p] = W_OWNED_PAUSED) )) )
    /\ LET newAdvP == [advPod EXCEPT ![h] = W_NONE]
           newRibP == [ribPod EXCEPT ![h][h] = W_NONE]
       IN /\ vetoKind' = [vetoKind EXCEPT ![h] = "NONE"]
          /\ advPod'   = newAdvP
          /\ ribPod'   = newRibP
          /\ dirtyAge' = CleanDirtyAge(ribHost, newRibP, ribWakeVip,
                                       advHost, newAdvP, advWakeVip, reachable)
    /\ UNCHANGED <<physVars, advHost, advWakeVip,
                   ribHost, ribWakeVip,
                   drained, failedSinceReady, localPhase, hasWakeRoute, idleExiting, tmrVars>>

\* -------------------------------------------------------------------------
\* Actions 18-25: Network Partitions (Core RR Symmetric vs Lateral Split),
\*                Host Crash/Recover, Reconciler Hang, and mesh-bmp Crash
\* -------------------------------------------------------------------------
PartitionIsolate(h) ==
    /\ faultCount < MAX_FAULTS
    /\ alive[h]
    /\ h \notin isolated
    /\ Cardinality(reachable[h]) > 1
    /\ LET newReach  == [x \in Hosts |-> IF x = h THEN {h} ELSE reachable[x] \ {h}]
           newRibH   == [o \in Hosts |-> [s \in Hosts |->
                           IF s \in newReach[o] THEN ribHost[o][s] ELSE HOST_NONE]]
           newRibP   == [o \in Hosts |-> [s \in Hosts |->
                           IF s \in newReach[o] THEN ribPod[o][s] ELSE W_NONE]]
           newRibW   == [o \in Hosts |-> [s \in Hosts |->
                           IF s \in newReach[o] THEN ribWakeVip[o][s] ELSE FALSE]]
           newInHold == [o \in Hosts |->
                           IF o = h THEN FALSE
                           ELSE IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                                   /\ NeedsHoldOnLoss(o, reachable[o] \ newReach[o])
                                   /\ TAKEOVER_HOLD > 0
                                THEN TRUE ELSE inHold[o]]
           newHoldT  == [o \in Hosts |->
                           IF o = h THEN 0
                           ELSE IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                                   /\ NeedsHoldOnLoss(o, reachable[o] \ newReach[o])
                                   /\ TAKEOVER_HOLD > 0
                                THEN 0 ELSE holdTimer[o]]
       IN /\ reachable'    = newReach
          /\ isolated'     = isolated \cup {h}
          /\ ribHost'      = newRibH
          /\ ribPod'       = newRibP
          /\ ribWakeVip'   = newRibW
          /\ dirtyAge'     = CleanDirtyAge(newRibH, newRibP, newRibW,
                                           advHost, advPod, advWakeVip, newReach)
          /\ inHold'       = newInHold
          /\ holdTimer'    = newHoldT
          /\ settleTimer'  = SyncSettleTimers(alive, bmpAlive, reconcilerHung,
                                              newRibH, newRibP,
                                              drained, vetoKind, localPhase, newInHold)
          /\ faultCount'   = faultCount + 1
    /\ UNCHANGED <<alive, bmpAlive, reconcilerHung, drainCount, wakeCount,
                   advHost, advPod, advWakeVip, locVars,
                   quorumActive, leaseTimer, watchdogTimer, fenceTimer>>

\* Non-transitive lateral split between u and v (ONLY possible when ~USE_CORE_RR)
PartitionLateralSplit(u, v) ==
    /\ ~USE_CORE_RR /\ ALLOW_LATERAL_SPLIT
    /\ faultCount < MAX_FAULTS
    /\ u < v
    /\ alive[u] /\ alive[v]
    /\ v \in reachable[u]
    /\ LET newReach  == [x \in Hosts |->
                           IF x = u THEN reachable[u] \ {v}
                           ELSE IF x = v THEN reachable[v] \ {u}
                           ELSE reachable[x]]
           newRibH   == [o \in Hosts |-> [s \in Hosts |->
                           IF s \in newReach[o] THEN ribHost[o][s] ELSE HOST_NONE]]
           newRibP   == [o \in Hosts |-> [s \in Hosts |->
                           IF s \in newReach[o] THEN ribPod[o][s] ELSE W_NONE]]
           newRibW   == [o \in Hosts |-> [s \in Hosts |->
                           IF s \in newReach[o] THEN ribWakeVip[o][s] ELSE FALSE]]
           newInHold == [o \in Hosts |->
                           IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                              /\ NeedsHoldOnLoss(o, reachable[o] \ newReach[o])
                              /\ TAKEOVER_HOLD > 0
                           THEN TRUE ELSE inHold[o]]
           newHoldT  == [o \in Hosts |->
                           IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                              /\ NeedsHoldOnLoss(o, reachable[o] \ newReach[o])
                              /\ TAKEOVER_HOLD > 0
                           THEN 0 ELSE holdTimer[o]]
       IN /\ reachable'   = newReach
          /\ ribHost'     = newRibH
          /\ ribPod'      = newRibP
          /\ ribWakeVip'  = newRibW
          /\ dirtyAge'    = CleanDirtyAge(newRibH, newRibP, newRibW,
                                          advHost, advPod, advWakeVip, newReach)
          /\ inHold'      = newInHold
          /\ holdTimer'   = newHoldT
          /\ settleTimer' = SyncSettleTimers(alive, bmpAlive, reconcilerHung,
                                             newRibH, newRibP,
                                             drained, vetoKind, localPhase, newInHold)
          /\ faultCount'  = faultCount + 1
    /\ UNCHANGED <<alive, bmpAlive, reconcilerHung, isolated, drainCount, wakeCount,
                   advVars, locVars,
                   quorumActive, leaseTimer, watchdogTimer, fenceTimer>>

NetworkPartition ==
    /\ faultCount < MAX_FAULTS
    /\ ( (\E h \in Hosts : PartitionIsolate(h))
         \/ (\E u, v \in Hosts : PartitionLateralSplit(u, v)) )

HealNetwork ==
    /\ (isolated # {} \/ \E u, v \in Hosts : alive[u] /\ alive[v] /\ v \notin reachable[u])
    /\ LET newReach == [x \in Hosts |-> IF alive[x] THEN { y \in Hosts : alive[y] } ELSE {}]
       IN /\ reachable' = newReach
          /\ isolated'  = {}
          /\ dirtyAge'  = CleanDirtyAge(ribHost, ribPod, ribWakeVip,
                                        advHost, advPod, advWakeVip, newReach)
    /\ UNCHANGED <<alive, bmpAlive, reconcilerHung, faultCount, drainCount, wakeCount,
                   advVars, ribHost, ribPod, ribWakeVip, locVars, tmrVars>>

HostCrash(h) ==
    /\ faultCount < MAX_FAULTS
    /\ alive[h]
    /\ LET newAl     == [alive          EXCEPT ![h] = FALSE]
           newBA     == [bmpAlive       EXCEPT ![h] = FALSE]
           newRH     == [reconcilerHung EXCEPT ![h] = FALSE]
           newReach  == [x \in Hosts |-> IF x = h THEN {} ELSE reachable[x] \ {h}]
           newAdvH   == [advHost      EXCEPT ![h] = HOST_NONE]
           newAdvP   == [advPod       EXCEPT ![h] = W_NONE]
           newAdvW   == [advWakeVip   EXCEPT ![h] = FALSE]
           newRibH   == [o \in Hosts |-> [s \in Hosts |->
                           IF s \in newReach[o] THEN ribHost[o][s] ELSE HOST_NONE]]
           newRibP   == [o \in Hosts |-> [s \in Hosts |->
                           IF s \in newReach[o] THEN ribPod[o][s] ELSE W_NONE]]
           newRibW   == [o \in Hosts |-> [s \in Hosts |->
                           IF s \in newReach[o] THEN ribWakeVip[o][s] ELSE FALSE]]
           newDr     == [drained    EXCEPT ![h] = FALSE]
           newVK     == [vetoKind   EXCEPT ![h] = IF vetoKind[h] = "STICKY" THEN "STICKY" ELSE "NONE"]
           newLP     == [localPhase EXCEPT ![h] = PH_STOPPED]
           newInHold == [o \in Hosts |->
                           IF o = h THEN FALSE
                           ELSE IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                                   /\ NeedsHoldOnLoss(o, {h}) /\ TAKEOVER_HOLD > 0
                                THEN TRUE ELSE inHold[o]]
           newHoldT  == [o \in Hosts |->
                           IF o = h THEN 0
                           ELSE IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                                   /\ NeedsHoldOnLoss(o, {h}) /\ TAKEOVER_HOLD > 0
                                THEN 0 ELSE holdTimer[o]]
       IN /\ alive'            = newAl
          /\ bmpAlive'         = newBA
          /\ reconcilerHung'   = newRH
          /\ reachable'        = newReach
          /\ advHost'          = newAdvH
          /\ advPod'           = newAdvP
          /\ advWakeVip'       = newAdvW
          /\ ribHost'          = newRibH
          /\ ribPod'           = newRibP
          /\ ribWakeVip'       = newRibW
          /\ dirtyAge'         = CleanDirtyAge(newRibH, newRibP, newRibW,
                                               newAdvH, newAdvP, newAdvW, newReach)
          /\ drained'          = newDr
          /\ vetoKind'         = newVK
          /\ failedSinceReady' = [failedSinceReady EXCEPT ![h] = FALSE]
          /\ localPhase'       = newLP
          /\ hasWakeRoute'     = [hasWakeRoute     EXCEPT ![h] = FALSE]
          /\ idleExiting'      = [idleExiting      EXCEPT ![h] = FALSE]
          /\ quorumActive'     = [quorumActive     EXCEPT ![h] = FALSE]
          /\ settleTimer'      = SyncSettleTimers(newAl, newBA, newRH, newRibH, newRibP,
                                                  newDr, newVK,
                                                  newLP, newInHold)
          /\ leaseTimer'       = [leaseTimer       EXCEPT ![h] = 0]
          /\ watchdogTimer'    = [watchdogTimer    EXCEPT ![h] = 0]
          /\ fenceTimer'       = [fenceTimer       EXCEPT ![h] = 0]
          /\ inHold'           = newInHold
          /\ holdTimer'        = newHoldT
          /\ faultCount'       = faultCount + 1
    /\ UNCHANGED <<isolated, drainCount, wakeCount>>

\* Stateless reboot (ZERO boot cooldown, fresh empty peer RIBs!)
HostRecover(h) ==
    /\ ~alive[h]
    /\ LET livePeers == IF h \in isolated THEN {h}
                        ELSE { x \in Hosts : (alive[x] /\ x \notin isolated) \/ x = h }
           newReach  == [x \in Hosts |->
                           IF x = h THEN livePeers
                           ELSE IF alive[x] /\ x \in livePeers THEN reachable[x] \cup {h}
                           ELSE reachable[x]]
           newW      == IF vetoKind[h] = "STICKY" THEN W_VETOED ELSE W_NONE
           newAdvH   == [advHost EXCEPT ![h] = HOST_READY]
           newAdvP   == [advPod  EXCEPT ![h] = newW]
           newRibH   == [ribHost    EXCEPT ![h] = [s \in Hosts |-> IF s = h THEN HOST_READY ELSE HOST_NONE]]
           newRibP   == [ribPod     EXCEPT ![h] = [s \in Hosts |-> IF s = h THEN newW ELSE W_NONE]]
           newRibW   == [ribWakeVip EXCEPT ![h] = [s \in Hosts |-> FALSE]]
       IN /\ alive'      = [alive      EXCEPT ![h] = TRUE]
          /\ bmpAlive'   = [bmpAlive   EXCEPT ![h] = TRUE]
          /\ reachable'  = newReach
          /\ advHost'    = newAdvH
          /\ advPod'     = newAdvP
          /\ ribHost'    = newRibH
          /\ ribPod'     = newRibP
          /\ ribWakeVip' = newRibW
          /\ dirtyAge'   = CleanDirtyAge(newRibH, newRibP, newRibW,
                                         newAdvH, newAdvP, advWakeVip, newReach)
    /\ UNCHANGED <<reconcilerHung, isolated, faultCount, drainCount, wakeCount,
                   advWakeVip, locVars, tmrVars>>

\* Reconciler hang: mesh-bmp event loop freezes -> misses BGP keepalives (SAFI 133 drops),
\* while localPhase/container/hasWakeRoute stay frozen until WatchdogSec fences!
ReconcilerHang(h) ==
    /\ ALLOW_RECONCILER_HANG
    /\ faultCount < MAX_FAULTS
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ localPhase[h] \in OwnedPhases
    /\ LET newRH     == [reconcilerHung EXCEPT ![h] = TRUE]
           newAdvH   == [advHost    EXCEPT ![h] = HOST_NONE]
           newAdvP   == [advPod     EXCEPT ![h] = W_NONE]
           newAdvW   == [advWakeVip EXCEPT ![h] = FALSE]
           newRibH   == [o \in Hosts |-> [s \in Hosts |->
                           IF s = h THEN HOST_NONE ELSE ribHost[o][s]]]
           newRibP   == [o \in Hosts |-> [s \in Hosts |->
                           IF s = h THEN W_NONE ELSE ribPod[o][s]]]
           newRibW   == [o \in Hosts |-> [s \in Hosts |->
                           IF s = h THEN FALSE ELSE ribWakeVip[o][s]]]
           newInHold == [o \in Hosts |->
                           IF o = h THEN FALSE
                           ELSE IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                                   /\ NeedsHoldOnLoss(o, {h}) /\ TAKEOVER_HOLD > 0
                                THEN TRUE ELSE inHold[o]]
           newHoldT  == [o \in Hosts |->
                           IF o = h THEN 0
                           ELSE IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                                   /\ NeedsHoldOnLoss(o, {h}) /\ TAKEOVER_HOLD > 0
                                THEN 0 ELSE holdTimer[o]]
       IN /\ reconcilerHung' = newRH
          /\ advHost'        = newAdvH
          /\ advPod'         = newAdvP
          /\ advWakeVip'     = newAdvW
          /\ ribHost'        = newRibH
          /\ ribPod'         = newRibP
          /\ ribWakeVip'     = newRibW
          /\ dirtyAge'       = CleanDirtyAge(newRibH, newRibP, newRibW,
                                             newAdvH, newAdvP, newAdvW, reachable)
          /\ settleTimer'    = SyncSettleTimers(alive, bmpAlive, newRH, newRibH, newRibP,
                                                drained, vetoKind,
                                                localPhase, newInHold)
          /\ inHold'         = newInHold
          /\ holdTimer'      = newHoldT
          /\ faultCount'     = faultCount + 1
    /\ UNCHANGED <<alive, bmpAlive, reachable, isolated, drainCount, wakeCount,
                   locVars,
                   quorumActive, leaseTimer, watchdogTimer, fenceTimer>>

\* mesh-bmp daemon crash: drops host SAFI 133 + WAKE_VIP immediately;
\* WatchdogArmed unconditionally fences all owned sub-states (including PH_READY)
\* within WatchdogDeadline + FENCE_TICKS if mesh-bmp does not restart first.
BmpCrash(h) ==
    /\ ALLOW_BMP_CRASH
    /\ faultCount < MAX_FAULTS
    /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
    /\ localPhase[h] \in OwnedPhases
    /\ LET newBA     == [bmpAlive   EXCEPT ![h] = FALSE]
           newAdvH   == [advHost    EXCEPT ![h] = HOST_NONE]
           newAdvP   == [advPod     EXCEPT ![h] = W_NONE]
           newAdvW   == [advWakeVip EXCEPT ![h] = FALSE]
           newRibH   == [o \in Hosts |-> [s \in Hosts |->
                           IF s = h THEN HOST_NONE ELSE ribHost[o][s]]]
           newRibP   == [o \in Hosts |-> [s \in Hosts |->
                           IF s = h THEN W_NONE ELSE ribPod[o][s]]]
           newRibW   == [o \in Hosts |-> [s \in Hosts |->
                           IF s = h THEN FALSE ELSE ribWakeVip[o][s]]]
           newInHold == [o \in Hosts |->
                           IF o = h THEN FALSE
                           ELSE IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                                   /\ NeedsHoldOnLoss(o, {h}) /\ TAKEOVER_HOLD > 0
                                THEN TRUE ELSE inHold[o]]
           newHoldT  == [o \in Hosts |->
                           IF o = h THEN 0
                           ELSE IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                                   /\ NeedsHoldOnLoss(o, {h}) /\ TAKEOVER_HOLD > 0
                                THEN 0 ELSE holdTimer[o]]
       IN /\ bmpAlive'     = newBA
          /\ idleExiting'  = [idleExiting  EXCEPT ![h] = FALSE]
          /\ advHost'      = newAdvH
          /\ advPod'       = newAdvP
          /\ advWakeVip'   = newAdvW
          /\ ribHost'      = newRibH
          /\ ribPod'       = newRibP
          /\ ribWakeVip'   = newRibW
          /\ dirtyAge'     = CleanDirtyAge(newRibH, newRibP, newRibW,
                                           newAdvH, newAdvP, newAdvW, reachable)
          /\ quorumActive' = [quorumActive EXCEPT ![h] = FALSE]
          /\ settleTimer'  = SyncSettleTimers(alive, newBA, reconcilerHung, newRibH, newRibP,
                                              drained, vetoKind,
                                              localPhase, newInHold)
          /\ leaseTimer'   = [leaseTimer   EXCEPT ![h] = 0]
          /\ watchdogTimer'= [watchdogTimer EXCEPT ![h] = 0]
          /\ inHold'       = newInHold
          /\ holdTimer'    = newHoldT
          /\ faultCount'   = faultCount + 1
    /\ UNCHANGED <<alive, reconcilerHung, reachable, isolated, drainCount, wakeCount,
                   drained, vetoKind, failedSinceReady, localPhase, hasWakeRoute, fenceTimer>>

\* Systemd / admin stops orphaned READY container while mesh-bmp is down
OrphanStopContainer(h) ==
    /\ alive[h] /\ ~bmpAlive[h]
    /\ localPhase[h] = PH_READY
    /\ localPhase'   = [localPhase   EXCEPT ![h] = PH_STOPPED]
    /\ hasWakeRoute' = [hasWakeRoute EXCEPT ![h] = FALSE]
    /\ idleExiting'  = [idleExiting  EXCEPT ![h] = FALSE]
    /\ UNCHANGED <<physVars, advVars, ribVars,
                   drained, vetoKind, failedSinceReady, tmrVars>>

\* Systemd restarts mesh-bmp (hitlessly adopts running READY container, or starts fresh if STOPPED)
BmpRestart(h) ==
    /\ alive[h] /\ ~bmpAlive[h] /\ ~reconcilerHung[h]
    /\ localPhase[h] \in {PH_STOPPED, PH_READY}
    /\ LET isReady == localPhase[h] = PH_READY
           newH    == IF drained[h] THEN HOST_STOPPED ELSE HOST_READY
           newW    == IF isReady THEN W_READY
                      ELSE IF vetoKind[h] # "NONE" THEN W_VETOED ELSE W_NONE
           newAdvH == [advHost EXCEPT ![h] = newH]
           newAdvP == [advPod  EXCEPT ![h] = newW]
           newRibH == [ribHost    EXCEPT ![h] = [s \in Hosts |-> IF s = h THEN newH ELSE HOST_NONE]]
           newRibP == [ribPod     EXCEPT ![h] = [s \in Hosts |-> IF s = h THEN newW ELSE W_NONE]]
           newRibW == [ribWakeVip EXCEPT ![h] = [s \in Hosts |->
                         IF s = h THEN advWakeVip[h] ELSE FALSE]]
       IN /\ bmpAlive'      = [bmpAlive      EXCEPT ![h] = TRUE]
          /\ advHost'       = newAdvH
          /\ advPod'        = newAdvP
          /\ ribHost'       = newRibH
          /\ ribPod'        = newRibP
          /\ ribWakeVip'    = newRibW
          /\ dirtyAge'      = CleanDirtyAge(newRibH, newRibP, newRibW,
                                            newAdvH, newAdvP, advWakeVip, reachable)
          /\ quorumActive'  = [quorumActive  EXCEPT ![h] = isReady]
          /\ settleTimer'   = [settleTimer   EXCEPT ![h] = 0]
          /\ leaseTimer'    = [leaseTimer    EXCEPT ![h] = 0]
          /\ watchdogTimer' = [watchdogTimer EXCEPT ![h] = 0]
          /\ inHold'        = [inHold        EXCEPT ![h] = FALSE]
          /\ holdTimer'     = [holdTimer     EXCEPT ![h] = 0]
    /\ UNCHANGED <<alive, reconcilerHung, reachable, isolated, faultCount, drainCount, wakeCount,
                   advWakeVip, locVars, fenceTimer>>

\* -------------------------------------------------------------------------
\* Action 26: BgpDeliver (bounded async Dual-RIB propagation s -> o;
\*            silently resets o's settleTimer if place() no longer picks o!)
\* -------------------------------------------------------------------------
BgpDeliver(o, s) ==
    /\ o # s
    /\ alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
    /\ s \in reachable[o]
    /\ PeerDirty(o, s)
    /\ LET sawOwner  == advHost[s] \in {HOST_READY, HOST_STOPPED} /\ advPod[s] \in OwnedWireStates
           newRibH   == [ribHost    EXCEPT ![o][s] = advHost[s]]
           newRibP   == [ribPod     EXCEPT ![o][s] = advPod[s]]
           newRibW   == [ribWakeVip EXCEPT ![o][s] = advWakeVip[s]]
           newInHold == IF sawOwner THEN [inHold    EXCEPT ![o] = FALSE] ELSE inHold
           newHoldT  == IF sawOwner THEN [holdTimer EXCEPT ![o] = 0]     ELSE holdTimer
       IN /\ ribHost'     = newRibH
          /\ ribPod'      = newRibP
          /\ ribWakeVip'  = newRibW
          /\ dirtyAge'    = [dirtyAge EXCEPT ![o][s] = 0]
          /\ inHold'      = newInHold
          /\ holdTimer'   = newHoldT
          /\ settleTimer' = IF settleTimer[o] = 0 THEN settleTimer
                            ELSE IF PlaceSelectsSelfWith(o, alive, bmpAlive, reconcilerHung,
                                                         newRibH, newRibP,
                                                         drained, vetoKind, localPhase, newInHold)
                                 THEN settleTimer
                                 ELSE [settleTimer EXCEPT ![o] = 0]
    /\ UNCHANGED <<physVars, advVars, locVars,
                   quorumActive, leaseTimer, watchdogTimer, fenceTimer>>

\* -------------------------------------------------------------------------
\* Action 27: Global bounded relative time Tick
\* -------------------------------------------------------------------------
Tick ==
    /\ ~PropOverdue
    /\ ~\E h \in Hosts :
         LeaseFenceOverdue(h) \/ WatchdogOverdue(h) \/ FinishFenceOverdue(h)
    /\ ( (\E o \in Hosts : alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                           /\ \E s \in reachable[o] \ {o} : PeerDirty(o, s) /\ dirtyAge[o][s] < PROP_DELAY)
         \/ (\E h \in Hosts : CanTickSettle(h))
         \/ (\E h \in Hosts : NeedLeaseTick(h))
         \/ (\E h \in Hosts : WatchdogArmed(h) /\ watchdogTimer[h] < WatchdogDeadline)
         \/ (\E h \in Hosts : alive[h] /\ localPhase[h] = PH_FENCING /\ fenceTimer[h] > 0)
         \/ (\E o \in Hosts : alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o] /\ inHold[o]) )
    /\ dirtyAge'      = [o \in Hosts |-> [s \in Hosts |->
                           IF o # s /\ alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o]
                              /\ s \in reachable[o] /\ PeerDirty(o, s)
                              /\ dirtyAge[o][s] < PROP_DELAY
                           THEN dirtyAge[o][s] + 1
                           ELSE IF o # s /\ s \in reachable[o] /\ PeerDirty(o, s)
                           THEN dirtyAge[o][s]
                           ELSE 0]]
    /\ settleTimer'   = [h \in Hosts |->
                           IF CanTickSettle(h) THEN settleTimer[h] + 1
                           ELSE IF PlaceSelectsSelf(h) THEN settleTimer[h]
                           ELSE 0]
    /\ leaseTimer'    = [h \in Hosts |->
                           IF NeedLeaseTick(h) THEN leaseTimer[h] + 1 ELSE leaseTimer[h]]
    /\ watchdogTimer' = [h \in Hosts |->
                           IF WatchdogArmed(h) /\ watchdogTimer[h] < WatchdogDeadline
                           THEN watchdogTimer[h] + 1 ELSE watchdogTimer[h]]
    /\ fenceTimer'    = [h \in Hosts |->
                           IF alive[h] /\ localPhase[h] = PH_FENCING /\ fenceTimer[h] > 0
                           THEN fenceTimer[h] - 1 ELSE fenceTimer[h]]
    /\ inHold'        = [o \in Hosts |->
                           IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o] /\ inHold[o]
                           THEN (holdTimer[o] + 1 < TAKEOVER_HOLD)
                           ELSE inHold[o]]
    /\ holdTimer'     = [o \in Hosts |->
                           IF alive[o] /\ bmpAlive[o] /\ ~reconcilerHung[o] /\ inHold[o]
                           THEN (IF holdTimer[o] + 1 < TAKEOVER_HOLD THEN holdTimer[o] + 1 ELSE 0)
                           ELSE holdTimer[o]]
    /\ UNCHANGED <<physVars, advVars, ribHost, ribPod, ribWakeVip,
                   locVars, quorumActive>>

\* -------------------------------------------------------------------------
\* Action 28: QuiescentDone (converged healthy terminal state; FALSE whenever
\*            any fault, drain, voluntary veto, hold, handoff, or unowned
\*            healthy pod remains so CHECK_DEADLOCK TRUE catches real deadlocks!)
\* -------------------------------------------------------------------------
QuiescentDone ==
    /\ \A h \in Hosts :
         /\ alive[h]
         /\ bmpAlive[h]
         /\ ~reconcilerHung[h]
         /\ ~drained[h]
         /\ vetoKind[h] # "VOLUNTARY"
         /\ quorumActive[h]
         /\ settleTimer[h] = 0
         /\ leaseTimer[h] = 0
         /\ watchdogTimer[h] = 0
         /\ ~inHold[h]
         /\ ~idleExiting[h]
         /\ localPhase[h] \notin {PH_WAKING, PH_RUNNING, PH_STOPPING, PH_FENCING}
         /\ (localPhase[h] = PH_READY => (~advWakeVip[h] /\ ~hasWakeRoute[h]))
         /\ (vetoKind[h] = "HEALTH" => ~\E p \in Hosts \ {h} : localPhase[p] = PH_READY)
    /\ isolated = {}
    /\ \A x, y \in Hosts : y \in reachable[x]
    /\ ClusterConverged
    /\ ( (\E h \in Hosts : localPhase[h] \in {PH_PAUSED, PH_READY})
         \/ (POD_ALWAYS_UNHEALTHY /\ \A h \in Hosts : vetoKind[h] = "HEALTH")
         \/ (ALLOW_STICKY_VETO /\ \A h \in Hosts : vetoKind[h] = "STICKY") )
    /\ UNCHANGED vars

\* -------------------------------------------------------------------------
\* Next-state relation, Fairness & Specification
\* -------------------------------------------------------------------------
Next ==
    \/ \E h \in Hosts :
         \/ RefreshQuorum(h)
         \/ ReconcileOwnership(h)
         \/ NflogWake(h)
         \/ ContainerStarted(h)
         \/ ContainerBecomeReady(h)
         \/ DropWakeAfterReady(h)
         \/ BeginIdleExit(h)
         \/ FinishIdleExit(h)
         \/ PodStopComplete(h)
         \/ StartSelfFence(h)
         \/ WatchdogFence(h)
         \/ FinishFence(h)
         \/ DrainHost(h)
         \/ UndrainHost(h)
         \/ VoluntaryEvict(h)
         \/ StickyEvict(h)
         \/ PodHealthFail(h)
         \/ AutoUnevict(h)
         \/ HostCrash(h)
         \/ HostRecover(h)
         \/ ReconcilerHang(h)
         \/ BmpCrash(h)
         \/ OrphanStopContainer(h)
         \/ BmpRestart(h)
    \/ \E o, s \in Hosts : BgpDeliver(o, s)
    \/ NetworkPartition
    \/ HealNetwork
    \/ Tick
    \/ QuiescentDone

HostProgress(h) ==
    \/ RefreshQuorum(h)
    \/ ReconcileOwnership(h)
    \/ ContainerStarted(h)
    \/ ContainerBecomeReady(h)
    \/ DropWakeAfterReady(h)
    \/ FinishIdleExit(h)
    \/ PodStopComplete(h)
    \/ StartSelfFence(h)
    \/ WatchdogFence(h)
    \/ FinishFence(h)
    \/ AutoUnevict(h)
    \/ UndrainHost(h)
    \/ HostRecover(h)
    \/ BmpRestart(h)

Fairness ==
    /\ \A h \in Hosts :
         /\ WF_vars(HostProgress(h))
         /\ WF_vars(\E s \in Hosts : BgpDeliver(h, s))
    /\ WF_vars(HealNetwork)
    /\ WF_vars(Tick)

Spec == Init /\ [][Next]_vars /\ Fairness

\* -------------------------------------------------------------------------
\* Safety Invariants
\* -------------------------------------------------------------------------
TypeOK ==
    /\ alive \in [Hosts -> BOOLEAN]
    /\ bmpAlive \in [Hosts -> BOOLEAN]
    /\ reconcilerHung \in [Hosts -> BOOLEAN]
    /\ reachable \in [Hosts -> SUBSET Hosts]
    /\ isolated \subseteq Hosts
    /\ faultCount \in 0..MAX_FAULTS
    /\ drainCount \in 0..MAX_DRAINS
    /\ wakeCount \in 0..MAX_WAKES
    /\ advHost \in [Hosts -> HostStates]
    /\ advPod \in [Hosts -> PodWireStates]
    /\ advWakeVip \in [Hosts -> BOOLEAN]
    /\ \A o, s \in Hosts :
         /\ ribHost[o][s] \in HostStates
         /\ ribPod[o][s] \in PodWireStates
         /\ ribWakeVip[o][s] \in BOOLEAN
         /\ dirtyAge[o][s] \in 0..PROP_DELAY
    /\ drained \in [Hosts -> BOOLEAN]
    /\ vetoKind \in [Hosts -> VetoKinds]
    /\ failedSinceReady \in [Hosts -> BOOLEAN]
    /\ localPhase \in [Hosts -> AllPhases]
    /\ hasWakeRoute \in [Hosts -> BOOLEAN]
    /\ idleExiting \in [Hosts -> BOOLEAN]
    /\ quorumActive \in [Hosts -> BOOLEAN]
    /\ settleTimer \in [Hosts -> 0..SETTLE_TICKS]
    /\ leaseTimer \in [Hosts -> 0..LeaseDeadline]
    /\ watchdogTimer \in [Hosts -> 0..WatchdogDeadline]
    /\ fenceTimer \in [Hosts -> 0..FENCE_TICKS]
    /\ inHold \in [Hosts -> BOOLEAN]
    /\ holdTimer \in [Hosts -> 0..TAKEOVER_HOLD]

\* Core mutual exclusion: never two hosts owning the pod simultaneously
AtMostOneOwner ==
    \A h1, h2 \in Hosts :
        (localPhase[h1] # PH_STOPPED /\ localPhase[h2] # PH_STOPPED)
        => h1 = h2

\* Core container safety: never two running/starting/stopping/fencing containers
AtMostOneRunningContainer ==
    \A h1, h2 \in Hosts :
        (localPhase[h1] \in ActiveContainerPhases /\ localPhase[h2] \in ActiveContainerPhases)
        => h1 = h2

\* Pure local silent settle continuity: settleTimer is strictly non-zero only while
\* deterministic place() continuously selects self
SilentSettleContinuity ==
    \A h \in Hosts : settleTimer[h] > 0 => PlaceSelectsSelf(h)

\* Strictly verified when DETECT_LAG + Max(LEASE_TICKS, WATCHDOG_TICKS) + FENCE_TICKS < TAKEOVER_HOLD:
\* no surviving host ever becomes eligible to settle/promote while an isolated or fencing old owner
\* still has an active container
NoTakeoverEligibleWhileFencing ==
    \A h1, h2 \in Hosts :
        (h1 # h2 /\ PlaceSelectsSelf(h1))
        => /\ localPhase[h2] # PH_FENCING
           /\ (h2 \in isolated => localPhase[h2] \notin ActiveContainerPhases)

\* Make-before-break zero-blackhole VIP coverage for healthy socket-activated owners
LazyOwnerNeverDark ==
    \A h \in Hosts :
        (IS_LAZY /\ alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h]
         /\ localPhase[h] \in OwnedPhases)
        => ((advWakeVip[h] /\ hasWakeRoute[h]) \/ localPhase[h] = PH_READY)

\* Drained or vetoed host (once not actively stopping/fencing) MUST NOT retain
\* orphaned OWNED, WAKE_VIP, table-196 route, or settleTimer
NoOrphanedOwnedOrWakeOnDrainedVetoed ==
    \A h \in Hosts :
        (alive[h] /\ (drained[h] \/ vetoKind[h] # "NONE")
         /\ localPhase[h] \notin {PH_STOPPING, PH_FENCING})
        => /\ localPhase[h] = PH_STOPPED
           /\ advPod[h] \notin OwnedWireStates
           /\ settleTimer[h] = 0
           /\ ~advWakeVip[h]
           /\ ~hasWakeRoute[h]

\* Stopping/fencing flushes table-196 wake route & WAKE_VIP immediately
FencingFlushesWakeRoute ==
    \A h \in Hosts :
        localPhase[h] \in {PH_STOPPING, PH_FENCING}
        => (~hasWakeRoute[h] /\ ~advWakeVip[h])

\* Once self-fenced (~quorumActive and not mid-FENCING), host holds no pod or wake route
NoRunningOrWakeAfterFence ==
    \A h \in Hosts :
        (alive[h] /\ bmpAlive[h] /\ ~reconcilerHung[h] /\ ~quorumActive[h]
         /\ localPhase[h] # PH_FENCING)
        => /\ localPhase[h] = PH_STOPPED
           /\ (~HasQuorum(h) => settleTimer[h] = 0)
           /\ ~hasWakeRoute[h]
           /\ ~advWakeVip[h]
           /\ advPod[h] \notin OwnedWireStates

\* Drained hosts never advance silent settleTimer or acquire pods
DrainedHostAcquiresNoNewPods ==
    \A h \in Hosts : drained[h] => settleTimer[h] = 0

\* Admin Detail 4: while no peer has reached READY since h's health failure,
\* h never clears its HEALTH veto and never settles/owns the pod (zero ping-pong!)
HealthVetoNoPingPong ==
    \A h \in Hosts :
        failedSinceReady[h] =>
            /\ vetoKind[h] = "HEALTH"
            /\ localPhase[h] \notin OwnedPhases
            /\ settleTimer[h] = 0

\* Persistent /etc mask (STICKY) never owns a pod or settles (once not stopping/fencing)
StickyVetoNeverOwned ==
    \A h \in Hosts :
        (vetoKind[h] = "STICKY" /\ localPhase[h] \notin {PH_STOPPING, PH_FENCING})
        => /\ localPhase[h] = PH_STOPPED
           /\ advPod[h] \notin OwnedWireStates
           /\ settleTimer[h] = 0
           /\ ~advWakeVip[h]
           /\ ~hasWakeRoute[h]

\* -------------------------------------------------------------------------
\* Action & Liveness Temporal Properties
\* -------------------------------------------------------------------------
\* Make-before-break WAKE_VIP drop on READY transition
MakeBeforeBreakWakeToReady ==
    [][ \A h \in Hosts :
          (advWakeVip[h] /\ ~advWakeVip'[h]
           /\ IS_LAZY /\ localPhase[h] = PH_READY /\ localPhase'[h] = PH_READY
           /\ alive[h] /\ alive'[h] /\ bmpAlive[h] /\ bmpAlive'[h]
           /\ ~reconcilerHung[h] /\ ~reconcilerHung'[h])
          => (advPod[h] = W_READY /\ advPod'[h] = W_READY)
      ]_vars

\* Make-before-break READY -> WAKE_VIP + table-196 on clean idle exit
MakeBeforeBreakReadyToPaused ==
    [][ \A h \in Hosts :
          (IS_LAZY /\ localPhase[h] = PH_READY /\ localPhase'[h] = PH_PAUSED
           /\ alive[h] /\ alive'[h] /\ bmpAlive[h] /\ bmpAlive'[h]
           /\ ~reconcilerHung[h] /\ ~reconcilerHung'[h])
          => (advWakeVip[h] /\ hasWakeRoute[h] /\ advWakeVip'[h] /\ hasWakeRoute'[h])
      ]_vars

\* Persistent /etc mask (STICKY) survives crash/recover and never auto-unevicts
StickyVetoNeverAutoUnevicts ==
    [][ \A h \in Hosts :
          vetoKind[h] = "STICKY" => vetoKind'[h] = "STICKY"
      ]_vars

\* No pre-emption: a healthy sole owner with quorum is NEVER evicted by peer rejoins
NoPreemptionOnRejoin ==
    [][ \A h \in Hosts :
          ( /\ localPhase[h] \in OwnedPhases
            /\ localPhase'[h] \notin OwnedPhases
            /\ alive[h] /\ alive'[h]
            /\ bmpAlive[h] /\ bmpAlive'[h]
            /\ ~reconcilerHung[h] /\ ~reconcilerHung'[h]
            /\ ~drained[h] /\ ~drained'[h]
            /\ vetoKind[h] = "NONE" /\ vetoKind'[h] = "NONE"
            /\ \A o \in Hosts \ {h} : localPhase[o] \notin OwnedPhases )
          => ~(HasQuorum(h) /\ HasQuorum(h)')
      ]_vars

\* Admin Detail 4: HEALTH veto clears ONLY upon observing a live peer in W_READY
HealthVetoOnlyClearsOnPeerReady ==
    [][ \A h \in Hosts :
          (vetoKind[h] = "HEALTH" /\ vetoKind'[h] = "NONE" /\ alive[h] /\ alive'[h])
          => \E p \in Hosts \ {h} :
               ribHost[h][p] \in {HOST_READY, HOST_STOPPED}
               /\ ribPod[h][p] = W_READY
      ]_vars

\* Liveness properties
EventuallyOwned ==
    <>(\E h \in Hosts : localPhase[h] \in {PH_PAUSED, PH_READY})

EventuallyStableOwnership ==
    <>[](\E h \in Hosts : localPhase[h] \in {PH_PAUSED, PH_READY})

EventuallyVoluntaryUnevicts ==
    [](\A h \in Hosts : vetoKind[h] = "VOLUNTARY" ~> vetoKind[h] = "NONE")

EventuallyHealthUnevictsWhenPeerStablyReady ==
    \A h \in Hosts :
        (<>[](\E p \in Hosts \ {h} : localPhase[p] = PH_READY))
        => (<>[](vetoKind[h] # "HEALTH"))

=============================================================================
