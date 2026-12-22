--------------------------- MODULE PodMeshProtocol ---------------------------
(***************************************************************************)
(* Formal TLA+ Specification of the systemd-pod v0.3.9 Leaderless          *)
(* Clustering Protocol.                                                    *)
(*                                                                         *)
(* Ground-truth reference:                                                 *)
(*   systemd-pod commit 31e2441 (v0.3.9), host/usr/lib/systemd/pod-mesh-ctl*)
(*   and tla/PROTOCOL_MODEL.md.                                            *)
(*                                                                         *)
(* Modeled mechanisms:                                                     *)
(*   - Root anchor triad (T_0, 2-of-3 quorum) + optional spoke workers.    *)
(*   - SAFI 133 FlowSpec advertisements (HOST_CAPACITY READY/STOPPED,      *)
(*     POD_RECORD ELIGIBLE/READY/STOPPED/VETOED/CLAIM_INTENT/              *)
(*     OWNED_RUNNING/OWNED_PAUSED/CLAIM_GRANT) with asynchronous per-      *)
(*     observer BGP/BMP RIB views and SAFI 1 unicast underlay filtering.   *)
(*   - Event-sourced CLAIM_INTENT / CLAIM_GRANT anchor voting with         *)
(*     monotonic epochs and strict majority promotion.                     *)
(*   - Lifecycle phases including v0.3.8 waking phase, lazy pods           *)
(*     (OWNED_PAUSED -> NFLOG wake -> WAKING -> OWNED_RUNNING -> READY     *)
(*     -> clean idle sleep -> OWNED_PAUSED), 1s voluntary handover with    *)
(*     auto-unevict (--sticky opt-out), and v0.3.9 stop-before-mask /      *)
(*     mesh-pre-withdraw / VETOED.                                         *)
(*   - Bounded saturating relative timers for quorum lease, self-fencing   *)
(*     SIGKILL teardown, voluntary handover hold, takeover hold-down,      *)
(*     and BGP Graceful Restart stale-path retention.                      *)
(*   - Toggleable FIX_* boolean constants (FALSE = faithful v0.3.9 code)   *)
(*     allowing the SAME specification to both reproduce real v0.3.9 bugs  *)
(*     and exhaustively verify candidate protocol fixes.                   *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, PodMeshCommon

CONSTANTS
    Nodes,                     \* Ordered integer slot set, e.g. {1, 2, 3} or {1, 2, 3, 4}
    Anchors,                   \* Root triad T_0 \subseteq Nodes, e.g. {1, 2, 3}
    PodStartup,                \* "active" or "sleep" (lazy pod)
    InstalledOn,               \* SUBSET Nodes where pod unit is installed
    HostMaxMem,                \* [Nodes -> Nat]
    HostMaxCpu,                \* [Nodes -> Nat]
    PodMem,                    \* Nat
    PodCpu,                    \* Nat

    \* GCD-scaled bounded saturating timer thresholds
    LEASE_TIME,                \* Quorum lease grace (real: 12s -> 2 ticks)
    FENCE_TIME,                \* Self-fence teardown budget (real: 5s -> 1 tick)
    VOL_HOLD,                  \* Voluntary handover hold (real: 1s -> 1 tick)
    TAKEOVER_HOLD,             \* Ungraceful takeover hold-down (real: 24s/32s -> 4 ticks)
    GR_STALE_TIME,             \* BGP GR stalepath-time (real: 20s -> 3 ticks; 0 if symmetric underlay)
    MAX_EPOCH,                 \* State-space bound on monotonic bundle_epochs

    \* Fault / workload bounds
    MAX_CRASHES,               \* Max host crashes (preserves anchor majority)
    MAX_PARTITIONS,            \* Max network partitions
    MAX_EVICTS,                \* Max voluntary evictions
    MAX_DRAINS,                \* Max node drains
    MAX_WAKES,                 \* Max lazy-pod NFLOG wakes
    ASYMMETRIC_PARTITION,      \* TRUE = SAFI 133-only partition (underlay stays up on isolated node)
    ASYNC_ELIGIBLE_BOOT,       \* TRUE = anchors haven't received each other's ELIGIBLE at Init
    ENABLE_NEW_POD_GATE,       \* TRUE in v0.3.8/v0.3.9 (pod-mesh-ctl:2204-2213)

    \* Candidate protocol fix toggles (FALSE = faithful v0.3.9 implementation)
    FIX_SPLIT_GRANT,           \* Bug #1: losing claimants withdraw + safe split-vote epoch advance
    FIX_STALE_GRANT,           \* Bugs #2 & #3: anchors ungrant & bump epoch on active ownership
    FIX_GRANT_HOLDDOWN,        \* Bug #6 (new): anchors enforce hold-down if granted slot vanishes
    FIX_NEW_POD_GATE,          \* Bug #4: preserve everOwned across failover; don't deadlock small sets
    FIX_DRAIN_WAKING_WITHDRAW  \* Bug #7: Pass 1 withdraws OWNED_RUNNING when WAKING/STARTING

ASSUME
    /\ Nodes # {}
    /\ Anchors \subseteq Nodes
    /\ Anchors # {}
    /\ InstalledOn \subseteq Nodes
    /\ PodStartup \in {"active", "sleep"}
    /\ LEASE_TIME >= 1
    /\ FENCE_TIME >= 1
    /\ VOL_HOLD >= 1
    /\ TAKEOVER_HOLD >= VOL_HOLD
    /\ GR_STALE_TIME >= 0
    /\ MAX_EPOCH >= 1

\* -------------------------------------------------------------------------
\* Reusable capacity profile operators for .cfg constant overrides (`<-`)
\* -------------------------------------------------------------------------
UniformCap    == [n \in Nodes |-> 4]
SpokeHeavyMem == [n \in Nodes |-> IF n = 1 THEN 4 ELSE IF n \notin Anchors THEN 3 ELSE 2]
SpokeFirstMem == [n \in Nodes |-> IF n \notin Anchors THEN 4 ELSE 2]

\* -------------------------------------------------------------------------
\* State Variables
\* -------------------------------------------------------------------------
VARIABLES
    \* 1. Physical / network / fault state
    alive,              \* [Nodes -> BOOLEAN]
    reachable,          \* [Nodes -> SUBSET Nodes]  (SAFI 133 eBGP session reachability)
    underlayUp,         \* [Nodes -> SUBSET Nodes]  (SAFI 1 /128 unicast underlay visibility)
    partitioned,        \* BOOLEAN
    crashCount,         \* 0..MAX_CRASHES
    partCount,          \* 0..MAX_PARTITIONS
    evictCount,         \* 0..MAX_EVICTS
    drainCount,         \* 0..MAX_DRAINS
    wakeCount,          \* 0..MAX_WAKES

    \* 2. Originated SAFI 133 wire state per host (local mesh-speak)
    advHost,            \* [Nodes -> AllHostStates]
    advPod,             \* [Nodes -> SUBSET AllWireFlags]
    advGrant,           \* [Nodes -> ({0} \X {0}) \cup (Nodes \X (1..MAX_EPOCH))]

    \* 3. Per-observer asynchronous BGP/BMP RIB views (bgpd.vty snapshot)
    ribHost,            \* [Nodes -> [Nodes -> AllHostStates]]
    ribPod,             \* [Nodes -> [Nodes -> SUBSET AllWireFlags]]
    ribGrant,           \* [Nodes -> [Nodes -> ({0} \X {0}) \cup (Nodes \X (1..MAX_EPOCH))]]
    staleTimer,         \* [Nodes -> [Nodes -> 0..GR_STALE_TIME]]

    \* 4. Local host / systemd / container execution state
    drained,            \* [Nodes -> BOOLEAN]  (STATE_DIR/drained)
    masked,             \* [Nodes -> BOOLEAN]  (systemctl mask --runtime)
    evicting,           \* [Nodes -> BOOLEAN]  (v0.3.9 stop-before-mask in flight)
    autoUnevict,        \* [Nodes -> BOOLEAN]  (STATE_DIR/auto-unevict/<p>)
    localPhase,         \* [Nodes -> AllPhases]
    fenceTimer,         \* [Nodes -> 0..FENCE_TIME]

    \* 5. Reconciler persistent state (reconciler-state.json)
    quorumActive,       \* [Nodes -> BOOLEAN]
    leaseElapsed,       \* [Nodes -> 0..LEASE_TIME]
    obsOwner,           \* [Nodes -> Nodes \cup {NO_OWNER}]
    inHold,             \* [Nodes -> BOOLEAN]
    holdElapsed,        \* [Nodes -> 0..TAKEOVER_HOLD]
    bundleEpoch,        \* [Nodes -> 1..MAX_EPOCH]

    \* 6. Ghost / verification history variables (read-only by protocol)
    grantLog,           \* [Anchors -> [1..MAX_EPOCH -> SUBSET Nodes]]
    lastPromoEpoch,     \* 0..MAX_EPOCH
    releasedSincePromo, \* BOOLEAN
    stalePromoDetected  \* BOOLEAN

vars == <<
    alive, reachable, underlayUp, partitioned,
    crashCount, partCount, evictCount, drainCount, wakeCount,
    advHost, advPod, advGrant,
    ribHost, ribPod, ribGrant, staleTimer,
    drained, masked, evicting, autoUnevict, localPhase, fenceTimer,
    quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
    grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected
>>

\* -------------------------------------------------------------------------
\* Effective RIB & Indexed Views (_index_safi_rib, pod-mesh-ctl:1956, 2391-2449)
\* -------------------------------------------------------------------------
EffHost(o, s) ==
    IF s \in underlayUp[o] THEN ribHost[o][s] ELSE HOST_NONE

EffPod(o, s) ==
    IF s \in underlayUp[o] /\ ribHost[o][s] # HOST_NONE THEN ribPod[o][s] ELSE {}

EffGrant(o, s) ==
    IF s \in underlayUp[o] /\ ribHost[o][s] # HOST_NONE THEN ribGrant[o][s] ELSE NO_GRANT

LiveHosts(n)    == {h \in Nodes : EffHost(n, h) # HOST_NONE}
SchedNodes(n)   == {h \in Nodes : EffHost(n, h) = HOST_READY}
DrainedNodes(n) == {h \in Nodes : EffHost(n, h) = HOST_STOPPED}
LiveAnchors(n)  == {a \in Anchors : a \in LiveHosts(n)}

\* Raw quorum check (pod-mesh-ctl:2014-2015)
RawQuorum(n) ==
    (n \in LiveHosts(n)) /\ HasMajority(Cardinality(LiveAnchors(n)), Cardinality(Anchors))

EligSrcs(n)    == {h \in LiveHosts(n) : W_ELIGIBLE \in EffPod(n, h)}
ReadySrcs(n)   == {h \in LiveHosts(n) : W_READY \in EffPod(n, h)}
StoppedSrcs(n) == {h \in LiveHosts(n) : W_STOPPED \in EffPod(n, h)}
VetoSrcs(n)    == {h \in LiveHosts(n) : W_VETOED \in EffPod(n, h)}
IntentSrcs(n)  == {h \in LiveHosts(n) : W_CLAIM \in EffPod(n, h)}
PausedSrcs(n)  == {h \in LiveHosts(n) : W_OWNED_PAUSE \in EffPod(n, h)}

\* READY also implies ownership in _index_safi_rib (pod-mesh-ctl:2434-2441)
OwnedSrcs(n) ==
    {h \in LiveHosts(n) :
        \/ W_OWNED_RUN \in EffPod(n, h)
        \/ W_OWNED_PAUSE \in EffPod(n, h)
        \/ W_READY \in EffPod(n, h)}

IsClusterStopped(n) == StoppedSrcs(n) # {}

GrantOf(n, a) == IF a \in LiveHosts(n) THEN EffGrant(n, a) ELSE NO_GRANT

GrantCount(n, slot, ep) ==
    Cardinality({a \in Anchors : GrantOf(n, a) = <<slot, ep>>})

\* Voluntary vs ungraceful handover hold limit (pod-mesh-ctl:2170-2179)
PrevVoluntary(n, prev) ==
    prev \in LiveHosts(n) /\ (
        \/ prev \in DrainedNodes(n)
        \/ prev \in VetoSrcs(n)
        \/ prev \notin EligSrcs(n)
    )

HoldLimitFor(n, prev) ==
    IF prev = NO_OWNER THEN 0
    ELSE IF PrevVoluntary(n, prev) THEN VOL_HOLD
    ELSE TAKEOVER_HOLD

HoldLimit(n) == HoldLimitFor(n, obsOwner[n])

\* Max possible votes a slot s could still obtain in epoch ep according to anchor n
MaxPossibleVotes(n, s, ep) ==
    Cardinality({a \in Anchors :
        GrantOf(n, a) = <<s, ep>> \/ GrantOf(n, a)[2] < ep})

\* Safe epoch-advance guard for FIX_SPLIT_GRANT:
\* Anchor n may advance from ep to ep+1 for claimWinner iff NO slot s # claimWinner
\* could possibly have achieved a majority of anchor grants in epoch ep:
\*   - s is n itself and n did not promote, OR
\*   - s is a live host whose RIB shows it withdrew W_CLAIM without promoting, OR
\*   - s cannot reach a strict majority of Anchors even with all unvoted anchors.
\* Note: vanished/partitioned s \notin LiveHosts(n) are NOT skipped here; they are
\* handled safely via FIX_GRANT_HOLDDOWN (TAKEOVER_HOLD -> holdExpUngrant).
SafeSplitAdvance(n, claimWinner, ep) ==
    \A s \in Nodes \ {claimWinner} :
        \/ (s = n
            /\ localPhase[n] = PH_STOPPED
            /\ W_OWNED_RUN \notin advPod[n]
            /\ W_OWNED_PAUSE \notin advPod[n])
        \/ (s \in LiveHosts(n)
            /\ s \notin IntentSrcs(n)
            /\ s \notin OwnedSrcs(n))
        \/ ~HasMajority(MaxPossibleVotes(n, s, ep), Cardinality(Anchors))

NextEpoch(ep) == IF ep < MAX_EPOCH THEN ep + 1 ELSE MAX_EPOCH

\* Step 1: Local ELIGIBLE / VETOED drift repair (pod-mesh-ctl:2094-2104)
DriftRepairedAdvPod(n) ==
    IF n \notin InstalledOn THEN advPod[n]
    ELSE IF masked[n] THEN (advPod[n] \ {W_ELIGIBLE}) \cup {W_VETOED}
    ELSE IF W_ELIGIBLE \notin EffPod(n, n) /\ W_VETOED \notin EffPod(n, n)
         THEN advPod[n] \cup {W_ELIGIBLE}
    ELSE advPod[n]

\* Effective prior owner (includes vanished anchor grantee under FIX_GRANT_HOLDDOWN)
EffPrevOwner(n) ==
    IF obsOwner[n] # NO_OWNER THEN obsOwner[n]
    ELSE IF FIX_GRANT_HOLDDOWN /\ n \in Anchors /\ advGrant[n] # NO_GRANT
            /\ advGrant[n][1] \notin LiveHosts(n)
         THEN advGrant[n][1]
    ELSE NO_OWNER

\* True iff Pass 1b holds the bundle (prevents Pass 2 from running)
Pass1bMustHold(n) ==
    LET prev == EffPrevOwner(n)
    IN prev # NO_OWNER /\ ~IsClusterStopped(n)
       /\ (obsOwner[n] = NO_OWNER \/ ~inHold[n] \/ holdElapsed[n] < HoldLimitFor(n, prev))

\* Helper: allowed and capacity-fitting hosts for Pass 2 (2215-2232)
FitHosts(n) ==
    LET base == SchedNodes(n) \cap (EligSrcs(n) \ VetoSrcs(n))
        elig == IF drained[n] \/ masked[n] THEN base \ {n} ELSE base
    IN {h \in elig : HostMaxMem[h] >= PodMem /\ HostMaxCpu[h] >= PodCpu}

\* -------------------------------------------------------------------------
\* Initial State
\* -------------------------------------------------------------------------
Init ==
    /\ alive              = [n \in Nodes |-> TRUE]
    /\ reachable          = [n \in Nodes |-> Nodes]
    /\ underlayUp         = [n \in Nodes |-> Nodes]
    /\ partitioned        = FALSE
    /\ crashCount         = 0
    /\ partCount          = 0
    /\ evictCount         = 0
    /\ drainCount         = 0
    /\ wakeCount          = 0
    /\ advHost            = [n \in Nodes |-> HOST_READY]
    /\ advPod             = [n \in Nodes |-> IF n \in InstalledOn THEN {W_ELIGIBLE} ELSE {}]
    /\ advGrant           = [n \in Nodes |-> NO_GRANT]
    /\ ribHost            = [o \in Nodes |-> [s \in Nodes |-> HOST_READY]]
    \* When ASYNC_ELIGIBLE_BOOT = TRUE, anchors have not yet received each other's
    \* ELIGIBLE (spokes are pre-propagated so anchors can immediately enter split-vote races).
    \* When FALSE, initial ELIGIBLE discovery is already converged.
    /\ ribPod             = [o \in Nodes |-> [s \in Nodes |->
                                IF s \notin InstalledOn THEN {}
                                ELSE IF ~ASYNC_ELIGIBLE_BOOT \/ o = s \/ s \notin Anchors
                                     THEN {W_ELIGIBLE}
                                ELSE {}]]
    /\ ribGrant           = [o \in Nodes |-> [s \in Nodes |-> NO_GRANT]]
    /\ staleTimer         = [o \in Nodes |-> [s \in Nodes |-> 0]]
    /\ drained            = [n \in Nodes |-> FALSE]
    /\ masked             = [n \in Nodes |-> FALSE]
    /\ evicting           = [n \in Nodes |-> FALSE]
    /\ autoUnevict        = [n \in Nodes |-> FALSE]
    /\ localPhase         = [n \in Nodes |-> PH_STOPPED]
    /\ fenceTimer         = [n \in Nodes |-> 0]
    /\ quorumActive       = [n \in Nodes |-> TRUE]
    /\ leaseElapsed       = [n \in Nodes |-> 0]
    /\ obsOwner           = [n \in Nodes |-> NO_OWNER]
    /\ inHold             = [n \in Nodes |-> FALSE]
    /\ holdElapsed        = [n \in Nodes |-> 0]
    /\ bundleEpoch        = [n \in Nodes |-> 1]
    /\ grantLog           = [a \in Anchors |-> [e \in 1..MAX_EPOCH |-> {}]]
    /\ lastPromoEpoch     = 0
    /\ releasedSincePromo = FALSE
    /\ stalePromoDetected = FALSE

\* -------------------------------------------------------------------------
\* Action 1A: ReconcilePass1Active(n)
\* compute_reconcile_plan when raw_quorum /\ OwnedSrcs(n) # {} (2122-2162)
\* -------------------------------------------------------------------------
ReconcilePass1Active(n) ==
    /\ alive[n]
    /\ localPhase[n] # PH_FENCING
    /\ RawQuorum(n)
    /\ \E activeOwners \in {OwnedSrcs(n)} :
        /\ activeOwners # {}
        /\ \E winner \in {MinInt(activeOwners)},
              baseAdv \in {DriftRepairedAdvPod(n)},
              stopped \in {IsClusterStopped(n)} :
            \E wVetoed \in {
                ((winner \in DrainedNodes(n)) \/ (winner \in VetoSrcs(n))
                 \/ (winner = n /\ (drained[n] \/ masked[n])))
               },
               doWithdraw \in {
                (stopped \/ (winner \in DrainedNodes(n)) \/ (winner \in VetoSrcs(n))
                 \/ (winner = n /\ (drained[n] \/ masked[n])))
                /\ winner = n
                /\ (W_OWNED_PAUSE \in EffPod(n, n)
                    \/ localPhase[n] = PH_PAUSED
                    \/ (FIX_DRAIN_WAKING_WITHDRAW /\ localPhase[n] \in {PH_WAKING, PH_STARTING, PH_STOPPED}))
               },
               doAutoUnev \in {
                autoUnevict[n] /\ ~stopped /\ ~drained[n] /\ n \notin activeOwners
                /\ \E h \in activeOwners : h # n /\ (h \in ReadySrcs(n) \/ h \in PausedSrcs(n))
               },
               doUngrant \in {
                FIX_STALE_GRANT /\ n \in Anchors /\ advGrant[n] # NO_GRANT
               } :
                \E newAdvPod \in {
                    LET p1 == IF doWithdraw
                              THEN baseAdv \ {W_OWNED_RUN, W_OWNED_PAUSE, W_READY, W_CLAIM}
                              ELSE baseAdv \ {W_CLAIM}
                    IN IF doAutoUnev THEN p1 \ {W_VETOED} ELSE p1
                   },
                   newAdvGrant \in {IF doUngrant THEN NO_GRANT ELSE advGrant[n]},
                   newEpoch \in {
                    IF doUngrant THEN NextEpoch(MaxInt({bundleEpoch[n], advGrant[n][2]}))
                    ELSE bundleEpoch[n]
                   },
                   newPhase \in {
                    LET elected == IF ~stopped /\ ~wVetoed THEN winner ELSE NO_OWNER
                        isPaused == (localPhase[n] = PH_PAUSED /\ ~doWithdraw)
                                    \/ (W_OWNED_PAUSE \in EffPod(n, n) /\ localPhase[n] # PH_WAKING /\ ~doWithdraw)
                        pElect == ~stopped /\ ~masked[n] /\ ~evicting[n] /\ elected = n /\ ~isPaused
                    IN IF doWithdraw /\ localPhase[n] \in {PH_PAUSED, PH_WAKING, PH_STARTING} THEN PH_STOPPED
                       ELSE IF pElect THEN
                           IF localPhase[n] \in {PH_STOPPED, PH_STOPPING} THEN PH_STARTING ELSE localPhase[n]
                       ELSE
                           IF localPhase[n] \in {PH_RUNNING, PH_READY} THEN PH_STOPPING
                           ELSE IF localPhase[n] \in {PH_STARTING, PH_WAKING} THEN PH_STOPPED
                           ELSE localPhase[n]
                   },
                   newMasked \in {IF doAutoUnev THEN FALSE ELSE masked[n]},
                   newAutoUnev \in {IF doAutoUnev THEN FALSE ELSE autoUnevict[n]} :
                    /\ \/ quorumActive[n] # TRUE \/ leaseElapsed[n] # 0
                       \/ newAdvPod # advPod[n] \/ newAdvGrant # advGrant[n]
                       \/ obsOwner[n] # winner \/ inHold[n] # FALSE \/ holdElapsed[n] # 0
                       \/ newEpoch # bundleEpoch[n]
                       \/ newPhase # localPhase[n] \/ newMasked # masked[n] \/ newAutoUnev # autoUnevict[n]
                    /\ quorumActive' = [quorumActive EXCEPT ![n] = TRUE]
                    /\ leaseElapsed' = [leaseElapsed EXCEPT ![n] = 0]
                    /\ advPod'       = [advPod EXCEPT ![n] = newAdvPod]
                    /\ advGrant'     = [advGrant EXCEPT ![n] = newAdvGrant]
                    /\ ribPod'       = [ribPod EXCEPT ![n][n] = newAdvPod]
                    /\ ribGrant'     = [ribGrant EXCEPT ![n][n] = newAdvGrant]
                    /\ obsOwner'     = [obsOwner EXCEPT ![n] = winner]
                    /\ inHold'       = [inHold EXCEPT ![n] = FALSE]
                    /\ holdElapsed'  = [holdElapsed EXCEPT ![n] = 0]
                    /\ bundleEpoch'  = [bundleEpoch EXCEPT ![n] = newEpoch]
                    /\ localPhase'   = [localPhase EXCEPT ![n] = newPhase]
                    /\ masked'       = [masked EXCEPT ![n] = newMasked]
                    /\ autoUnevict'  = [autoUnevict EXCEPT ![n] = newAutoUnev]
                    /\ releasedSincePromo' =
                        IF doWithdraw /\ lastPromoEpoch > 0 THEN TRUE ELSE releasedSincePromo
                    /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                                   crashCount, partCount, evictCount, drainCount, wakeCount,
                                   advHost, ribHost, staleTimer, drained, evicting, fenceTimer,
                                   grantLog, lastPromoEpoch, stalePromoDetected>>

\* -------------------------------------------------------------------------
\* Action 1B: ReconcilePass1Hold(n)
\* compute_reconcile_plan when OwnedSrcs(n) = {} and held in Pass 1b (2163-2193)
\* -------------------------------------------------------------------------
ReconcilePass1Hold(n) ==
    /\ alive[n]
    /\ localPhase[n] # PH_FENCING
    /\ RawQuorum(n)
    /\ OwnedSrcs(n) = {}
    /\ Pass1bMustHold(n)
    /\ \E prev \in {EffPrevOwner(n)},
          newAdvPod \in {DriftRepairedAdvPod(n) \ {W_CLAIM}},
          newPhase \in {
            IF localPhase[n] \in {PH_RUNNING, PH_READY} THEN PH_STOPPING
            ELSE IF localPhase[n] \in {PH_STARTING, PH_WAKING} THEN PH_STOPPED
            ELSE localPhase[n]
          },
          startingHold \in {obsOwner[n] = NO_OWNER \/ ~inHold[n]} :
        /\ \/ quorumActive[n] # TRUE \/ leaseElapsed[n] # 0
           \/ newAdvPod # advPod[n] \/ obsOwner[n] # prev
           \/ inHold[n] # TRUE \/ (startingHold /\ holdElapsed[n] # 0)
           \/ newPhase # localPhase[n]
        /\ quorumActive' = [quorumActive EXCEPT ![n] = TRUE]
        /\ leaseElapsed' = [leaseElapsed EXCEPT ![n] = 0]
        /\ advPod'       = [advPod EXCEPT ![n] = newAdvPod]
        /\ ribPod'       = [ribPod EXCEPT ![n][n] = newAdvPod]
        /\ obsOwner'     = [obsOwner EXCEPT ![n] = prev]
        /\ inHold'       = [inHold EXCEPT ![n] = TRUE]
        /\ holdElapsed'  = IF startingHold THEN [holdElapsed EXCEPT ![n] = 0] ELSE holdElapsed
        /\ localPhase'   = [localPhase EXCEPT ![n] = newPhase]
        /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                       crashCount, partCount, evictCount, drainCount, wakeCount,
                       advHost, advGrant, ribHost, ribGrant, staleTimer,
                       drained, masked, evicting, autoUnevict, fenceTimer,
                       bundleEpoch, grantLog, lastPromoEpoch,
                       releasedSincePromo, stalePromoDetected>>

\* -------------------------------------------------------------------------
\* Action 1C: ReconcilePass2VotePromote(n)
\* Pass 2 Subcase A1 (valid_claimants # {}, pod-mesh-ctl:2239-2267)
\* -------------------------------------------------------------------------
ReconcilePass2VotePromote(n) ==
    /\ alive[n]
    /\ localPhase[n] # PH_FENCING
    /\ RawQuorum(n)
    /\ OwnedSrcs(n) = {}
    /\ ~Pass1bMustHold(n)
    /\ ~IsClusterStopped(n)
    /\ \E baseAdv \in {DriftRepairedAdvPod(n)},
          validCl \in {IntentSrcs(n) \cap FitHosts(n)} :
        /\ validCl # {}
        /\ LET prevOwned == (obsOwner[n] # NO_OWNER)
               maj == (Cardinality(Anchors) \div 2) + 1
               lv  == Cardinality(LiveHosts(n))
               qn  == IF lv < maj THEN lv ELSE maj
               kh  == (EligSrcs(n) \cup VetoSrcs(n)) \cap LiveHosts(n)
           IN ~(ENABLE_NEW_POD_GATE /\ ~FIX_NEW_POD_GATE /\ ~prevOwned /\ PausedSrcs(n) = {} /\ Cardinality(kh) < qn)
        /\ \E cw \in {MinInt(validCl)},
              holdExpUngrant \in {
                FIX_GRANT_HOLDDOWN /\ obsOwner[n] # NO_OWNER /\ inHold[n]
                /\ n \in Anchors /\ advGrant[n] # NO_GRANT /\ advGrant[n][1] = obsOwner[n]
              },
              maxRibEp \in {MaxInt({1} \cup {GrantOf(n, a)[2] : a \in Anchors})} :
            \E baseEp \in {
                IF holdExpUngrant
                THEN NextEpoch(MaxInt({bundleEpoch[n], advGrant[n][2], maxRibEp}))
                ELSE MaxInt({bundleEpoch[n], maxRibEp})
               },
               existing \in {IF holdExpUngrant \/ n \notin Anchors THEN NO_GRANT ELSE GrantOf(n, n)} :
                \E canNormalGr \in {(n \in Anchors) /\ (existing = NO_GRANT \/ existing[2] < baseEp)},
                   canSplitAdv \in {
                    FIX_SPLIT_GRANT /\ (n \in Anchors) /\ existing # NO_GRANT
                    /\ existing[2] = baseEp /\ existing[1] # cw /\ baseEp < MAX_EPOCH
                    /\ SafeSplitAdvance(n, cw, baseEp)
                   },
                   selfMaj \in {
                    (n \in validCl) /\ HasMajority(GrantCount(n, n, baseEp), Cardinality(Anchors))
                   } :
                    \E voteEp \in {IF canSplitAdv THEN NextEpoch(baseEp) ELSE baseEp},
                       cancelLose \in {
                        (W_CLAIM \in baseAdv) /\ ~selfMaj /\ (
                            IF FIX_SPLIT_GRANT THEN (n # cw) \/ (n \notin validCl)
                            ELSE (n \notin validCl) /\ (cw # n)
                        )
                       },
                       suppressGr \in {selfMaj /\ FIX_STALE_GRANT /\ (n \in Anchors)} :
                        \E newAdvPod \in {
                            IF selfMaj /\ PodStartup = "active"
                            THEN (baseAdv \ {W_CLAIM, W_OWNED_PAUSE}) \cup {W_OWNED_RUN}
                            ELSE IF selfMaj /\ PodStartup = "sleep"
                            THEN (baseAdv \ {W_CLAIM, W_OWNED_RUN, W_READY}) \cup {W_OWNED_PAUSE}
                            ELSE IF cancelLose THEN baseAdv \ {W_CLAIM}
                            ELSE baseAdv
                           },
                           newAdvGrant \in {
                            IF suppressGr THEN NO_GRANT
                            ELSE IF canNormalGr \/ canSplitAdv THEN <<cw, voteEp>>
                            ELSE IF holdExpUngrant THEN NO_GRANT
                            ELSE advGrant[n]
                           },
                           newEpoch \in {
                            IF selfMaj /\ FIX_STALE_GRANT THEN NextEpoch(baseEp)
                            ELSE voteEp
                           },
                           newObsOwner \in {IF selfMaj THEN n ELSE NO_OWNER},
                           newPhase \in {
                            IF selfMaj /\ PodStartup = "sleep" THEN PH_PAUSED
                            ELSE IF selfMaj /\ PodStartup = "active" THEN
                                IF localPhase[n] \in {PH_STOPPED, PH_STOPPING} THEN PH_STARTING ELSE localPhase[n]
                            ELSE IF localPhase[n] \in {PH_RUNNING, PH_READY} THEN PH_STOPPING
                            ELSE IF localPhase[n] \in {PH_STARTING, PH_WAKING} THEN PH_STOPPED
                            ELSE localPhase[n]
                           } :
                            /\ \/ quorumActive[n] # TRUE \/ leaseElapsed[n] # 0
                               \/ newAdvPod # advPod[n] \/ newAdvGrant # advGrant[n]
                               \/ newObsOwner # obsOwner[n] \/ inHold[n] # FALSE \/ holdElapsed[n] # 0
                               \/ newEpoch # bundleEpoch[n]
                               \/ newPhase # localPhase[n]
                            /\ quorumActive' = [quorumActive EXCEPT ![n] = TRUE]
                            /\ leaseElapsed' = [leaseElapsed EXCEPT ![n] = 0]
                            /\ advPod'       = [advPod EXCEPT ![n] = newAdvPod]
                            /\ advGrant'     = [advGrant EXCEPT ![n] = newAdvGrant]
                            /\ ribPod'       = [ribPod EXCEPT ![n][n] = newAdvPod]
                            /\ ribGrant'     = [ribGrant EXCEPT ![n][n] = newAdvGrant]
                            /\ obsOwner'     = [obsOwner EXCEPT ![n] = newObsOwner]
                            /\ inHold'       = [inHold EXCEPT ![n] = FALSE]
                            /\ holdElapsed'  = [holdElapsed EXCEPT ![n] = 0]
                            /\ bundleEpoch'  = [bundleEpoch EXCEPT ![n] = newEpoch]
                            /\ localPhase'   = [localPhase EXCEPT ![n] = newPhase]
                            /\ grantLog'     =
                                IF (n \in Anchors) /\ ~suppressGr /\ (canNormalGr \/ canSplitAdv)
                                THEN [grantLog EXCEPT ![n][voteEp] = @ \cup {cw}]
                                ELSE grantLog
                            /\ lastPromoEpoch' = IF selfMaj THEN baseEp ELSE lastPromoEpoch
                            /\ stalePromoDetected' =
                                (stalePromoDetected \/ (selfMaj /\ releasedSincePromo /\ baseEp <= lastPromoEpoch))
                            /\ releasedSincePromo' = IF selfMaj THEN FALSE ELSE releasedSincePromo
                            /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                                           crashCount, partCount, evictCount, drainCount, wakeCount,
                                           advHost, ribHost, staleTimer, drained, masked, evicting,
                                           autoUnevict, fenceTimer>>

\* -------------------------------------------------------------------------
\* Action 1D: ReconcilePass2Claim(n)
\* Pass 2 Subcase A2 (valid_claimants = {} or blocked by gate/stopped, 2268-2293)
\* -------------------------------------------------------------------------
ReconcilePass2Claim(n) ==
    /\ alive[n]
    /\ localPhase[n] # PH_FENCING
    /\ RawQuorum(n)
    /\ OwnedSrcs(n) = {}
    /\ ~Pass1bMustHold(n)
    /\ \E baseAdv \in {DriftRepairedAdvPod(n)},
          fitH \in {FitHosts(n)},
          stopped \in {IsClusterStopped(n)} :
        \E validCl \in {IntentSrcs(n) \cap fitH},
           blockedByGate \in {
            LET prevOwned == (obsOwner[n] # NO_OWNER)
                maj == (Cardinality(Anchors) \div 2) + 1
                lv  == Cardinality(LiveHosts(n))
                qn  == IF lv < maj THEN lv ELSE maj
                kh  == (EligSrcs(n) \cup VetoSrcs(n)) \cap LiveHosts(n)
            IN ENABLE_NEW_POD_GATE /\ ~FIX_NEW_POD_GATE /\ ~prevOwned /\ PausedSrcs(n) = {} /\ Cardinality(kh) < qn
           } :
            /\ (stopped \/ blockedByGate \/ validCl = {})
            /\ \E maxRibEp \in {MaxInt({1} \cup {GrantOf(n, a)[2] : a \in Anchors})} :
                \E baseEp \in {MaxInt({bundleEpoch[n], maxRibEp})},
                   doUngrant \in {
                    ~stopped /\ ~blockedByGate /\ (n \in Anchors)
                    /\ (GrantOf(n, n) # NO_GRANT \/ advGrant[n] # NO_GRANT)
                   },
                   candWinner \in {
                    IF ~stopped /\ ~blockedByGate /\ fitH # {}
                    THEN BestHost(fitH, HostMaxMem, HostMaxCpu, HostMaxMem, HostMaxCpu)
                    ELSE NO_OWNER
                   } :
                    \E a2Ep \in {IF doUngrant THEN NextEpoch(baseEp) ELSE baseEp},
                       doClaim \in {~stopped /\ ~blockedByGate /\ candWinner = n} :
                        \E doSelfGr \in {doClaim /\ (n \in Anchors) /\ (~doUngrant \/ baseEp < MAX_EPOCH)},
                           newAdvPod \in {IF doClaim THEN baseAdv \cup {W_CLAIM} ELSE baseAdv \ {W_CLAIM}},
                           newAdvGrant \in {
                            IF doClaim /\ (n \in Anchors) /\ (~doUngrant \/ baseEp < MAX_EPOCH) THEN <<n, a2Ep>>
                            ELSE IF doUngrant THEN NO_GRANT
                            ELSE advGrant[n]
                           },
                           newEpoch \in {IF ~stopped /\ ~blockedByGate THEN a2Ep ELSE bundleEpoch[n]},
                           newPhase \in {
                            IF localPhase[n] \in {PH_RUNNING, PH_READY} THEN PH_STOPPING
                            ELSE IF localPhase[n] \in {PH_STARTING, PH_WAKING} THEN PH_STOPPED
                            ELSE localPhase[n]
                           } :
                            /\ \/ quorumActive[n] # TRUE \/ leaseElapsed[n] # 0
                               \/ newAdvPod # advPod[n] \/ newAdvGrant # advGrant[n]
                               \/ obsOwner[n] # NO_OWNER \/ inHold[n] # FALSE \/ holdElapsed[n] # 0
                               \/ newEpoch # bundleEpoch[n] \/ newPhase # localPhase[n]
                            /\ quorumActive' = [quorumActive EXCEPT ![n] = TRUE]
                            /\ leaseElapsed' = [leaseElapsed EXCEPT ![n] = 0]
                            /\ advPod'       = [advPod EXCEPT ![n] = newAdvPod]
                            /\ advGrant'     = [advGrant EXCEPT ![n] = newAdvGrant]
                            /\ ribPod'       = [ribPod EXCEPT ![n][n] = newAdvPod]
                            /\ ribGrant'     = [ribGrant EXCEPT ![n][n] = newAdvGrant]
                            /\ obsOwner'     = [obsOwner EXCEPT ![n] = NO_OWNER]
                            /\ inHold'       = [inHold EXCEPT ![n] = FALSE]
                            /\ holdElapsed'  = [holdElapsed EXCEPT ![n] = 0]
                            /\ bundleEpoch'  = [bundleEpoch EXCEPT ![n] = newEpoch]
                            /\ localPhase'   = [localPhase EXCEPT ![n] = newPhase]
                            /\ grantLog'     =
                                IF doSelfGr THEN [grantLog EXCEPT ![n][a2Ep] = @ \cup {n}] ELSE grantLog
                            /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                                           crashCount, partCount, evictCount, drainCount, wakeCount,
                                           advHost, ribHost, staleTimer, drained, masked, evicting,
                                           autoUnevict, fenceTimer,
                                           lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

\* Combined ReconcileQuorum helper for fairness
ReconcileQuorum(n) ==
    \/ ReconcilePass1Active(n)
    \/ ReconcilePass1Hold(n)
    \/ ReconcilePass2VotePromote(n)
    \/ ReconcilePass2Claim(n)

\* -------------------------------------------------------------------------
\* Action 2: ReconcileStartFence(n) & FinishFence(n)
\* Step 0 Branch 3 (pod-mesh-ctl:2033-2080, 4693-4792)
\* -------------------------------------------------------------------------
ReconcileStartFence(n) ==
    /\ alive[n]
    /\ ~RawQuorum(n)
    /\ (~quorumActive[n] \/ drained[n] \/ leaseElapsed[n] >= LEASE_TIME)
    /\ (quorumActive[n]
        \/ localPhase[n] \notin {PH_STOPPED, PH_FENCING}
        \/ W_CLAIM \in advPod[n]
        \/ advGrant[n] # NO_GRANT)
    /\ LET newAdvPod  == IF localPhase[n] \in {PH_PAUSED, PH_WAKING} \/ (W_OWNED_PAUSE \in EffPod(n, n))
                         THEN advPod[n] \ {W_CLAIM, W_OWNED_RUN, W_OWNED_PAUSE, W_READY}
                         ELSE advPod[n] \ {W_CLAIM}
           needsFence == localPhase[n] \in {PH_STARTING, PH_RUNNING, PH_READY, PH_STOPPING, PH_WAKING}
       IN /\ quorumActive' = [quorumActive EXCEPT ![n] = FALSE]
          /\ advPod'       = [advPod EXCEPT ![n] = newAdvPod]
          /\ advGrant'     = [advGrant EXCEPT ![n] = NO_GRANT]
          /\ ribPod'       = [ribPod EXCEPT ![n][n] = newAdvPod]
          /\ ribGrant'     = [ribGrant EXCEPT ![n][n] = NO_GRANT]
          /\ localPhase'   = [localPhase EXCEPT ![n] =
                              IF needsFence THEN PH_FENCING
                              ELSE IF localPhase[n] = PH_PAUSED THEN PH_STOPPED
                              ELSE localPhase[n]]
          /\ fenceTimer'   = [fenceTimer EXCEPT ![n] = IF needsFence THEN FENCE_TIME ELSE fenceTimer[n]]
          /\ releasedSincePromo' =
              IF localPhase[n] = PH_PAUSED /\ lastPromoEpoch > 0 THEN TRUE ELSE releasedSincePromo
          /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                         crashCount, partCount, evictCount, drainCount, wakeCount,
                         advHost, ribHost, staleTimer, drained, masked, evicting, autoUnevict,
                         leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                         grantLog, lastPromoEpoch, stalePromoDetected>>

FinishFence(n) ==
    /\ alive[n]
    /\ localPhase[n] = PH_FENCING
    /\ fenceTimer[n] = 0
    /\ LET newAdvPod == advPod[n] \ {W_OWNED_RUN, W_OWNED_PAUSE, W_READY}
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_STOPPED]
          /\ advPod'     = [advPod EXCEPT ![n] = newAdvPod]
          /\ ribPod'     = [ribPod EXCEPT ![n][n] = newAdvPod]
          /\ releasedSincePromo' = IF lastPromoEpoch > 0 THEN TRUE ELSE releasedSincePromo
          /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                         crashCount, partCount, evictCount, drainCount, wakeCount,
                         advHost, advGrant, ribHost, ribGrant, staleTimer,
                         drained, masked, evicting, autoUnevict, fenceTimer,
                         quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                         grantLog, lastPromoEpoch, stalePromoDetected>>

\* -------------------------------------------------------------------------
\* Action 3: Async Systemd / Container / Health Lifecycle
\* -------------------------------------------------------------------------
PodStartComplete(n) ==
    /\ alive[n]
    /\ localPhase[n] \in {PH_STARTING, PH_WAKING}
    /\ LET newAdvPod == advPod[n] \cup {W_OWNED_RUN}
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_RUNNING]
          /\ advPod'     = [advPod EXCEPT ![n] = newAdvPod]
          /\ ribPod'     = [ribPod EXCEPT ![n][n] = newAdvPod]
          /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                         crashCount, partCount, evictCount, drainCount, wakeCount,
                         advHost, advGrant, ribHost, ribGrant, staleTimer,
                         drained, masked, evicting, autoUnevict, fenceTimer,
                         quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                         grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

PodBecomeReady(n) ==
    /\ alive[n]
    /\ localPhase[n] = PH_RUNNING
    /\ LET newAdvPod == advPod[n] \cup {W_READY}
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_READY]
          /\ advPod'     = [advPod EXCEPT ![n] = newAdvPod]
          /\ ribPod'     = [ribPod EXCEPT ![n][n] = newAdvPod]
          /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                         crashCount, partCount, evictCount, drainCount, wakeCount,
                         advHost, advGrant, ribHost, ribGrant, staleTimer,
                         drained, masked, evicting, autoUnevict, fenceTimer,
                         quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                         grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

\* ExecStopPost: unready -> mesh-pre-withdraw -> withdraw, then v0.3.9 runtime mask if evicting
PodStopComplete(n) ==
    /\ alive[n]
    /\ localPhase[n] = PH_STOPPING
    /\ LET newAdvPod == advPod[n] \ {W_OWNED_RUN, W_OWNED_PAUSE, W_READY}
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_STOPPED]
          /\ advPod'     = [advPod EXCEPT ![n] = newAdvPod]
          /\ ribPod'     = [ribPod EXCEPT ![n][n] = newAdvPod]
          /\ masked'     = IF evicting[n] THEN [masked EXCEPT ![n] = TRUE] ELSE masked
          /\ evicting'   = IF evicting[n] THEN [evicting EXCEPT ![n] = FALSE] ELSE evicting
          /\ releasedSincePromo' = IF lastPromoEpoch > 0 THEN TRUE ELSE releasedSincePromo
          /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                         crashCount, partCount, evictCount, drainCount, wakeCount,
                         advHost, advGrant, ribHost, ribGrant, staleTimer,
                         drained, autoUnevict, fenceTimer,
                         quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                         grantLog, lastPromoEpoch, stalePromoDetected>>

\* True iff all alive observers have synced all reachable underlay-valid peers' RIBs
ClusterRibConverged ==
    \A o \in Nodes : alive[o] =>
        \A s \in reachable[o] \cap underlayUp[o] :
            s # o => (ribHost[o][s] = advHost[s]
                      /\ ribPod[o][s] = advPod[s]
                      /\ (s \in Anchors => ribGrant[o][s] = advGrant[s]))

\* Steady-state quiescence for lazy lifecycle/handover triggers: RIBs converged and
\* (when FIX_STALE_GRANT is active) anchors have completed Pass 1 ungrant.
ClusterQuiescent ==
    /\ ClusterRibConverged
    /\ \A a \in Anchors :
        (alive[a] /\ RawQuorum(a) /\ FIX_STALE_GRANT) => (advGrant[a] = NO_GRANT)

\* -------------------------------------------------------------------------
\* Action 4: Lazy Pod Wake & Clean Idle Sleep (v0.3.7/v0.3.8, pod-mesh-ctl:3624-3730)
\* -------------------------------------------------------------------------
LazyPodWake(n) ==
    /\ PodStartup = "sleep"
    /\ wakeCount < MAX_WAKES
    /\ evictCount = 0
    /\ drainCount = 0
    /\ alive[n]
    /\ localPhase[n] = PH_PAUSED
    /\ ClusterQuiescent
    /\ quorumActive[n]
    /\ ~drained[n]
    /\ W_VETOED \notin advPod[n]
    /\ W_STOPPED \notin advPod[n]
    /\ LET newAdvPod == (advPod[n] \ {W_OWNED_PAUSE}) \cup {W_OWNED_RUN}
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_WAKING]
          /\ advPod'     = [advPod EXCEPT ![n] = newAdvPod]
          /\ ribPod'     = [ribPod EXCEPT ![n][n] = newAdvPod]
          /\ wakeCount'  = wakeCount + 1
          /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                         crashCount, partCount, evictCount, drainCount,
                         advHost, advGrant, ribHost, ribGrant, staleTimer,
                         drained, masked, evicting, autoUnevict, fenceTimer,
                         quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                         grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

LazyPodIdleSleep(n) ==
    /\ PodStartup = "sleep"
    /\ alive[n]
    /\ localPhase[n] = PH_READY
    /\ ClusterQuiescent
    /\ quorumActive[n]
    /\ ~drained[n]
    /\ W_VETOED \notin advPod[n]
    /\ W_STOPPED \notin advPod[n]
    /\ LET newAdvPod == (advPod[n] \ {W_OWNED_RUN, W_READY}) \cup {W_OWNED_PAUSE}
       IN /\ localPhase' = [localPhase EXCEPT ![n] = PH_PAUSED]
          /\ advPod'     = [advPod EXCEPT ![n] = newAdvPod]
          /\ ribPod'     = [ribPod EXCEPT ![n][n] = newAdvPod]
          /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                         crashCount, partCount, evictCount, drainCount, wakeCount,
                         advHost, advGrant, ribHost, ribGrant, staleTimer,
                         drained, masked, evicting, autoUnevict, fenceTimer,
                         quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                         grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

\* -------------------------------------------------------------------------
\* Action 5: Voluntary Eviction (v0.3.9 stop-before-mask) & Node Drain/Undrain
\* -------------------------------------------------------------------------
EvictPod(n, sticky) ==
    /\ evictCount < MAX_EVICTS
    /\ drainCount = 0
    /\ alive[n]
    /\ n \in InstalledOn
    /\ ~masked[n]
    /\ ~evicting[n]
    /\ ((localPhase[n] = PH_PAUSED /\ wakeCount = 0) \/ localPhase[n] = PH_READY)
    /\ ClusterQuiescent
    /\ IF localPhase[n] = PH_PAUSED THEN
        LET newAdvPod == (advPod[n] \ {W_ELIGIBLE, W_READY, W_CLAIM, W_OWNED_RUN, W_OWNED_PAUSE}) \cup {W_VETOED}
        IN /\ evictCount'  = evictCount + 1
           /\ autoUnevict' = [autoUnevict EXCEPT ![n] = ~sticky]
           /\ masked'      = [masked EXCEPT ![n] = TRUE]
           /\ localPhase'  = [localPhase EXCEPT ![n] = PH_STOPPED]
           /\ advPod'      = [advPod EXCEPT ![n] = newAdvPod]
           /\ ribPod'      = [ribPod EXCEPT ![n][n] = newAdvPod]
           /\ releasedSincePromo' = IF lastPromoEpoch > 0 THEN TRUE ELSE releasedSincePromo
           /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                          crashCount, partCount, drainCount, wakeCount,
                          advHost, advGrant, ribHost, ribGrant, staleTimer,
                          drained, evicting, fenceTimer,
                          quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                          grantLog, lastPromoEpoch, stalePromoDetected>>
       ELSE
        \* v0.3.9: veto/ineligible first, keep OWNED_RUNNING while stopping, mask AFTER stop!
        LET newAdvPod == (advPod[n] \ {W_ELIGIBLE, W_READY, W_CLAIM}) \cup {W_VETOED}
        IN /\ evictCount'  = evictCount + 1
           /\ autoUnevict' = [autoUnevict EXCEPT ![n] = ~sticky]
           /\ evicting'    = [evicting EXCEPT ![n] = TRUE]
           /\ localPhase'  = [localPhase EXCEPT ![n] = PH_STOPPING]
           /\ advPod'      = [advPod EXCEPT ![n] = newAdvPod]
           /\ ribPod'      = [ribPod EXCEPT ![n][n] = newAdvPod]
           /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                          crashCount, partCount, drainCount, wakeCount,
                          advHost, advGrant, ribHost, ribGrant, staleTimer,
                          drained, masked, fenceTimer,
                          quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                          grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

DrainNode(n) ==
    /\ drainCount < MAX_DRAINS
    /\ evictCount = 0
    /\ alive[n]
    /\ ~drained[n]
    /\ localPhase[n] \in {PH_WAKING, PH_READY}
    /\ ClusterQuiescent
    /\ \E m \in InstalledOn \ {n} : alive[m] /\ ~drained[m] /\ ~masked[m]
    /\ drained'    = [drained EXCEPT ![n] = TRUE]
    /\ advHost'    = [advHost EXCEPT ![n] = HOST_STOPPED]
    /\ ribHost'    = [ribHost EXCEPT ![n][n] = HOST_STOPPED]
    /\ drainCount' = drainCount + 1
    /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                   crashCount, partCount, evictCount, wakeCount,
                   advPod, advGrant, ribPod, ribGrant, staleTimer,
                   masked, evicting, autoUnevict, localPhase, fenceTimer,
                   quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                   grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

UndrainNode(n) ==
    /\ alive[n]
    /\ drained[n]
    /\ localPhase[n] = PH_STOPPED
    /\ W_OWNED_RUN \notin advPod[n]
    /\ W_OWNED_PAUSE \notin advPod[n]
    /\ drained' = [drained EXCEPT ![n] = FALSE]
    /\ advHost' = [advHost EXCEPT ![n] = HOST_READY]
    /\ ribHost' = [ribHost EXCEPT ![n][n] = HOST_READY]
    /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                   crashCount, partCount, evictCount, drainCount, wakeCount,
                   advPod, advGrant, ribPod, ribGrant, staleTimer,
                   masked, evicting, autoUnevict, localPhase, fenceTimer,
                   quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                   grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

\* Undrain after voluntary handover settles on a peer (used in Next_HandoverLazy)
UndrainAfterHandover(n) ==
    /\ UndrainNode(n)
    /\ ClusterQuiescent
    /\ \E m \in Nodes \ {n} : alive[m] /\ localPhase[m] \in {PH_PAUSED, PH_READY}

\* -------------------------------------------------------------------------
\* Action 6: Asynchronous Per-Observer BGP/BMP RIB Snapshot & GR Stale Expiry
\* Faithfully models cmd_bmp reading a fresh point-in-time bgpd.vty snapshot
\* on observer o from all reachable underlay-valid peers (pod-mesh-ctl:1858-1906).
\* Different observers take snapshots at completely independent asynchronous times.
\* -------------------------------------------------------------------------
BgpSyncObserver(o) ==
    /\ alive[o]
    /\ \E s \in reachable[o] \cap underlayUp[o] :
        s # o /\ (ribHost[o][s] # advHost[s]
                  \/ ribPod[o][s] # advPod[s]
                  \/ (s \in Anchors /\ ribGrant[o][s] # advGrant[s]))
    /\ ribHost' = [ribHost EXCEPT ![o] = [s \in Nodes |->
           IF s # o /\ s \in reachable[o] /\ s \in underlayUp[o]
           THEN advHost[s] ELSE ribHost[o][s]]]
    /\ ribPod' = [ribPod EXCEPT ![o] = [s \in Nodes |->
           IF s # o /\ s \in reachable[o] /\ s \in underlayUp[o]
           THEN advPod[s] ELSE ribPod[o][s]]]
    /\ ribGrant' = [ribGrant EXCEPT ![o] = [s \in Nodes |->
           IF s # o /\ s \in Anchors /\ s \in reachable[o] /\ s \in underlayUp[o]
           THEN advGrant[s] ELSE ribGrant[o][s]]]
    /\ staleTimer' = [staleTimer EXCEPT ![o] = [s \in Nodes |->
           IF s # o /\ s \in reachable[o] /\ s \in underlayUp[o]
           THEN 0 ELSE staleTimer[o][s]]]
    /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                   crashCount, partCount, evictCount, drainCount, wakeCount,
                   advHost, advPod, advGrant,
                   drained, masked, evicting, autoUnevict, localPhase, fenceTimer,
                   quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                   grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

