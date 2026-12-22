# `systemd-pod` v0.3.9 TLA+ Formal Specification Suite

Formal TLA+ model and exhaustive TLC verification suite for the leaderless clustering protocol in `systemd-pod` **v0.3.9** (commit `31e2441`).

The specification is grounded directly in the production implementation (`host/usr/lib/systemd/pod-mesh-ctl` and `host/usr/lib/systemd/pod-runtime`; see [`PROTOCOL_MODEL.md`](PROTOCOL_MODEL.md) for the complete line-by-line extraction and doc-vs-code audit). A single parameterized model with toggleable `FIX_*` booleans (`FALSE` = faithful `v0.3.9`) both:

1. **Reproduces 7 real `v0.3.9` protocol bugs** (`bugs/Bug1_*.cfg` – `bugs/Bug7_*.cfg`), including a newly discovered pre-propagation symmetric-partition split-brain (`Bug6`), and
2. **Exhaustively verifies safety and liveness** across election, self-fencing, lazy pod wake/sleep, voluntary handover, and multi-pod placement when the corresponding fixes are enabled — while also proving unconditional `v0.3.9` election safety with all `FIX_* = FALSE`.

*(For the next-generation causal/epoch protocol redesign motivated by these findings, see [`v04/`](v04/).)*

---

## 1. Architecture & Code Mapping

### Directory Layout

| File / Directory | Role |
| --- | --- |
| [`PodMeshCommon.tla`](PodMeshCommon.tla) | Shared SAFI 133 wire-state encodings (`HOST_CAPACITY`, `POD_RECORD`), local execution phases (`PH_*`), quorum helpers (`HasMajority`), and the exact cross-multiplied integer `HostState.__lt__` comparator (`HostBetter`, `BestHost`). |
| [`PodMeshProtocol.tla`](PodMeshProtocol.tla) | Core single-bundle protocol specification: root anchor triad (`T_0`, 2-of-3 quorum) + optional spoke workers, asynchronous per-observer BGP/BMP RIB views, SAFI 1 underlay filtering, `CLAIM_INTENT`/`CLAIM_GRANT` monotonic-epoch voting, bounded saturating timers (lease, fence, voluntary hold, takeover hold-down, GR stale-path), lazy pod `PAUSED` → `WAKING` → `RUNNING` → `READY` → `PAUSED` cycle, v0.3.9 stop-before-mask eviction + `auto-unevict`, and node drain/undrain. |
| [`PodMeshPlacement.tla`](PodMeshPlacement.tla) | Companion multi-pod deterministic placement & capacity solver: descending-weight `Pass2Fold`, Pass 1/Pass 2 memory and CPU deduction, symmetric `Conflicts=` anti-affinity, partial `InstalledOn` sets, drain/crash failover, and the v0.3.8 new-pod quorum gate. |
| [`MC_*.cfg`](.) | 5 passing TLC model-checking profiles run automatically by `./run-tlc.sh --all` (all verified exhaustively with `-coverage 1` and zero dead actions). |
| [`bugs/Bug*.cfg`](bugs/) | 7 expected-counterexample configurations targeting faithful `v0.3.9` (`FIX_* = FALSE`) to reproduce confirmed protocol bugs (`Bug1`–`Bug7`). |
| [`run-tlc.sh`](run-tlc.sh) | SANY + TLC runner with automatic config-to-spec matching (`\* SPEC: <Spec>.tla`), isolated temporary metadirs (no `states/` or `*_TTrace_*` leftovers), and fail-fast exit codes. |
| [`PROTOCOL_MODEL.md`](PROTOCOL_MODEL.md) | Ground-truth extraction of `pod-mesh-ctl` (5,207 LOC) and `pod-runtime` (3,735 LOC) at commit `31e2441`, including doc-vs-code discrepancies and edge-case analysis. |

### Abstraction Mapping to `pod-mesh-ctl` / `pod-runtime`

