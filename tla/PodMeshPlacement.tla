--------------------------- MODULE PodMeshPlacement ---------------------------
(***************************************************************************)
(* Multi-Pod Deterministic Placement, Capacity Accounting, Conflicts       *)
(* (Anti-Affinity), and v0.3.8 New-Pod Quorum Gate Specification.          *)
(*                                                                         *)
(* Companion module to PodMeshProtocol.tla. Faithful to:                   *)
(*   - build_pod_bundles weight ordering (pod-mesh-ctl:1323-1376)          *)
(*   - HostState.__lt__ exact fractional headroom (pod-mesh-ctl:199-212)   *)
(*   - Pass 1 capacity deduction & Pass 2 Conflicts/CLAIM_GRANT            *)
(*     (pod-mesh-ctl:2112-2293)                                            *)
(*   - v0.3.8 New-Pod Quorum Gate (pod-mesh-ctl:2204-2213)                 *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, PodMeshCommon

CONSTANTS
    Nodes,                \* Ordered integer slots, e.g. {1, 2, 3, 4}
    Anchors,              \* Root triad T_0 \subseteq Nodes, e.g. {1, 2, 3}
    NumPods,              \* Number of bundles (Pods == 1..NumPods, descending weight order)
    PodMem,               \* [1..NumPods -> Nat]
    PodCpu,               \* [1..NumPods -> Nat]
    PodConflicts,         \* [1..NumPods -> SUBSET (1..NumPods)] (symmetric, irreflexive)
    InstalledOn,          \* [1..NumPods -> SUBSET Nodes]
    HostMaxMem,           \* [Nodes -> Nat]
    HostMaxCpu,           \* [Nodes -> Nat]
    MAX_EPOCH,            \* Bound on monotonic bundle_epochs
    MAX_CRASHES,          \* Bound on host crashes
    MAX_DRAINS,           \* Bound on node drains
    ENABLE_NEW_POD_GATE,  \* TRUE in v0.3.8/v0.3.9
    FIX_NEW_POD_GATE,     \* FALSE = faithful v0.3.9 (Bug #4); TRUE = fix failover gate
    FIX_SPLIT_GRANT,      \* Fixes Bug #1
    FIX_STALE_GRANT       \* Fixes Bugs #2 & #3

Pods == 1..NumPods

ASSUME
    /\ Nodes # {}
    /\ Anchors \subseteq Nodes
    /\ Anchors # {}
    /\ NumPods >= 1
    /\ MAX_EPOCH >= 1

\* -------------------------------------------------------------------------
\* Reusable scenario profiles for .cfg constant overrides (`<-`)
\* -------------------------------------------------------------------------

\* Profile 1 (MC_Placement.cfg): 4 nodes (3 anchors + 1 spoke), 3 pods:
\*   - Pod 1 (weight high): mem=2, cpu=2, conflicts with Pod 2, installed on all 4 nodes
\*   - Pod 2 (weight mid):  mem=2, cpu=1, conflicts with Pod 1, installed on all 4 nodes
\*   - Pod 3 (weight low):  mem=1, cpu=2, no conflicts, installed ONLY on {1, 2} (partial!)
\*   - Heterogeneous host capacities exercising HostState.__lt__ exact fractional headroom
\*     (e.g. 1/3 + 3/4 = 13/12 > 2/4 + 2/4 = 1 picks Node 1 over Node 2 for Pod 3) while
\*     ensuring surviving eligible hosts can fit all 3 pods after any single crash or drain:
\*     Node 1: (3, 4), Node 2: (4, 4), Node 3: (2, 4), Node 4: (3, 2)
MC_PodMem       == [p \in Pods |-> IF p = 1 THEN 2 ELSE IF p = 2 THEN 2 ELSE 1]
MC_PodCpu       == [p \in Pods |-> IF p = 1 THEN 2 ELSE IF p = 2 THEN 1 ELSE 2]
MC_PodConflicts == [p \in Pods |-> IF p = 1 THEN {2} ELSE IF p = 2 THEN {1} ELSE {}]
MC_InstalledOn  == [p \in Pods |-> IF p = 3 THEN {1, 2} ELSE Nodes]
MC_HostMaxMem   == [n \in Nodes |-> IF n = 2 THEN 4 ELSE IF n = 3 THEN 2 ELSE 3]
MC_HostMaxCpu   == [n \in Nodes |-> IF n = 4 THEN 2 ELSE 4]

\* Profile 2 (Bug4_NewPodQuorumGate.cfg): 3 anchors, 1 pod installed on 2 hosts {1, 2}
Bug4_PodMem       == [p \in Pods |-> 1]
Bug4_PodCpu       == [p \in Pods |-> 1]
Bug4_PodConflicts == [p \in Pods |-> {}]
Bug4_InstalledOn  == [p \in Pods |-> {1, 2}]
Bug4_HostMaxMem   == [n \in Nodes |-> 4]
Bug4_HostMaxCpu   == [n \in Nodes |-> 4]

\* -------------------------------------------------------------------------
\* State Variables
\* -------------------------------------------------------------------------
VARIABLES
    alive,          \* [Nodes -> BOOLEAN]
    drained,        \* [Nodes -> BOOLEAN]
    crashCount,     \* 0..MAX_CRASHES
    drainCount,     \* 0..MAX_DRAINS
    advHost,        \* [Nodes -> AllHostStates]
    advPod,         \* [Nodes -> [Pods -> SUBSET AllWireFlags]]
    advGrant,       \* [Nodes -> [Pods -> ({0} \X {0}) \cup (Nodes \X (1..MAX_EPOCH))]]
    ribHost,        \* [Nodes -> [Nodes -> AllHostStates]]
    ribPod,         \* [Nodes -> [Nodes -> [Pods -> SUBSET AllWireFlags]]]
    ribGrant,       \* [Nodes -> [Nodes -> [Pods -> ({0} \X {0}) \cup (Nodes \X (1..MAX_EPOCH))]]]
    localOwned,     \* [Nodes -> SUBSET Pods]  (pods actively owned/running locally)
    obsOwner,       \* [Nodes -> [Pods -> Nodes \cup {NO_OWNER}]]
    bundleEpoch,    \* [Nodes -> [Pods -> 1..MAX_EPOCH]]
    grantLog        \* [Pods -> [Anchors -> [1..MAX_EPOCH -> SUBSET Nodes]]]

vars == <<
    alive, drained, crashCount, drainCount,
    advHost, advPod, advGrant,
    ribHost, ribPod, ribGrant,
    localOwned, obsOwner, bundleEpoch, grantLog
>>

\* -------------------------------------------------------------------------
\* Indexed RIB Views per Observer
\* -------------------------------------------------------------------------
LiveHosts(n)    == {h \in Nodes : ribHost[n][h] # HOST_NONE}
SchedNodes(n)   == {h \in Nodes : ribHost[n][h] = HOST_READY}
DrainedNodes(n) == {h \in Nodes : ribHost[n][h] = HOST_STOPPED}
LiveAnchors(n)  == {a \in Anchors : ribHost[n][a] # HOST_NONE}

RawQuorum(n) ==
    (ribHost[n][n] # HOST_NONE) /\ HasMajority(Cardinality(LiveAnchors(n)), Cardinality(Anchors))

EligSrcs(n, p)   == {h \in Nodes : ribHost[n][h] # HOST_NONE /\ W_ELIGIBLE \in ribPod[n][h][p]}
VetoSrcs(n, p)   == {h \in Nodes : ribHost[n][h] # HOST_NONE /\ W_VETOED \in ribPod[n][h][p]}
IntentSrcs(n, p) == {h \in Nodes : ribHost[n][h] # HOST_NONE /\ W_CLAIM \in ribPod[n][h][p]}
\* READY and OWNED_PAUSED also imply ownership and deduct capacity (pod-mesh-ctl:2434-2441)
OwnedSrcs(n, p)  ==
    {h \in Nodes :
        ribHost[n][h] # HOST_NONE /\ (
            \/ W_OWNED_RUN \in ribPod[n][h][p]
            \/ W_OWNED_PAUSE \in ribPod[n][h][p]
            \/ W_READY \in ribPod[n][h][p]
        )}

GrantVoteOf(n, a, p) ==
    IF ribHost[n][a] # HOST_NONE THEN ribGrant[n][a][p] ELSE NO_GRANT

GrantCount(n, p, slot, ep) ==
    Cardinality({a \in Anchors : GrantVoteOf(n, a, p) = <<slot, ep>>})

MaxPossibleVotes(n, p, s, ep) ==
    Cardinality({a \in Anchors :
        LET g == GrantVoteOf(n, a, p)
        IN g = <<s, ep>> \/ g[2] < ep})

MaxLivePossibleVotes(n, p, s, ep) ==
    Cardinality({a \in Anchors :
        ribHost[n][a] # HOST_NONE /\ (
            LET g == ribGrant[n][a][p]
            IN g = <<s, ep>> \/ g[2] < ep)})

\* Dead hosts (s \notin LiveHosts(n)) cannot win or run in crash-only placement model.
\* A live host that is neither claiming nor owning in n's RIB and cannot reach majority
\* from remaining live anchors also cannot promote in epoch ep.
SafeSplitAdvance(n, p, claimWinner, ep) ==
    \A s \in Nodes \ {claimWinner} :
        \/ ribHost[n][s] = HOST_NONE
        \/ (s = n /\ p \notin localOwned[n] /\ W_OWNED_RUN \notin advPod[n][p])
        \/ ~HasMajority(MaxPossibleVotes(n, p, s, ep), Cardinality(Anchors))
        \/ (/\ s \notin IntentSrcs(n, p)
            /\ s \notin OwnedSrcs(n, p)
            /\ ~HasMajority(MaxLivePossibleVotes(n, p, s, ep), Cardinality(Anchors)))

NextEpoch(ep) == IF ep < MAX_EPOCH THEN ep + 1 ELSE MAX_EPOCH

\* -------------------------------------------------------------------------
\* Sequential Pass 2 Fold Over Ordered Bundles p = 1..NumPods
\* Matches pod-mesh-ctl:2195-2293 exact weight-ordered capacity deduction
\* and symmetric Conflicts anti-affinity exclusion.
\* Call-by-value helper operators avoid TLC LET re-evaluation overhead.
\* -------------------------------------------------------------------------
RECURSIVE Pass2Fold(_, _, _, _, _, _, _, _, _, _, _)

Pass2A1Finish(n, p, remMem, remCpu, bOwner, aPod, aGrant, bEpoch, oOwner, lOwned, gLog,
              cw, baseEp, canGrant, canSplitAdv, voteEp, selfMaj, cancelLose) ==
    LET suppressGrant == selfMaj /\ FIX_STALE_GRANT /\ (n \in Anchors)
    IN Pass2Fold(
        n, p + 1,
        [remMem EXCEPT ![cw] = @ - PodMem[p]],
        [remCpu EXCEPT ![cw] = @ - PodCpu[p]],
        [bOwner EXCEPT ![p] = cw],
        IF selfMaj THEN [aPod EXCEPT ![p] = (@ \ {W_CLAIM}) \cup {W_OWNED_RUN}]
        ELSE IF cancelLose THEN [aPod EXCEPT ![p] = @ \ {W_CLAIM}]
        ELSE aPod,
        IF suppressGrant THEN [aGrant EXCEPT ![p] = NO_GRANT]
        ELSE IF canGrant \/ canSplitAdv THEN [aGrant EXCEPT ![p] = <<cw, voteEp>>]
        ELSE aGrant,
        IF selfMaj /\ FIX_STALE_GRANT THEN [bEpoch EXCEPT ![p] = NextEpoch(baseEp)]
        ELSE [bEpoch EXCEPT ![p] = voteEp],
        IF selfMaj THEN [oOwner EXCEPT ![p] = n] ELSE oOwner,
        IF selfMaj THEN lOwned \cup {p} ELSE lOwned,
        IF (n \in Anchors) /\ ~suppressGrant /\ (canGrant \/ canSplitAdv)
        THEN [gLog EXCEPT ![p][n][voteEp] = @ \cup {cw}]
        ELSE gLog)

Pass2A1Step(n, p, remMem, remCpu, bOwner, aPod, aGrant, bEpoch, oOwner, lOwned, gLog,
            validCl, cw, baseEp, existing) ==
    LET canGrant == (n \in Anchors) /\ (existing = NO_GRANT \/ existing[2] < baseEp)
        canSplitAdv ==
            FIX_SPLIT_GRANT /\ (n \in Anchors)
            /\ existing # NO_GRANT /\ existing[2] = baseEp
            /\ existing[1] # cw /\ baseEp < MAX_EPOCH
            /\ SafeSplitAdvance(n, p, cw, baseEp)
        selfMaj == (n \in validCl) /\ HasMajority(GrantCount(n, p, n, baseEp), Cardinality(Anchors))
        cancelLose ==
            (W_CLAIM \in aPod[p]) /\ ~selfMaj /\ (
                IF FIX_SPLIT_GRANT
                THEN (n # cw) \/ (n \notin validCl)
                ELSE (n \notin validCl) /\ (cw # n)
            )
    IN Pass2A1Finish(n, p, remMem, remCpu, bOwner, aPod, aGrant, bEpoch, oOwner, lOwned, gLog,
                     cw, baseEp, canGrant, canSplitAdv,
                     IF canSplitAdv THEN NextEpoch(baseEp) ELSE baseEp,
                     selfMaj, cancelLose)

Pass2A2Finish(n, p, remMem, remCpu, bOwner, aPod, aGrant, bEpoch, oOwner, lOwned, gLog,
              hasCand, cw, doUngrant, a2Ep, doClaim, doSelfGr) ==
    Pass2Fold(
        n, p + 1,
        IF hasCand THEN [remMem EXCEPT ![cw] = @ - PodMem[p]] ELSE remMem,
        IF hasCand THEN [remCpu EXCEPT ![cw] = @ - PodCpu[p]] ELSE remCpu,
        IF hasCand THEN [bOwner EXCEPT ![p] = cw] ELSE bOwner,
        IF doClaim THEN [aPod EXCEPT ![p] = @ \cup {W_CLAIM}]
        ELSE [aPod EXCEPT ![p] = @ \ {W_CLAIM}],
        IF doSelfGr THEN [aGrant EXCEPT ![p] = <<n, a2Ep>>]
        ELSE IF doUngrant THEN [aGrant EXCEPT ![p] = NO_GRANT]
        ELSE aGrant,
        [bEpoch EXCEPT ![p] = a2Ep],
        oOwner,
        lOwned,
        IF doSelfGr THEN [gLog EXCEPT ![p][n][a2Ep] = @ \cup {n}] ELSE gLog)

Pass2A2Step(n, p, remMem, remCpu, bOwner, aPod, aGrant, bEpoch, oOwner, lOwned, gLog,
            fitHosts, baseEp, existing) ==
    LET doUngrant == (n \in Anchors) /\ (existing # NO_GRANT \/ aGrant[p] # NO_GRANT)
        hasCand   == fitHosts # {}
        cw        == IF hasCand THEN BestHost(fitHosts, remMem, remCpu, HostMaxMem, HostMaxCpu) ELSE NO_OWNER
    IN Pass2A2Finish(n, p, remMem, remCpu, bOwner, aPod, aGrant, bEpoch, oOwner, lOwned, gLog,
                     hasCand, cw, doUngrant,
                     IF doUngrant THEN NextEpoch(baseEp) ELSE baseEp,
                     hasCand /\ (cw = n),
                     hasCand /\ (cw = n) /\ (n \in Anchors) /\ (~doUngrant \/ baseEp < MAX_EPOCH))

Pass2Dispatch(n, p, remMem, remCpu, bOwner, aPod, aGrant, bEpoch, oOwner, lOwned, gLog,
              fitHosts, validCl, baseEp, existing) ==
    IF validCl # {} THEN
        Pass2A1Step(n, p, remMem, remCpu, bOwner, aPod, aGrant, bEpoch, oOwner, lOwned, gLog,
                    validCl, MinInt(validCl), baseEp, existing)
    ELSE
        Pass2A2Step(n, p, remMem, remCpu, bOwner, aPod, aGrant, bEpoch, oOwner, lOwned, gLog,
                    fitHosts, baseEp, existing)

Pass2Fold(n, p, remMem, remCpu, bOwner, aPod, aGrant, bEpoch, oOwner, lOwned, gLog) ==
    IF p > NumPods THEN
        [remMem |-> remMem, remCpu |-> remCpu, bOwner |-> bOwner,
         aPod |-> aPod, aGrant |-> aGrant, bEpoch |-> bEpoch,
         oOwner |-> oOwner, lOwned |-> lOwned, gLog |-> gLog]
    ELSE IF bOwner[p] # NO_OWNER THEN
        Pass2Fold(n, p + 1, remMem, remCpu, bOwner, aPod, aGrant, bEpoch, oOwner, lOwned, gLog)
    ELSE
        LET
            \* New-Pod Quorum Gate (v0.3.8, pod-mesh-ctl:2204-2213)
            \* Faithful v0.3.9 checks prevOwned from obsOwner BEFORE Pass 1 popped it.
            \* On Reconcile 2 after failover, obsOwner[n][p] is NO_OWNER, so prevOwned is FALSE!
            \* FIX_NEW_POD_GATE bypasses this broken gate once RawQuorum(n) (post-EOR) holds.
            blockedByGate ==
                ENABLE_NEW_POD_GATE /\ ~FIX_NEW_POD_GATE /\ (obsOwner[n][p] = NO_OWNER) /\ (
                    LET maj == (Cardinality(Anchors) \div 2) + 1
                        lv  == Cardinality(LiveHosts(n))
                        qn  == IF lv < maj THEN lv ELSE maj
                        kh  == (EligSrcs(n, p) \cup VetoSrcs(n, p))
                    IN Cardinality(kh) < qn
                )
        IN
            IF blockedByGate THEN
                Pass2Fold(n, p + 1, remMem, remCpu, bOwner,
                          [aPod EXCEPT ![p] = @ \ {W_CLAIM}],
                          aGrant, bEpoch, oOwner, lOwned, gLog)
            ELSE
                LET
                    \* Allowed hosts: schedulable, eligible, unvetoed, not conflicting (2215-2225)
                    forbidden == {bOwner[c] : c \in {k \in PodConflicts[p] : bOwner[k] # NO_OWNER}}
                    fitHosts  ==
                        {h \in Nodes :
                            /\ ribHost[n][h] = HOST_READY
                            /\ ~(drained[n] /\ h = n)
                            /\ W_ELIGIBLE \in ribPod[n][h][p]
                            /\ W_VETOED \notin ribPod[n][h][p]
                            /\ h \notin forbidden
                            /\ remMem[h] >= PodMem[p]
                            /\ remCpu[h] >= PodCpu[p]}
                    baseEp ==
                        MaxInt({bEpoch[p], 1} \cup {GrantVoteOf(n, a, p)[2] : a \in Anchors})
                    existing ==
                        IF n \in Anchors THEN GrantVoteOf(n, n, p) ELSE NO_GRANT
                IN Pass2Dispatch(n, p, remMem, remCpu, bOwner, aPod, aGrant, bEpoch, oOwner, lOwned, gLog,
                                 fitHosts,
                                 {h \in fitHosts : W_CLAIM \in ribPod[n][h][p]},
                                 baseEp, existing)

\* -------------------------------------------------------------------------
\* Initial State
\* -------------------------------------------------------------------------
Init ==
    /\ alive       = [n \in Nodes |-> TRUE]
    /\ drained     = [n \in Nodes |-> FALSE]
    /\ crashCount  = 0
    /\ drainCount  = 0
    /\ advHost     = [n \in Nodes |-> HOST_READY]
    /\ advPod      = [n \in Nodes |-> [p \in Pods |->
                         IF n \in InstalledOn[p] THEN {W_ELIGIBLE} ELSE {}]]
    /\ advGrant    = [n \in Nodes |-> [p \in Pods |-> NO_GRANT]]
    /\ ribHost     = [o \in Nodes |-> [s \in Nodes |-> HOST_READY]]
    /\ ribPod      = [o \in Nodes |-> [s \in Nodes |-> [p \in Pods |->
                         IF s \in InstalledOn[p] THEN {W_ELIGIBLE} ELSE {}]]]
    /\ ribGrant    = [o \in Nodes |-> [s \in Nodes |-> [p \in Pods |-> NO_GRANT]]]
    /\ localOwned  = [n \in Nodes |-> {}]
    /\ obsOwner    = [n \in Nodes |-> [p \in Pods |-> NO_OWNER]]
    /\ bundleEpoch = [n \in Nodes |-> [p \in Pods |-> 1]]
    /\ grantLog    = [p \in Pods |-> [a \in Anchors |-> [e \in 1..MAX_EPOCH |-> {}]]]

\* -------------------------------------------------------------------------
\* Actions
\* -------------------------------------------------------------------------
ReconcileWithP1Veto(n, p1Winner, p1Vetoed) ==
    Pass2Fold(n, 1,
        [h \in Nodes |-> HostMaxMem[h] - SumOver({p \in Pods : p1Winner[p] = h}, PodMem)],
        [h \in Nodes |-> HostMaxCpu[h] - SumOver({p \in Pods : p1Winner[p] = h}, PodCpu)],
        p1Winner,
        [p \in Pods |->
            IF p1Winner[p] # NO_OWNER THEN
                IF (p1Winner[p] = n /\ p1Vetoed[p]) \/ (n \in OwnedSrcs(n, p) /\ p1Winner[p] # n)
                THEN advPod[n][p] \ {W_OWNED_RUN, W_CLAIM}
                ELSE advPod[n][p] \ {W_CLAIM}
            ELSE advPod[n][p]],
        [p \in Pods |->
            IF FIX_STALE_GRANT /\ p1Winner[p] # NO_OWNER /\ n \in Anchors /\ advGrant[n][p] # NO_GRANT
            THEN NO_GRANT ELSE advGrant[n][p]],
        [p \in Pods |->
            IF FIX_STALE_GRANT /\ p1Winner[p] # NO_OWNER /\ n \in Anchors /\ advGrant[n][p] # NO_GRANT
            THEN NextEpoch(MaxInt({bundleEpoch[n][p], advGrant[n][p][2]}))
            ELSE bundleEpoch[n][p]],
        [p \in Pods |-> IF p1Winner[p] # NO_OWNER THEN p1Winner[p] ELSE NO_OWNER],
        {p \in Pods : p1Winner[p] = n /\ ~p1Vetoed[p]},
        grantLog)

ReconcileWithP1(n, p1Winner) ==
    ReconcileWithP1Veto(n, p1Winner,
        [p \in Pods |->
            p1Winner[p] # NO_OWNER /\ (
                (p1Winner[p] \in DrainedNodes(n))
                \/ (p1Winner[p] \in VetoSrcs(n, p))
                \/ (p1Winner[p] = n /\ drained[n])
            )])

ReconcileCompute(n) ==
    ReconcileWithP1(n,
        [p \in Pods |->
            LET os == OwnedSrcs(n, p)
            IN IF os # {} THEN MinInt(os) ELSE NO_OWNER])

ReconcileChanges(n, res) ==
    \/ res.aPod # advPod[n]
    \/ res.aGrant # advGrant[n]
    \/ res.bEpoch # bundleEpoch[n]
    \/ res.oOwner # obsOwner[n]
    \/ res.lOwned # localOwned[n]

CanReconcile(n) ==
    alive[n] /\ RawQuorum(n) /\ ReconcileChanges(n, ReconcileCompute(n))

ApplyReconcile(n, res) ==
    /\ ReconcileChanges(n, res)
    /\ advPod'      = [advPod EXCEPT ![n] = res.aPod]
    /\ advGrant'    = [advGrant EXCEPT ![n] = res.aGrant]
    /\ ribPod'      = [ribPod EXCEPT ![n][n] = res.aPod]
    /\ ribGrant'    = [ribGrant EXCEPT ![n][n] = res.aGrant]
    /\ bundleEpoch' = [bundleEpoch EXCEPT ![n] = res.bEpoch]
    /\ obsOwner'    = [obsOwner EXCEPT ![n] = res.oOwner]
    /\ localOwned'  = [localOwned EXCEPT ![n] = res.lOwned]
    /\ grantLog'    = res.gLog
    /\ UNCHANGED <<alive, drained, crashCount, drainCount, advHost, ribHost>>

ReconcilePlacement(n) ==
    /\ alive[n]
    /\ RawQuorum(n)
    /\ ApplyReconcile(n, ReconcileCompute(n))

BgpSyncObserver(o) ==
    /\ alive[o]
    /\ \E s \in Nodes :
        s # o /\ alive[s] /\ (ribHost[o][s] # advHost[s]
                              \/ ribPod[o][s] # advPod[s]
                              \/ (s \in Anchors /\ ribGrant[o][s] # advGrant[s]))
    /\ ribHost' = [ribHost EXCEPT ![o] = [s \in Nodes |->
           IF s # o /\ alive[s] THEN advHost[s] ELSE ribHost[o][s]]]
    /\ ribPod' = [ribPod EXCEPT ![o] = [s \in Nodes |->
           IF s # o /\ alive[s] THEN advPod[s] ELSE ribPod[o][s]]]
    /\ ribGrant' = [ribGrant EXCEPT ![o] = [s \in Nodes |->
           IF s # o /\ alive[s] /\ s \in Anchors THEN advGrant[s] ELSE ribGrant[o][s]]]
    /\ UNCHANGED <<alive, drained, crashCount, drainCount,
                   advHost, advPod, advGrant,
                   localOwned, obsOwner, bundleEpoch, grantLog>>

\* Cluster-wide BGP convergence round for multi-pod placement profile:
\* Initial boot runs in synchronous reconcile->sync rounds so all 3 pods reach a
\* single canonical steady state (avoiding 18x grantLog/bundleEpoch boot duplication);
\* once a crash or drain fault fires, ReconcilePlacement(n) and BgpSyncAll interleave
\* asynchronously in all orders.
BgpSyncAll ==
    /\ \E o, s \in Nodes :
        o # s /\ alive[o] /\ alive[s] /\ (ribHost[o][s] # advHost[s]
                                          \/ ribPod[o][s] # advPod[s]
                                          \/ (s \in Anchors /\ ribGrant[o][s] # advGrant[s]))
    /\ (crashCount = 0 /\ drainCount = 0) => \A n \in Nodes : ~CanReconcile(n)
    /\ ribHost' = [o \in Nodes |-> [s \in Nodes |->
           IF alive[o] /\ s # o /\ alive[s] THEN advHost[s] ELSE ribHost[o][s]]]
    /\ ribPod' = [o \in Nodes |-> [s \in Nodes |->
           IF alive[o] /\ s # o /\ alive[s] THEN advPod[s] ELSE ribPod[o][s]]]
    /\ ribGrant' = [o \in Nodes |-> [s \in Nodes |->
           IF alive[o] /\ s # o /\ alive[s] /\ s \in Anchors THEN advGrant[s] ELSE ribGrant[o][s]]]
    /\ UNCHANGED <<alive, drained, crashCount, drainCount,
                   advHost, advPod, advGrant,
                   localOwned, obsOwner, bundleEpoch, grantLog>>

\* Steady-state predicate: all pods owned, observed, and RIBs converged across live hosts
AllPodsConverged ==
    /\ \A p \in Pods : \E h \in Nodes : alive[h] /\ p \in localOwned[h]
    /\ \A o \in Nodes : alive[o] => \A p \in Pods : obsOwner[o][p] # NO_OWNER
    /\ \A o \in Nodes : alive[o] =>
        \A s \in Nodes : (s # o /\ alive[s]) =>
            (ribHost[o][s] = advHost[s]
             /\ ribPod[o][s] = advPod[s]
             /\ (s \in Anchors => ribGrant[o][s] = advGrant[s]))

DrainNode(n) ==
    /\ drainCount < MAX_DRAINS
    /\ crashCount = 0
    /\ AllPodsConverged
    /\ alive[n]
    /\ ~drained[n]
    /\ localOwned[n] # {}
    /\ \A p \in Pods : \E m \in InstalledOn[p] \ {n} : alive[m] /\ ~drained[m]
    /\ drained'    = [drained EXCEPT ![n] = TRUE]
    /\ advHost'    = [advHost EXCEPT ![n] = HOST_STOPPED]
    /\ ribHost'    = [ribHost EXCEPT ![n][n] = HOST_STOPPED]
    /\ drainCount' = drainCount + 1
    /\ UNCHANGED <<alive, crashCount, advPod, advGrant, ribPod, ribGrant,
                   localOwned, obsOwner, bundleEpoch, grantLog>>

UndrainNode(n) ==
    /\ alive[n]
    /\ drained[n]
    /\ localOwned[n] = {}
    /\ AllPodsConverged
    /\ drained' = [drained EXCEPT ![n] = FALSE]
    /\ advHost' = [advHost EXCEPT ![n] = HOST_READY]
    /\ ribHost' = [ribHost EXCEPT ![n][n] = HOST_READY]
    /\ UNCHANGED <<alive, crashCount, drainCount, advPod, advGrant, ribPod, ribGrant,
                   localOwned, obsOwner, bundleEpoch, grantLog>>

HostCrash(n) ==
    /\ crashCount < MAX_CRASHES
    /\ drainCount = 0
    /\ AllPodsConverged
    /\ alive[n]
    /\ localOwned[n] # {}
    /\ HasMajority(Cardinality({a \in Anchors \ {n} : alive[a]}), Cardinality(Anchors))
    /\ \A p \in Pods : \E m \in InstalledOn[p] \ {n} : alive[m] /\ ~drained[m]
    /\ alive'      = [alive EXCEPT ![n] = FALSE]
    /\ drained'    = [drained EXCEPT ![n] = FALSE]
    /\ crashCount' = crashCount + 1
    /\ advHost'    = [advHost EXCEPT ![n] = HOST_NONE]
    /\ advPod'     = [advPod EXCEPT ![n] = [p \in Pods |-> {}]]
    /\ advGrant'   = [advGrant EXCEPT ![n] = [p \in Pods |-> NO_GRANT]]
    /\ ribHost'    = [o \in Nodes |-> [s \in Nodes |->
                         IF o = n \/ s = n THEN HOST_NONE ELSE ribHost[o][s]]]
    /\ ribPod'     = [o \in Nodes |-> [s \in Nodes |->
                         IF o = n \/ s = n THEN [p \in Pods |-> {}] ELSE ribPod[o][s]]]
    /\ ribGrant'   = [o \in Nodes |-> [s \in Nodes |->
                         IF o = n \/ s = n THEN [p \in Pods |-> NO_GRANT] ELSE ribGrant[o][s]]]
    /\ localOwned' = [localOwned EXCEPT ![n] = {}]
    /\ obsOwner'   = [obsOwner EXCEPT ![n] = [p \in Pods |-> NO_OWNER]]
    /\ UNCHANGED <<drainCount, bundleEpoch, grantLog>>

\* -------------------------------------------------------------------------
\* Profile Next Relations & Specifications
\* -------------------------------------------------------------------------
Progress_Placement ==
    \/ \E n \in Nodes : ReconcilePlacement(n)
    \/ BgpSyncAll

Next_Placement ==
    \/ Progress_Placement
    \/ \E n \in Nodes : DrainNode(n)
    \/ \E n \in Nodes : UndrainNode(n)
    \/ \E n \in Nodes : HostCrash(n)

Spec_Placement == Init /\ [][Next_Placement]_vars /\ WF_vars(Progress_Placement)

\* Minimal profile for Bug #4 (crash failover only, full per-observer async RIB sync)
Progress_GateFailover ==
    \/ \E n \in Nodes : ReconcilePlacement(n)
    \/ \E o \in Nodes : BgpSyncObserver(o)

Next_GateFailover ==
    \/ Progress_GateFailover
    \/ \E n \in Nodes : HostCrash(n)

Spec_GateFailover == Init /\ [][Next_GateFailover]_vars /\ WF_vars(Progress_GateFailover)

\* -------------------------------------------------------------------------
\* Safety Invariants & Liveness Properties
\* -------------------------------------------------------------------------
GrantOK(g) == (g = NO_GRANT) \/ (g[1] \in Nodes /\ g[2] \in 1..MAX_EPOCH)

TypeOK ==
    /\ DOMAIN alive = Nodes        /\ \A n \in Nodes : alive[n] \in BOOLEAN
    /\ DOMAIN drained = Nodes      /\ \A n \in Nodes : drained[n] \in BOOLEAN
    /\ crashCount  \in 0..MAX_CRASHES
    /\ drainCount  \in 0..MAX_DRAINS
    /\ DOMAIN advHost = Nodes      /\ \A n \in Nodes : advHost[n] \in AllHostStates
    /\ DOMAIN advPod = Nodes       /\ \A n \in Nodes : DOMAIN advPod[n] = Pods /\ \A p \in Pods : advPod[n][p] \subseteq AllWireFlags
    /\ DOMAIN advGrant = Nodes     /\ \A n \in Nodes : DOMAIN advGrant[n] = Pods /\ \A p \in Pods : GrantOK(advGrant[n][p])
    /\ DOMAIN ribHost = Nodes      /\ \A o \in Nodes : DOMAIN ribHost[o] = Nodes /\ \A s \in Nodes : ribHost[o][s] \in AllHostStates
    /\ DOMAIN ribPod = Nodes       /\ \A o \in Nodes : DOMAIN ribPod[o] = Nodes /\ \A s \in Nodes : DOMAIN ribPod[o][s] = Pods /\ \A p \in Pods : ribPod[o][s][p] \subseteq AllWireFlags
    /\ DOMAIN ribGrant = Nodes     /\ \A o \in Nodes : DOMAIN ribGrant[o] = Nodes /\ \A s \in Nodes : DOMAIN ribGrant[o][s] = Pods /\ \A p \in Pods : GrantOK(ribGrant[o][s][p])
    /\ DOMAIN localOwned = Nodes   /\ \A n \in Nodes : localOwned[n] \subseteq Pods
    /\ DOMAIN obsOwner = Nodes     /\ \A n \in Nodes : DOMAIN obsOwner[n] = Pods /\ \A p \in Pods : obsOwner[n][p] \in Nodes \cup {NO_OWNER}
    /\ DOMAIN bundleEpoch = Nodes  /\ \A n \in Nodes : DOMAIN bundleEpoch[n] = Pods /\ \A p \in Pods : bundleEpoch[n][p] \in 1..MAX_EPOCH
    /\ DOMAIN grantLog = Pods      /\ \A p \in Pods : DOMAIN grantLog[p] = Anchors /\ \A a \in Anchors : DOMAIN grantLog[p][a] = 1..MAX_EPOCH /\ \A e \in 1..MAX_EPOCH : grantLog[p][a][e] \subseteq Nodes

\* Never two hosts owning the same pod simultaneously
AtMostOneOwnerPerPod ==
    \A p \in Pods, n1, n2 \in Nodes :
        (p \in localOwned[n1] /\ p \in localOwned[n2]) => n1 = n2

\* Every alive host respects both memory and CPU budgets
CapacityRespected ==
    \A n \in Nodes :
        alive[n] =>
            /\ SumOver(localOwned[n], PodMem) <= HostMaxMem[n]
            /\ SumOver(localOwned[n], PodCpu) <= HostMaxCpu[n]

\* No host simultaneously owns two conflicting bundles (Conflicts=)
AntiAffinityRespected ==
    \A n \in Nodes : \A p1, p2 \in localOwned[n] :
        p2 \notin PodConflicts[p1]

\* Pods only run on hosts where they are installed
EligibilityRespected ==
    \A n \in Nodes : \A p \in localOwned[n] :
        n \in InstalledOn[p]

\* Drained hosts never acquire ownership of new pods (action safety property)
DrainedHostAcquiresNoNewPods ==
    [][\A n \in Nodes : drained[n] => localOwned'[n] \subseteq localOwned[n]]_vars

\* Quorum intersection per pod per epoch
AtMostOneMajorityPerEpoch ==
    \A p \in Pods, e \in 1..MAX_EPOCH :
        Cardinality({s \in UNION {grantLog[p][a][e] : a \in Anchors} :
            HasMajority(Cardinality({a \in Anchors : s \in grantLog[p][a][e]}), Cardinality(Anchors))}) <= 1

\* Every pod eventually and persistently becomes owned by an alive host (even after crash/drain)
EventuallyAllSchedulableOwned ==
    \A p \in Pods : <>[](\E n \in Nodes : alive[n] /\ p \in localOwned[n])

=============================================================================