\* GR stalepath timeout expires stale BGP routes when underlay stays up (Bug #5)
BgpStaleExpire(o, s) ==
    /\ o # s
    /\ alive[o]
    /\ s \notin reachable[o]
    /\ s \in underlayUp[o]
    /\ ribHost[o][s] # HOST_NONE
    /\ staleTimer[o][s] >= GR_STALE_TIME
    /\ ribHost'    = [ribHost EXCEPT ![o][s] = HOST_NONE]
    /\ ribPod'     = [ribPod EXCEPT ![o][s] = {}]
    /\ ribGrant'   = [ribGrant EXCEPT ![o][s] = NO_GRANT]
    /\ staleTimer' = [staleTimer EXCEPT ![o][s] = 0]
    /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                   crashCount, partCount, evictCount, drainCount, wakeCount,
                   advHost, advPod, advGrant,
                   drained, masked, evicting, autoUnevict, localPhase, fenceTimer,
                   quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                   grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

\* -------------------------------------------------------------------------
\* Action 7: Fault Injection (HostCrash, StartPartition, HealPartition)
\* -------------------------------------------------------------------------
HostCrash(n) ==
    /\ crashCount < MAX_CRASHES
    /\ alive[n]
    /\ HasMajority(Cardinality({a \in Anchors \ {n} : alive[a]}), Cardinality(Anchors))
    /\ \E m \in InstalledOn \ {n} : alive[m]
    /\ (localPhase[n] = PH_STARTING \/ (localPhase[n] = PH_READY /\ ClusterRibConverged))
    /\ alive'        = [alive EXCEPT ![n] = FALSE]
    /\ crashCount'   = crashCount + 1
    /\ reachable'    = [o \in Nodes |-> IF o = n THEN {} ELSE reachable[o] \ {n}]
    /\ underlayUp'   = [o \in Nodes |-> IF o = n THEN {} ELSE underlayUp[o] \ {n}]
    /\ advHost'      = [advHost EXCEPT ![n] = HOST_NONE]
    /\ advPod'       = [advPod EXCEPT ![n] = {}]
    /\ advGrant'     = [advGrant EXCEPT ![n] = NO_GRANT]
    /\ ribHost'      = [o \in Nodes |-> [s \in Nodes |->
                           IF o = n \/ s = n THEN HOST_NONE ELSE ribHost[o][s]]]
    /\ ribPod'       = [o \in Nodes |-> [s \in Nodes |->
                           IF o = n \/ s = n THEN {} ELSE ribPod[o][s]]]
    /\ ribGrant'     = [o \in Nodes |-> [s \in Nodes |->
                           IF o = n \/ s = n THEN NO_GRANT ELSE ribGrant[o][s]]]
    /\ staleTimer'   = [o \in Nodes |-> [s \in Nodes |->
                           IF o = n \/ s = n THEN 0 ELSE staleTimer[o][s]]]
    /\ drained'      = [drained EXCEPT ![n] = FALSE]
    /\ masked'       = [masked EXCEPT ![n] = FALSE]
    /\ evicting'     = [evicting EXCEPT ![n] = FALSE]
    /\ autoUnevict'  = [autoUnevict EXCEPT ![n] = FALSE]
    /\ localPhase'   = [localPhase EXCEPT ![n] = PH_STOPPED]
    /\ fenceTimer'   = [fenceTimer EXCEPT ![n] = 0]
    /\ quorumActive' = [quorumActive EXCEPT ![n] = FALSE]
    /\ leaseElapsed' = [leaseElapsed EXCEPT ![n] = 0]
    /\ obsOwner'     = [obsOwner EXCEPT ![n] = NO_OWNER]
    /\ inHold'       = [inHold EXCEPT ![n] = FALSE]
    /\ holdElapsed'  = [holdElapsed EXCEPT ![n] = 0]
    /\ releasedSincePromo' =
        IF localPhase[n] # PH_STOPPED /\ lastPromoEpoch > 0 THEN TRUE ELSE releasedSincePromo
    /\ UNCHANGED <<partitioned, partCount, evictCount, drainCount, wakeCount,
                   bundleEpoch, grantLog, lastPromoEpoch, stalePromoDetected>>