| Protocol Mechanism | Implementation (`pod-mesh-ctl` / `pod-runtime`) | TLA+ Representation |
| --- | --- | --- |
| Cluster topology & anchor quorum | Slot-stable `POD_MESH_NODES`, root triad `T_0 = nodes[0..2]`, `2 * live_anchors > len(anchors)` (`pod-mesh-ctl:787–896, 2014–2015`) | Ordered integer slots `Nodes`, root triad `Anchors \subseteq Nodes`, `RawQuorum(n)` with `HasMajority` |
| SAFI 133 FlowSpec wire state | `encode_safi133_nlri`, `build_notify_packet`, `_index_safi_rib` (`80–97, 1620–1735, 2391–2449`); `READY` and `OWNED_PAUSED` also imply ownership (`2434–2441`) | Originated `advHost`, `advPod`, `advGrant` per host; `OwnedSrcs` includes `W_OWNED_RUN`, `W_OWNED_PAUSE`, and `W_READY` |
| Async BGP/BMP & SAFI 1 underlay filter | `cmd_bmp` wakes on BMP frames and reads point-in-time `bgpd.vty` snapshots (`1858–1974, 4930–5065`); drops `src \notin unicast_v6s` (`1956–1957`) | Per-observer `ribHost[o][s]`, `ribPod[o][s]`, `ribGrant[o][s]` updated asynchronously via `BgpSyncObserver(o)` (or `BgpSyncAll` in `Spec_Placement`); filtered by `underlayUp[o]` in `EffHost`/`EffPod`/`EffGrant` |
| Event-sourced `CLAIM_INTENT` / `CLAIM_GRANT` | Pass 2 Mode A (`POD_MESH_ANCHOR_GRANTS=true, POD_MESH_INTENT_MS=0`, `2233–2293`): lowest-slot `claim_winner`, monotonic `bundle_epochs`, anchor grant majority promotion | `ReconcilePass2Claim(n)` and `ReconcilePass2VotePromote(n)` with ghost history `grantLog` and `stalePromoDetected` |
| Deterministic placement & bundles | `HostState.__lt__` exact fractional headroom (`199–212`), `build_pod_bundles` (`1323–1376`), Pass 1/Pass 2 capacity & `Conflicts` (`2112–2232`) | `HostBetter`/`BestHost` in `PodMeshCommon.tla`; sequential `Pass2Fold` in `PodMeshPlacement.tla` |
| New-pod quorum gate (v0.3.8) | Blocks claiming bundles not in `prev_owned_bundles` until `len(known_hosts) >= min(live_hosts, len(anchors)//2 + 1)` (`2112, 2204–2213`) | `ENABLE_NEW_POD_GATE` / `FIX_NEW_POD_GATE` in `ReconcilePass2*` and `Pass2Fold` |
| Quorum lease, self-fencing & hold-down timers | `POD_MESH_LEASE_MS` (12 s), `POD_MESH_FENCE_STOP_MS` (5 s), `VOLUNTARY_HANDOVER_HOLD_MS` (1 s), `POD_MESH_TAKEOVER_HOLD_MS` (24 s / 32 s), `gr_stalepath_sec` (20 s) (`55–56, 70, 1003–1008, 2014–2080, 2163–2193, 2778–2781, 4693–4792, 4892–4897`) | Bounded saturating relative timers (`leaseElapsed`, `fenceTimer`, `holdElapsed`, `staleTimer`) advanced by `Tick` with `UrgentFenceDue` overrun deduction and synchronous `localPhase[n] # PH_FENCING` guard. GCD-scaled ticks (`VOL_HOLD=1, FENCE_TIME=1, LEASE_TIME=2, GR_STALE_TIME=3, TAKEOVER_HOLD=4`) preserve `LEASE + FENCE (3) < TAKEOVER_HOLD (4) < GR_STALE + LEASE + FENCE (6)` (`17s < 24s < 37s`) |
| Lazy pods, eviction & `auto-unevict` | `POD_MESH_STARTUP=sleep` (`3624–3730`), `waking/` local phase (v0.3.8), `cmd_evict` stop-before-runtime-mask + `mesh-pre-withdraw` (v0.3.9, `3464–3466, 3743–3809`), 2-step `auto-unevict` (`2094–2104, 2147–2161, 4867–4882`), `pod-runtime` hooks (`pod-runtime:1396–1399, 2602–2619, 3729–3731`) | `localPhase \in AllPhases`, `LazyPodWake`, `LazyPodIdleSleep`, `EvictPod(n, sticky)`, `PodStartComplete`, `PodBecomeReady`, `PodStopComplete`, `DrainNode`/`UndrainNode`/`UndrainAfterHandover` |

---

## 2. How to Run Verification

### Prerequisites

- **Java**: OpenJDK 21+ (verified on OpenJDK `21.0.13.0.3`, 64-bit Server VM)
- **`tla2tools.jar`**: expected at `~/.local/share/tla/tla2tools.jar` (or override via `TLA2TOOLS_JAR`; verified with `tlaplus/tlaplus` `v1.8.0`, TLC2 `2026.12.16.022133` rev `7c00e6c`, SANY2 `2.2`)
- **`CommunityModules-deps.jar`** *(optional)*: auto-loaded if present at `~/.local/share/tla/CommunityModules-deps.jar` (not required by these specs, which extend only standard `Integers` and `FiniteSets`)