StartPartition(n) ==
    /\ partCount < MAX_PARTITIONS
    /\ ~partitioned
    /\ alive[n]
    \* Partition either pre-propagation (PH_STARTING, testing FIX_GRANT_HOLDDOWN / Bug #6)
    \* or at steady state (PH_READY /\ ClusterRibConverged, testing LEASE+FENCE < TAKEOVER_HOLD / Bug #5).
    /\ (localPhase[n] = PH_STARTING \/ (localPhase[n] = PH_READY /\ ClusterRibConverged))
    /\ partCount'   = partCount + 1
    /\ partitioned' = TRUE
    /\ reachable'   = [o \in Nodes |->
                          IF ~alive[o] THEN {}
                          ELSE IF o = n THEN {n}
                          ELSE reachable[o] \ {n}]
    /\ underlayUp'  = [o \in Nodes |->
                          IF ~alive[o] THEN {}
                          ELSE IF o = n THEN
                              (IF ASYMMETRIC_PARTITION THEN underlayUp[n] ELSE {n})
                          ELSE underlayUp[o] \ {n}]
    /\ ribHost'     = [o \in Nodes |-> [s \in Nodes |->
                          IF o = n /\ s # n /\ ~ASYMMETRIC_PARTITION THEN HOST_NONE
                          ELSE IF o # n /\ s = n THEN HOST_NONE
                          ELSE ribHost[o][s]]]
    /\ ribPod'      = [o \in Nodes |-> [s \in Nodes |->
                          IF o = n /\ s # n /\ ~ASYMMETRIC_PARTITION THEN {}
                          ELSE IF o # n /\ s = n THEN {}
                          ELSE ribPod[o][s]]]
    /\ ribGrant'    = [o \in Nodes |-> [s \in Nodes |->
                          IF o = n /\ s # n /\ ~ASYMMETRIC_PARTITION THEN NO_GRANT
                          ELSE IF o # n /\ s = n THEN NO_GRANT
                          ELSE ribGrant[o][s]]]
    /\ staleTimer'  = [o \in Nodes |-> [s \in Nodes |-> 0]]
    /\ UNCHANGED <<alive, crashCount, evictCount, drainCount, wakeCount,
                   advHost, advPod, advGrant,
                   drained, masked, evicting, autoUnevict, localPhase, fenceTimer,
                   quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                   grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

HealPartition ==
    /\ partitioned
    \* Heal once isolated minority has fenced and majority side has converged
    /\ ClusterRibConverged
    /\ \A n \in Nodes : (alive[n] /\ ~RawQuorum(n)) => (~quorumActive[n] /\ localPhase[n] = PH_STOPPED)
    /\ \E m \in Nodes : alive[m] /\ RawQuorum(m) /\ localPhase[m] = PH_READY
    /\ LET liveSet == {h \in Nodes : alive[h]}
       IN /\ partitioned' = FALSE
          /\ reachable'   = [o \in Nodes |-> IF alive[o] THEN liveSet ELSE {}]
          /\ underlayUp'  = [o \in Nodes |-> IF alive[o] THEN liveSet ELSE {}]
          /\ staleTimer'  = [o \in Nodes |-> [s \in Nodes |-> 0]]
          /\ UNCHANGED <<alive, crashCount, partCount, evictCount, drainCount, wakeCount,
                         advHost, advPod, advGrant, ribHost, ribPod, ribGrant,
                         drained, masked, evicting, autoUnevict, localPhase, fenceTimer,
                         quorumActive, leaseElapsed, obsOwner, inHold, holdElapsed, bundleEpoch,
                         grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

\* -------------------------------------------------------------------------
\* Action 8: Bounded Global Relative Time Tick
\* Respects hard lease/fence overrun deadlines (pod-mesh-ctl:4893-4895).
\* -------------------------------------------------------------------------
NeedTick ==
    \/ \E n \in Nodes : alive[n] /\ quorumActive[n] /\ ~RawQuorum(n) /\ ~drained[n] /\ leaseElapsed[n] < LEASE_TIME
    \/ \E n \in Nodes : alive[n] /\ localPhase[n] = PH_FENCING /\ fenceTimer[n] > 0
    \/ \E n \in Nodes : alive[n] /\ inHold[n] /\ holdElapsed[n] < HoldLimit(n)
    \/ \E o, s \in Nodes :
        alive[o] /\ s \notin reachable[o] /\ s \in underlayUp[o]
        /\ ribHost[o][s] # HOST_NONE /\ staleTimer[o][s] < GR_STALE_TIME