### Running the Passing Suite

```bash
cd systemd-pod/tla

# Run SANY on all *.tla modules and TLC on all 5 passing MC_*.cfg configs
./run-tlc.sh --all

# Syntax/semantic check only (SANY)
./run-tlc.sh --all --sany-only

# Run individual passing configurations (with optional TLC flags after --)
./run-tlc.sh PodMeshProtocol.tla  MC_CoreElection_v039_Safety.cfg -- -coverage 1
./run-tlc.sh PodMeshProtocol.tla  MC_CoreElection.cfg             -- -coverage 1
./run-tlc.sh PodMeshProtocol.tla  MC_TimingFencing.cfg            -- -coverage 1
./run-tlc.sh PodMeshProtocol.tla  MC_HandoverLazy.cfg             -- -coverage 1
./run-tlc.sh PodMeshPlacement.tla MC_Placement.cfg                -- -coverage 1
```

Useful `run-tlc.sh` flags and environment variables:
- `--workers <N|auto>` (`TLC_WORKERS`, default `auto`)
- `--heap <size>` / `--heap-min <size>` (`TLC_HEAP_MAX` default `6g`, `TLC_HEAP_MIN` default `512m`)
- `--no-deadlock` / `--deadlock` (`TLC_DEADLOCK`)
- `--keep-states [dir]` (by default, TLC uses a temporary metadir removed on exit so `states/` never dirties git)
- `--generate-te` (opt-in to `*_TTrace_*` files on counterexample; disabled by default)

### Reproducing `v0.3.9` Bug Counterexamples (`bugs/*.cfg`)

Each configuration in `bugs/` sets the relevant `FIX_*` toggle(s) to `FALSE` (faithful `v0.3.9`) and is **expected to exit non-zero** (`12` for invariant violation, `13` for liveness/temporal violation) with a minimal counterexample trace:

```bash
cd systemd-pod/tla

./run-tlc.sh PodMeshProtocol.tla  bugs/Bug1_SplitGrantDeadlock.cfg
./run-tlc.sh PodMeshProtocol.tla  bugs/Bug2_StaleGrantFailover.cfg
./run-tlc.sh PodMeshProtocol.tla  bugs/Bug3_StaleGrantFalseReclaim.cfg
./run-tlc.sh PodMeshPlacement.tla bugs/Bug4_NewPodQuorumGate.cfg
./run-tlc.sh PodMeshProtocol.tla  bugs/Bug5_GrStaleSplitBrain.cfg
./run-tlc.sh PodMeshProtocol.tla  bugs/Bug6_PrePropPartitionSplitBrain.cfg
./run-tlc.sh PodMeshProtocol.tla  bugs/Bug7_DrainWakingOrphan.cfg
```

### `FIX_*` Toggle Reference

Setting any `FIX_*` constant to `FALSE` executes the exact `v0.3.9` code path; setting it to `TRUE` enables the corresponding candidate protocol fix:

| Toggle | Default in `v0.3.9` | Protocol Fix Modeled |
| --- | --- | --- |
| `FIX_SPLIT_GRANT` | `FALSE` | Losing claimants with `self != claim_winner` withdraw `CLAIM_INTENT` (fixing the shadowed `elif` at `pod-mesh-ctl:2266`), and anchors safely advance `epoch += 1` (`SafeSplitAdvance`) when no other live/active slot can reach majority in the current epoch (`Bug1`). |
| `FIX_STALE_GRANT` | `FALSE` | Anchors `ungrant` and increment `bundle_epochs` once Pass 1 observes an active owner, and **every** promoting host (anchor or spoke) advances its own `bundleEpoch` on promotion, preventing stale grants from blocking failover (`Bug2`) or causing stale-epoch re-claim (`Bug3`). |
| `FIX_GRANT_HOLDDOWN` | `FALSE` | Anchors treat a vanished `CLAIM_GRANT` grantee as `EffPrevOwner` and enforce full `TAKEOVER_HOLD` before ungranting and bumping epoch (`holdExpUngrant`), preventing pre-propagation split-brain (`Bug6`). |
| `FIX_NEW_POD_GATE` | `FALSE` | Bypasses the broken `len(known_hosts) < quorum_needed` host-count gate once post-EOR `RawQuorum(n)` holds, restoring 2-host failover and 1-host pod scheduling (`Bug4`). |
| `FIX_DRAIN_WAKING_WITHDRAW` | `FALSE` | Pass 1 also emits `withdraw` for `WAKING` / `STARTING` / unstarted `OWNED_RUNNING` pods when vetoed, drained, or cluster-stopped, while preserving `OWNED_RUNNING` during graceful `PH_RUNNING`/`PH_READY` stops (`Bug7`). |

---

## 3. Passing TLC Verification Results

All 5 configurations in `tla/MC_*.cfg` were independently audited against `pod-mesh-ctl` `v0.3.9` (`31e2441`) and verified exhaustively with SANY + TLC (`-coverage 1`), achieving **0 errors** and **zero dead actions** across every profile:

| Configuration | Module & Spec | Scenario / Key Constants & Toggles | Properties Checked (Safety & Liveness) | States Generated | Distinct States | Depth | Action Coverage (`-coverage 1`) |
| --- | --- | --- | --- | ---: | ---: | ---: | --- |
| [`MC_CoreElection_v039_Safety.cfg`](MC_CoreElection_v039_Safety.cfg) | `PodMeshProtocol.tla` (`Spec_ElectionNoFaults`) | `Nodes={1,2,3,4}`, `Anchors={1,2,3}`, `UniformCap`, `ASYNC_ELIGIBLE_BOOT=TRUE`, `MAX_EPOCH=3`, **faithful `v0.3.9` (all `FIX_* = FALSE`)** | **Safety**: `TypeOK`, `AtMostOneRunningOwner`, `AtMostOneExclusiveOwner`, `SingleGrantPerAnchorPerEpoch`, `AtMostOneMajorityPerEpoch` | 240,308 | 36,982 | 17 | 6/6 actions + `Init` (0 dead) |
| [`MC_CoreElection.cfg`](MC_CoreElection.cfg) | `PodMeshProtocol.tla` (`Spec_CoreElection`) | `Nodes={1,2,3,4}`, `Anchors={1,2,3}`, `SpokeHeavyMem`, `MAX_CRASHES=1`, `LEASE=FENCE=VOL=TAKEOVER=1`, `MAX_EPOCH=3`, all `FIX_* = TRUE` | **Safety**: above + `FreshEpochPerOwnership`<br>**Liveness**: `EventuallyOwned` | 124,706 | 17,602 | 30 | 9/9 actions + `Init` (0 dead) |
| [`MC_TimingFencing.cfg`](MC_TimingFencing.cfg) | `PodMeshProtocol.tla` (`Spec_TimingFencing`) | `Nodes=Anchors={1,2,3}`, `PodStartup="active"`, `LEASE=2`, `FENCE=1`, `VOL=1`, `TAKEOVER=4`, `GR_STALE=0`, `MAX_EPOCH=3`, `MAX_PARTITIONS=1`, `ASYMMETRIC_PARTITION=FALSE`, all `FIX_* = TRUE` | **Safety**: `TypeOK`, `AtMostOneRunningOwner`, `AtMostOneExclusiveOwner`, `SingleGrantPerAnchorPerEpoch`, `AtMostOneMajorityPerEpoch`, `NoRunningWithoutQuorumAfterLease`<br>**Liveness**: `EventuallyOwned`, `EventuallyFencesOnQuorumLoss` | 31,886 | 6,555 | 32 | 12/12 actions + `Init` (0 dead) |
| [`MC_HandoverLazy.cfg`](MC_HandoverLazy.cfg) | `PodMeshProtocol.tla` (`Spec_HandoverLazy`) | `Nodes=Anchors={1,2,3}`, `PodStartup="sleep"`, `LEASE=2`, `FENCE=1`, `VOL=1`, `TAKEOVER=2`, `GR_STALE=0`, `MAX_EPOCH=3`, `MAX_EVICTS=1`, `MAX_DRAINS=1`, `MAX_WAKES=1`, all `FIX_* = TRUE` | **Safety**: `TypeOK`, `AtMostOneRunningOwner`, `AtMostOneExclusiveOwner`, `SingleGrantPerAnchorPerEpoch`, `AtMostOneMajorityPerEpoch`, `NoOrphanedOwnedRunning`, `FreshEpochPerOwnership`, `DrainedHostAcquiresNoNewPods`<br>**Liveness**: `EventuallyOwned`, `LazyPodWakeConverges`, `AutoUnevictConverges` | 67,494 | 13,023 | 40 | 14/14 actions + `Init` (0 dead) |
| [`MC_Placement.cfg`](MC_Placement.cfg) | `PodMeshPlacement.tla` (`Spec_Placement`) | `Nodes={1,2,3,4}`, `Anchors={1,2,3}`, `NumPods=3`, capacities `(3,4),(4,4),(2,4),(3,2)`, `Conflicts` (`1↔2`), partial `InstalledOn` (`{1,2}` for Pod 3), `MAX_EPOCH=3`, `MAX_CRASHES=1`, `MAX_DRAINS=1`, all `FIX_* = TRUE` | **Safety**: `TypeOK`, `AtMostOneOwnerPerPod`, `CapacityRespected`, `AntiAffinityRespected`, `EligibilityRespected`, `AtMostOneMajorityPerEpoch`, `DrainedHostAcquiresNoNewPods`<br>**Liveness**: `EventuallyAllSchedulableOwned` | 23,114 | 3,723 | 39 | 5/5 actions + `Init` (0 dead; `HostBetter` headroom + `remMem` + `remCpu` all hit) |