UrgentFenceDue ==
    \/ \E n \in Nodes :
        alive[n] /\ ~RawQuorum(n) /\ quorumActive[n] /\ (drained[n] \/ leaseElapsed[n] >= LEASE_TIME)
    \/ \E n \in Nodes :
        alive[n] /\ localPhase[n] = PH_FENCING /\ fenceTimer[n] = 0
    \/ \E o, s \in Nodes :
        alive[o] /\ s \notin reachable[o] /\ s \in underlayUp[o]
        /\ ribHost[o][s] # HOST_NONE /\ staleTimer[o][s] >= GR_STALE_TIME

Tick ==
    /\ NeedTick
    /\ ~UrgentFenceDue
    /\ leaseElapsed' = [n \in Nodes |->
           IF alive[n] /\ quorumActive[n] /\ ~RawQuorum(n) /\ ~drained[n] /\ leaseElapsed[n] < LEASE_TIME
           THEN leaseElapsed[n] + 1
           ELSE leaseElapsed[n]]
    /\ fenceTimer' = [n \in Nodes |->
           IF alive[n] /\ localPhase[n] = PH_FENCING /\ fenceTimer[n] > 0
           THEN fenceTimer[n] - 1
           ELSE fenceTimer[n]]
    /\ holdElapsed' = [n \in Nodes |->
           IF alive[n] /\ inHold[n] /\ holdElapsed[n] < HoldLimit(n) /\ holdElapsed[n] < TAKEOVER_HOLD
           THEN holdElapsed[n] + 1
           ELSE holdElapsed[n]]
    /\ staleTimer' = [o \in Nodes |-> [s \in Nodes |->
           IF alive[o] /\ s \notin reachable[o] /\ s \in underlayUp[o]
              /\ ribHost[o][s] # HOST_NONE /\ staleTimer[o][s] < GR_STALE_TIME
           THEN staleTimer[o][s] + 1
           ELSE staleTimer[o][s]]]
    /\ UNCHANGED <<alive, reachable, underlayUp, partitioned,
                   crashCount, partCount, evictCount, drainCount, wakeCount,
                   advHost, advPod, advGrant, ribHost, ribPod, ribGrant,
                   drained, masked, evicting, autoUnevict, localPhase,
                   quorumActive, obsOwner, inHold, bundleEpoch,
                   grantLog, lastPromoEpoch, releasedSincePromo, stalePromoDetected>>