**Key takeaway from `MC_CoreElection_v039_Safety.cfg` vs `MC_CoreElection.cfg`:** Under pure asynchronous BGP without partitions (`MAX_PARTITIONS = 0`), unmodified `v0.3.9` (`FIX_* = FALSE`) **unconditionally preserves** single-owner exclusivity (`AtMostOneRunningOwner`, `AtMostOneExclusiveOwner`) and anchor quorum intersection (`AtMostOneMajorityPerEpoch`) across all 36,982 distinct states — even though its liveness fails via `Bug1` and `Bug2`. Safety breaks only under partitions (`Bug5`, `Bug6`), stale re-claim (`Bug3`), or waking-phase drain (`Bug7`).

---

## 4. Confirmed `v0.3.9` Protocol Bugs Reproduced by TLC

Every counterexample below was independently executed in TLC and traced step-by-step against `host/usr/lib/systemd/pod-mesh-ctl` (`31e2441`) to confirm it is a genuine protocol defect (not a modeling artifact), and its mitigation was verified with the corresponding `FIX_*` toggle enabled without weakening any invariant or temporal property:

| Bug | Config (`bugs/`) | Violated Property (Class) | Minimal Trace | Root Cause (`pod-mesh-ctl` v0.3.9) | Verified Mitigation (`FIX_*` / Timing) |
| --- | --- | --- | --- | --- | --- |
| **Bug #1**: Split-Grant Permanent Election Deadlock | [`Bug1_SplitGrantDeadlock.cfg`](bugs/Bug1_SplitGrantDeadlock.cfg) | `EventuallyOwned` (Liveness, exit 13) | **8 states** (7 steps + Stuttering; 4,067 gen / 917 distinct / depth 9) | Before BGP converges, Anchors 1, 2, 3 self-claim and self-grant `(1,1)`, `(2,1)`, `(3,1)` (`:2287–2293`). After convergence, `if self_v6 in valid_claimants and self_v6 in slot_of:` (`:2249`) shadows `elif claim_winner != self_v6: _cancel_claim(b)` (`:2266`), so losing valid claimants 2 & 3 never withdraw `CLAIM_INTENT`. Anchors hit `existing[1] < epoch` (`1 < 1 = False`, `:2245`) and never change votes; Pass 2 `else:` (`epoch += 1`, `:2274`) never runs → permanent deadlock with zero faults. | `FIX_SPLIT_GRANT = TRUE` → **PASSED exhaustively** (91,046 gen / 19,363 distinct / depth 24) |
| **Bug #2**: Stale-Grant Failover Deadlock | [`Bug2_StaleGrantFailover.cfg`](bugs/Bug2_StaleGrantFailover.cfg) | `EventuallyOwned` (Liveness, exit 13) | **14 states** (13 steps + Stuttering; 17,789 gen / 4,197 distinct / depth 14) | Anchors never `ungrant` in Pass 1 (`:2122–2162`) and skip Pass 2 (`:2198`), retaining stale `CLAIM_GRANT(1, 1)` after Node 1 promotes. After Node 1 crashes, Spoke 4 (`mem=3 > anchors 2,3 mem=2`) emits `CLAIM_INTENT`. Anchors 2 & 3 see non-empty `valid_claimants = {4}`, skip Pass 2 `else:` (`:2270–2276`), hit `existing[1] < epoch` (`1 < 1 = False`, `:2245`), and refuse to grant Spoke 4 forever. | `FIX_STALE_GRANT = TRUE` + `FIX_GRANT_HOLDDOWN = TRUE` → **PASSED exhaustively** (124,706 gen / 17,602 distinct / depth 30) |
| **Bug #3**: Stale-Grant False Promotion on Re-Claim | [`Bug3_StaleGrantFalseReclaim.cfg`](bugs/Bug3_StaleGrantFalseReclaim.cfg) | `FreshEpochPerOwnership` (Safety, exit 12) | **21 states** (63,651 gen / 13,093 distinct / depth 21) | Because anchors retain `CLAIM_GRANT(4, 1)` after Spoke 4 (`SpokeFirstMem`) reaches `READY` (`:2122–2162`), if Spoke 4 drains, stops, completes `VOL_HOLD=1`, undrains, and re-claims before a majority of anchors run Pass 2 `else:` (`:2270–2276`), Spoke 4 immediately matches 2/3 stale epoch-1 grants (`:2251–2256`) and promotes without fresh anchor consensus. | `FIX_STALE_GRANT = TRUE` (anchors ungrant + every promoting host—anchor or spoke—bumps `bundleEpoch`) → **0 violations** (exact `Bug3` BFS depth 24: 1,199,350 gen / 217,671 distinct + 10,000 sim traces / 1,042,036 states to depth 60; exhaustive in `MC_CoreElection.cfg` & `MC_HandoverLazy.cfg`) |
| **Bug #4**: New-Pod Quorum Gate Breaks 2-Host Failover | [`Bug4_NewPodQuorumGate.cfg`](bugs/Bug4_NewPodQuorumGate.cfg) | `EventuallyAllSchedulableOwned` (Liveness, exit 13) | **19 states** (18 steps + Stuttering; 970 gen / 251 distinct / depth 20) | On 3 anchors with a 2-host pod (`InstalledOn={1,2}`), after Node 1 crashes, Reconcile 1 on Node 2 bypasses the gate via `prev_owned_bundles` (`:2112`) and emits `CLAIM_INTENT` while popping `observed_owners` (`:2191`). On Reconcile 2 (awaiting anchor grant), `prev_owned_bundles` is empty and `known_hosts = \|{2}\| = 1 < quorum_needed = min(2, 2) = 2` (`:2204–2213`) → `_cancel_claim` (`:2212`) aborts failover permanently. (Also blocks 1-host pods on cold start.) | `FIX_NEW_POD_GATE = TRUE` (bypass host-count gate once post-EOR `RawQuorum` holds) → **PASSED exhaustively** (961 gen / 235 distinct / depth 22) |
| **Bug #5**: GR Stale-Path + Quorum Lease Split-Brain | [`Bug5_GrStaleSplitBrain.cfg`](bugs/Bug5_GrStaleSplitBrain.cfg) | `AtMostOneRunningOwner` (**Safety — Split-Brain**, exit 12) | **19 states** (115,074 gen / 23,728 distinct / depth 19) | Under `POD_MESH_UNDERLAY_CHECK=none` or a SAFI 133-only partition (`:1003, 1956–1957, 2017–2032, 2163–2193, 2778–2781, 4892–4897`), FRR GR retains stale anchor `HOST_CAPACITY` for `gr_stalepath_sec = 20s`, refreshing the isolated owner's lease (`leaseElapsed = 0`): `20s + 12s + 5s = 37s > 24s` (2L) / `32s` (3L) (scaled `3 + 2 + 1 = 6 > 4`). Majority completes `TAKEOVER_HOLD` and starts Node 2 while Node 1 is still inside its lease. | **All PASSED exhaustively**:<br>• `GR_STALE_TIME = 0` (disable GR stale-path on SAFI 133, `ASYMMETRIC_PARTITION=TRUE`): 150,107 gen / 20,976 distinct / depth 34<br>• `TAKEOVER_HOLD = 7` (`> GR + LEASE + FENCE`): 375,027 gen / 58,743 distinct / depth 37<br>• Symmetric underlay drop (`MC_TimingFencing.cfg`): 31,886 gen / 6,555 distinct / depth 32 |
| **Bug #6**: Pre-Propagation Partition Split-Brain *(newly discovered via TLA+)* | [`Bug6_PrePropPartitionSplitBrain.cfg`](bugs/Bug6_PrePropPartitionSplitBrain.cfg) | `AtMostOneRunningOwner` (**Safety — Split-Brain**, exit 12) | **12 states** (2,267 gen / 704 distinct / depth 12; pure all-`FALSE` v0.3.9: 13 states, 8,399 gen / 1,977 distinct) | Even under **symmetric** SAFI 1 underlay drop (`GR_STALE_TIME = 0`): Node 1 collects 2/3 `CLAIM_GRANT(1, 1)`, promotes to `OWNED_RUNNING`, and starts the container (`:2249–2265`). Before `OWNED_RUNNING` propagates to `{2, 3}`, symmetric `StartPartition(1)` isolates `{1}` (`:1956–1957`). Because voting never populates `observed_owners` (`:2164`), Anchor 2 skips `TAKEOVER_HOLD` (0 ms!), immediately ungrants `(1, 1)`, bumps `epoch = 2`, and elects Node 2 (`:2270–2293`) while Node 1 is still at `leaseElapsed = 0` inside its 12 s lease (`:2020–2032`). | `FIX_GRANT_HOLDDOWN = TRUE` (anchors enforce full `TAKEOVER_HOLD` when a granted slot vanishes) → **PASSED exhaustively** (31,886 gen / 6,555 distinct / depth 32) |
| **Bug #7**: Orphaned `OWNED_RUNNING` on `drain-node` While `WAKING` | [`Bug7_DrainWakingOrphan.cfg`](bugs/Bug7_DrainWakingOrphan.cfg) | `NoOrphanedOwnedRunning` (Safety, exit 12) | **15 states** (966 gen / 252 distinct / depth 15; also confirmed in pure all-`FALSE` v0.3.9) | Lazy pod wakes via `NFLOG` (`paused/<p>` → `waking/<p>`, advertises `OWNED_RUNNING`, `:3668–3709`). `DrainNode(1)` runs before container start completes (`:3731–3732`). Unlike Step 0 quorum loss (`:2058`), Pass 1 (`:2140–2146`) only emits `withdraw` for `paused`—omitting `waking` and unstarted `OWNED_RUNNING`—while Pass 3 (`:2359–2367`) stops `mesh-elect@<p>.target`, cancelling the start job so `ExecStopPost` never runs (`:4885–4890`), leaving `OWNED_RUNNING` orphaned in BGP. | `FIX_DRAIN_WAKING_WITHDRAW = TRUE` (Pass 1 withdraws `OWNED_RUNNING` when `localPhase \in {PH_WAKING, PH_STARTING, PH_STOPPED}`) → **PASSED exhaustively** (67,494 gen / 13,023 distinct / depth 40 in `MC_HandoverLazy.cfg`; pre-trim `Bug7` config: 1,293,548 gen / 187,416 distinct / depth 37) |

---

## 5. Modeling Scope, Additional Findings & Doc-vs-Code Discrepancies

### Numbering Note & Additional `v0.3.9` Edge Cases Outside Current TLC Configs

Note that [`PROTOCOL_MODEL.md`](PROTOCOL_MODEL.md) §4 numbers the `parse_frr_vtysh_stream` key collision as Bug #6, whereas `tla/bugs/Bug6_PrePropPartitionSplitBrain.cfg` is the **newly discovered** pre-propagation symmetric-partition split-brain (`FIX_GRANT_HOLDDOWN`). Two additional `v0.3.9` defects confirmed in `pod-mesh-ctl` during the audit remain outside the current TLC configs:

- **`parse_frr_vtysh_stream` key collision (`PROTOCOL_MODEL.md` §4 Bug #6; `pod-mesh-ctl:1939, 1965–1973` vs `2444–2448`)**: **Not modeled.** FlowSpec JSON deduplication keys by `(dst, src, svc, state)`, overwriting earlier entries in JSON order. When an anchor transitions `CLAIM_GRANT(slot1, ep1)` → `CLAIM_GRANT(slot2, ep2)` and both NLRIs briefly coexist in FRR's RIB, the parser can drop the higher-epoch grant before `_index_safi_rib:2447`'s `prev_g[1] <= r.cpu_pct` guard runs. *(The TLA+ model stores a single latest `<<slot, epoch>>` per anchor in `advGrant`/`ribGrant`.)*
- **Lazy pod `auto-unevict` ping-pong (`PROTOCOL_MODEL.md` §4 Bug #8; `pod-mesh-ctl:2154–2156`)**: **Trigger modeled, unbounded ping-pong out of scope.** `PodMeshProtocol.tla` faithfully models `h \in ReadySrcs(n) \/ h \in PausedSrcs(n)` for `auto-unevict`, but `MC_HandoverLazy.cfg` bounds `MAX_EVICTS = 1` / `MAX_WAKES = 1` with no recurring health-failure fault action. In production, a broken lazy pod that fails on wake on Host A hands over to Host B in `OWNED_PAUSED` (without starting), immediately auto-unevicting Host A and bouncing back and forth on subsequent wakes.

### Deliberate Modeling Abstractions

- **BGP RIB synchronization granularity**: `BgpSyncObserver(o)` updates observer `o`'s RIB view atomically across all reachable underlay-valid peers (matching `cmd_bmp`'s point-in-time `bgpd.vty` snapshot; `ASYNC_ELIGIBLE_BOOT=TRUE` reintroduces boot-time anchor split-vote races) rather than per-peer/per-NLRI reordering. In `PodMeshPlacement.tla`, `Spec_Placement` (`MC_Placement.cfg`) uses round-based `BgpSyncAll` on initial boot followed by async `ReconcilePlacement`/`BgpSyncAll` interleavings after `DrainNode`/`HostCrash`, whereas `Spec_GateFailover` (`Bug4`) uses full per-observer `BgpSyncObserver(o)`.
- **Single-bundle vs multi-pod split**: `PodMeshProtocol.tla` models a single bundle with full timing, fencing, partitions, lazy pods, and eviction; `PodMeshPlacement.tla` models 3 weighted bundles with pre-aggregated `BindsTo` requirements (`PodMem`, `PodCpu`, `PodConflicts`, `InstalledOn`) and exact capacity/anti-affinity accounting. (`W_OWNED_PAUSE`, `W_READY`, and `W_VETOED` are wired into `PodMeshPlacement.tla`'s `OwnedSrcs`/`VetoSrcs`/`p1Vetoed` for parity while active pods + drain/crash are exercised there and lazy/eviction lifecycles are verified in `MC_HandoverLazy.cfg`.)
- **Tractable steady-state fault/trigger bounds**: In `MC_HandoverLazy.cfg`, steady-state triggers (`LazyPodWake`, `LazyPodIdleSleep`, `EvictPod`, `DrainNode`, `UndrainAfterHandover`) require `ClusterQuiescent` and `EvictPod`/`DrainNode` are mutually exclusive per trace (all subsequent BGP sync, hold-down, election, stop-before-mask, and auto-unevict steps remain fully asynchronous; early mid-handover `UndrainNode` is tested in `Spec_DrainReclaim` / `Bug3`). In `MC_TimingFencing.cfg`, `StartPartition` fires on both pre-propagation (`PH_STARTING`) and converged (`PH_READY`) owners, and `HealPartition` is outside `WF_vars` (so both permanent and healed partitions are checked).
- **Guards-only / unmodeled features**: `W_STOPPED` (`stop-cluster`) is modeled in all reconciler/wake/sleep guards (`IsClusterStopped`), with no `StopClusterPod` injection action. Local `NOTIFY_SOCK` datagram drops, hop-by-hop 3-level spillover route-maps, legacy timer mode (`POD_MESH_INTENT_MS > 0`), and zero-barrier mode (`POD_MESH_ANCHOR_GRANTS=false`) are documented in `PROTOCOL_MODEL.md` but omitted from the TLC configs (which target the `v0.3.9` default `POD_MESH_ANCHOR_GRANTS=true, POD_MESH_INTENT_MS=0`).

### Documentation-vs-Code Discrepancies Audited (`v0.3.9`)

The formal model follows `pod-mesh-ctl` (`31e2441`) rather than stale prose in `docs/clustering*.md`:

1. **Voluntary handover hold**: `docs/clustering-protocol.md:193` claims `0 ms` handover on `VETOED`; `v0.3.8`/`v0.3.9` enforces `VOLUNTARY_HANDOVER_HOLD_MS = 1_000` (`pod-mesh-ctl:55, 2166–2193`). Only cluster-wide `STOPPED` (or test-only `fenced_hosts`) bypasses hold-down.
2. **2-level BGP route-maps**: `docs/clustering-protocol.md:48–49` describes `mesh-hubs`/`mesh-spokes` with `AS_PATH` regexes; `v0.3.9` uses uniform `mesh-lateral`/`mesh-up`/`mesh-down` peer groups with RFC 8092 large communities in both 2-level and 3-level modes (`2632–2847`).
3. **BMP consumer**: `docs/clustering-protocol.md:79, 106` describes `BmpRibCache` and 30 s anti-entropy with `vtysh` fallback; `v0.3.9` has no `BmpRibCache` or `vtysh` fallback, querying `bgpd.vty` directly with a 3 s (`lease_ms // 4`) periodic wakeup (`1858–1906, 4794–5041`).
4. **Lazy pod wake routes**: `docs/clustering.md:170` claims `blackhole` routes in `table 196`; `v0.3.7`+ routes `POD_MESH_WAKE_VIPS` to dummy device `pod-wake0` (enabling same-host `raw OUTPUT` wake), with `blackhole` as fallback only (`3110–3186, 3260`).
5. **Undocumented `v0.3.8` features**: Both `auto-unevict` (with `--sticky` opt-out, `2147–2161, 3766–3775`) and the new-pod quorum gate (`2204–2213`, which conflicts with `docs/clustering.md:146`'s claim that 1-host eligible pods work) exist in `v0.3.9` code but are absent from `docs/clustering*.md`.