\* -------------------------------------------------------------------------
\* Profile Next Relations & Specifications
\* -------------------------------------------------------------------------

\* Profile A1: Pure async election (no faults/timers) - faithful v0.3.9 safety & Bug #1
Progress_ElectionNoFaults ==
    \/ \E n \in Nodes : ReconcilePass1Active(n)
    \/ \E n \in Nodes : ReconcilePass2VotePromote(n)
    \/ \E n \in Nodes : ReconcilePass2Claim(n)
    \/ \E n \in Nodes : PodStartComplete(n)
    \/ \E n \in Nodes : PodBecomeReady(n)
    \/ \E o \in Nodes : BgpSyncObserver(o)

Next_ElectionNoFaults == Progress_ElectionNoFaults
Spec_ElectionNoFaults == Init /\ [][Next_ElectionNoFaults]_vars /\ WF_vars(Progress_ElectionNoFaults)

\* Profile A2: Core election + host crash failover (MC_CoreElection & Bug #2)
Progress_CoreElection ==
    \/ Progress_ElectionNoFaults
    \/ \E n \in Nodes : ReconcilePass1Hold(n)
    \/ Tick

Next_CoreElection ==
    \/ Progress_CoreElection
    \/ \E n \in Nodes : HostCrash(n)

Spec_CoreElection == Init /\ [][Next_CoreElection]_vars /\ WF_vars(Progress_CoreElection)

\* Profile B1: Timing & self-fencing under symmetric underlay partition (MC_TimingFencing & Bug #6)
Progress_TimingFencing ==
    \/ Progress_ElectionNoFaults
    \/ \E n \in Nodes : ReconcilePass1Hold(n)
    \/ \E n \in Nodes : ReconcileStartFence(n)
    \/ \E n \in Nodes : FinishFence(n)
    \/ Tick

Next_TimingFencing ==
    \/ Progress_TimingFencing
    \/ \E n \in Nodes : StartPartition(n)
    \/ HealPartition

Spec_TimingFencing == Init /\ [][Next_TimingFencing]_vars /\ WF_vars(Progress_TimingFencing)

\* Profile B2: Timing & self-fencing with asymmetric GR stale-path expiry (Bug #5)
Progress_TimingFencingGR ==
    \/ Progress_TimingFencing
    \/ \E o, s \in Nodes : BgpStaleExpire(o, s)

Next_TimingFencingGR ==
    \/ Progress_TimingFencingGR
    \/ \E n \in Nodes : StartPartition(n)
    \/ HealPartition

Spec_TimingFencingGR == Init /\ [][Next_TimingFencingGR]_vars /\ WF_vars(Progress_TimingFencingGR)

\* Profile C1: Lazy pod lifecycle + voluntary handover + auto-unevict + drain (MC_HandoverLazy & Bug #7)
Progress_HandoverLazy ==
    \/ Progress_ElectionNoFaults
    \/ \E n \in Nodes : ReconcilePass1Hold(n)
    \/ \E n \in Nodes : PodStopComplete(n)
    \/ Tick

Next_HandoverLazy ==
    \/ Progress_HandoverLazy
    \/ \E n \in Nodes : LazyPodWake(n)
    \/ \E n \in Nodes : LazyPodIdleSleep(n)
    \/ \E n \in Nodes, sticky \in BOOLEAN : EvictPod(n, sticky)
    \/ \E n \in Nodes : DrainNode(n)
    \/ \E n \in Nodes : UndrainAfterHandover(n)

Spec_HandoverLazy == Init /\ [][Next_HandoverLazy]_vars /\ WF_vars(Progress_HandoverLazy)

\* Profile C2: Active pod drain/undrain cycle (Bug #3: stale-grant false re-claim)
Progress_DrainReclaim ==
    \/ Progress_ElectionNoFaults
    \/ \E n \in Nodes : ReconcilePass1Hold(n)
    \/ \E n \in Nodes : PodStopComplete(n)
    \/ Tick

Next_DrainReclaim ==
    \/ Progress_DrainReclaim
    \/ \E n \in Nodes : DrainNode(n)
    \/ \E n \in Nodes : UndrainNode(n)

Spec_DrainReclaim == Init /\ [][Next_DrainReclaim]_vars /\ WF_vars(Progress_DrainReclaim)

\* -------------------------------------------------------------------------
\* Safety Invariants
\* -------------------------------------------------------------------------
GrantOK(g) == (g = NO_GRANT) \/ (g[1] \in Nodes /\ g[2] \in 1..MAX_EPOCH)

TypeOK ==
    /\ DOMAIN alive = Nodes        /\ \A n \in Nodes : alive[n] \in BOOLEAN
    /\ DOMAIN reachable = Nodes    /\ \A n \in Nodes : reachable[n] \subseteq Nodes
    /\ DOMAIN underlayUp = Nodes   /\ \A n \in Nodes : underlayUp[n] \subseteq Nodes
    /\ partitioned        \in BOOLEAN
    /\ crashCount         \in 0..MAX_CRASHES
    /\ partCount          \in 0..MAX_PARTITIONS
    /\ evictCount         \in 0..MAX_EVICTS
    /\ drainCount         \in 0..MAX_DRAINS
    /\ wakeCount          \in 0..MAX_WAKES
    /\ DOMAIN advHost = Nodes      /\ \A n \in Nodes : advHost[n] \in AllHostStates
    /\ DOMAIN advPod = Nodes       /\ \A n \in Nodes : advPod[n] \subseteq AllWireFlags
    /\ DOMAIN advGrant = Nodes     /\ \A n \in Nodes : GrantOK(advGrant[n])
    /\ DOMAIN ribHost = Nodes      /\ \A o \in Nodes : DOMAIN ribHost[o] = Nodes /\ \A s \in Nodes : ribHost[o][s] \in AllHostStates
    /\ DOMAIN ribPod = Nodes       /\ \A o \in Nodes : DOMAIN ribPod[o] = Nodes /\ \A s \in Nodes : ribPod[o][s] \subseteq AllWireFlags
    /\ DOMAIN ribGrant = Nodes     /\ \A o \in Nodes : DOMAIN ribGrant[o] = Nodes /\ \A s \in Nodes : GrantOK(ribGrant[o][s])
    /\ DOMAIN staleTimer = Nodes   /\ \A o \in Nodes : DOMAIN staleTimer[o] = Nodes /\ \A s \in Nodes : staleTimer[o][s] \in 0..GR_STALE_TIME
    /\ DOMAIN drained = Nodes      /\ \A n \in Nodes : drained[n] \in BOOLEAN
    /\ DOMAIN masked = Nodes       /\ \A n \in Nodes : masked[n] \in BOOLEAN
    /\ DOMAIN evicting = Nodes     /\ \A n \in Nodes : evicting[n] \in BOOLEAN
    /\ DOMAIN autoUnevict = Nodes  /\ \A n \in Nodes : autoUnevict[n] \in BOOLEAN
    /\ DOMAIN localPhase = Nodes   /\ \A n \in Nodes : localPhase[n] \in AllPhases
    /\ DOMAIN fenceTimer = Nodes   /\ \A n \in Nodes : fenceTimer[n] \in 0..FENCE_TIME
    /\ DOMAIN quorumActive = Nodes /\ \A n \in Nodes : quorumActive[n] \in BOOLEAN
    /\ DOMAIN leaseElapsed = Nodes /\ \A n \in Nodes : leaseElapsed[n] \in 0..LEASE_TIME
    /\ DOMAIN obsOwner = Nodes     /\ \A n \in Nodes : obsOwner[n] \in Nodes \cup {NO_OWNER}
    /\ DOMAIN inHold = Nodes       /\ \A n \in Nodes : inHold[n] \in BOOLEAN
    /\ DOMAIN holdElapsed = Nodes  /\ \A n \in Nodes : holdElapsed[n] \in 0..TAKEOVER_HOLD
    /\ DOMAIN bundleEpoch = Nodes  /\ \A n \in Nodes : bundleEpoch[n] \in 1..MAX_EPOCH
    /\ DOMAIN grantLog = Anchors   /\ \A a \in Anchors : DOMAIN grantLog[a] = 1..MAX_EPOCH /\ \A e \in 1..MAX_EPOCH : grantLog[a][e] \subseteq Nodes
    /\ lastPromoEpoch     \in 0..MAX_EPOCH
    /\ releasedSincePromo \in BOOLEAN
    /\ stalePromoDetected \in BOOLEAN

\* Core split-brain safety: never two hosts with an active container simultaneously
AtMostOneRunningOwner ==
    \A n1, n2 \in Nodes :
        (localPhase[n1] \in ActiveContainerPhases /\ localPhase[n2] \in ActiveContainerPhases)
        => n1 = n2

\* Strict exclusivity including PAUSED lazy pods
AtMostOneExclusiveOwner ==
    \A n1, n2 \in Nodes :
        (localPhase[n1] # PH_STOPPED /\ localPhase[n2] # PH_STOPPED)
        => n1 = n2

\* No anchor ever votes for two distinct slots in the same epoch
SingleGrantPerAnchorPerEpoch ==
    \A a \in Anchors, e \in 1..MAX_EPOCH :
        Cardinality(grantLog[a][e]) <= 1

\* Quorum intersection: at most one slot ever achieves an anchor majority in any epoch
AtMostOneMajorityPerEpoch ==
    \A e \in 1..MAX_EPOCH, s1, s2 \in Nodes :
        (HasMajority(Cardinality({a \in Anchors : s1 \in grantLog[a][e]}), Cardinality(Anchors))
         /\ HasMajority(Cardinality({a \in Anchors : s2 \in grantLog[a][e]}), Cardinality(Anchors)))
        => s1 = s2

\* Self-fencing bound: once quorum is lost and lease expires, only STOPPED or FENCING is possible
NoRunningWithoutQuorumAfterLease ==
    \A n \in Nodes :
        ~quorumActive[n] => localPhase[n] \in {PH_STOPPED, PH_FENCING}

\* Drained hosts never acquire ownership (temporal action safety property)
DrainedHostAcquiresNoNewPods ==
    [][\A n \in Nodes :
        (drained[n] /\ localPhase[n] = PH_STOPPED) => localPhase'[n] = PH_STOPPED]_vars

\* Every new ownership promotion after release must use a strictly fresher epoch (Bug #3)
FreshEpochPerOwnership == ~stalePromoDetected

\* No host advertises OWNED_RUNNING while its local container is STOPPED (Bug #7)
NoOrphanedOwnedRunning ==
    \A n \in Nodes :
        (alive[n] /\ localPhase[n] = PH_STOPPED) => (W_OWNED_RUN \notin advPod[n])

\* -------------------------------------------------------------------------
\* Liveness / Temporal Properties
\* -------------------------------------------------------------------------

\* Eventually and persistently (even after crashes/partitions/evictions/drains),
\* an alive host owns the pod in READY (active) or PAUSED/READY (lazy).
EventuallyOwned ==
    <>[](\E n \in Nodes :
        alive[n] /\ localPhase[n] \in (IF PodStartup = "sleep" THEN {PH_PAUSED, PH_READY} ELSE {PH_READY}))

\* Any node persistently isolated from anchor quorum eventually self-fences to STOPPED
EventuallyFencesOnQuorumLoss ==
    \A n \in Nodes :
        [](([](alive[n] /\ ~RawQuorum(n))) => <>(localPhase[n] = PH_STOPPED))

\* A woken lazy pod eventually converges to READY (or is evicted/stopped cleanly)
LazyPodWakeConverges ==
    \A n \in Nodes :
        (localPhase[n] = PH_WAKING) ~> (localPhase[n] \in {PH_READY, PH_STOPPED})

\* A non-sticky evicted host automatically clears autoUnevict once a peer takes over
AutoUnevictConverges ==
    \A n \in Nodes :
        (autoUnevict[n] /\ ~drained[n] /\ alive[n]) ~> (~autoUnevict[n] \/ drained[n] \/ ~alive[n])

=============================================================================
