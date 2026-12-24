# `systemd-pod` v0.5.0 Anchorless Deterministic Protocol — TLA+ Specification

Formal specification and exhaustive TLC verification suite for the `v0.5.0` anchorless deterministic clustering protocol:

- [`PodMeshV05Core.tla`](PodMeshV05Core.tla) (`1,613` lines): single-pod socket-activated lifecycle, facts-only SAFI 133 signaling, pure local silent `SETTLE_TICKS`, unconditional `WatchdogSec` / `mesh-bmp` local fencing, `NeedsHoldOnLoss` uniform hold-down, core route reflection versus lateral split, and epochless veto kinds (`HEALTH`, `VOLUNTARY`, `STICKY`).
- [`PodMeshV05MultiPod.tla`](PodMeshV05MultiPod.tla) (`1,119` lines): priority-ordered sequential multi-pod placement, symmetric `Conflicts=` anti-affinity, RAM/CPU capacity headroom, non-trivial `InstalledOn` eligibility, no-pre-emption on rejoin and capacity jitter, and dynamic host join auto-levelling.

Both specifications are self-contained (`EXTENDS Integers, FiniteSets` only) and embed the `HostBetter` / `BestHost` fractional-headroom comparator from [`../PodMeshCommon.tla`](../PodMeshCommon.tla).

---

## 1. Protocol Design

Every host publishes factual local metadata over BGP and independently computes identical placement decisions through a pure local deterministic solver:

1. **Facts-only SAFI 133 fabric with core route reflection (`USE_CORE_RR`)**:
   - Compute hosts peer with dual core switches (`cr-00`/`cr-01`) reflecting SAFI 133 (`HOST_CAPACITY` / drained flag and factual pod states `{NONE, OWNED_PAUSED, WAKING, OWNED_RUNNING, READY, VETOED}`) with BGP Graceful Restart disabled.
   - Simple majority quorum (`2 * |visible| > |Hosts|`) with flat host membership and zero anchors, zero ballot epochs, zero `CLAIM_GRANT` / `W_CLAIMING` wire states, and zero boot cooldowns.
   - Core route reflection eliminates non-transitive lateral splits structurally (`Neg_V05_NonTransitiveSplitWithoutRR.cfg`). Direct peer (`ALLOW_LATERAL_SPLIT`) support remains modeled for adversarial boundary testing.
2. **Pure local silent settle (`SETTLE_TICKS > 2 * PROP_DELAY`)**:
   - When deterministic `place()` continuously selects `self`, a host advances a purely local `settleTimer` with zero BGP churn. Any observed fact change where `place()` no longer selects `self` resets `settleTimer := 0` synchronously (`SilentSettleContinuity`).
   - Once `settleTimer = SETTLE_TICKS`, the host promotes directly from `W_NONE` to `W_OWNED_PAUSED` (lazy) or `W_OWNED_RUNNING` (active).
   - If dual ownership ever arises out-of-spec, `DualOwnedTieBreakYield` withdraws `advPod`, `advWakeVip`, and `hasWakeRoute` immediately on the loser and fences locally (`PH_FENCING` with `FENCE_TICKS`, or `PH_STOPPED` when `PH_PAUSED`).
3. **Unconditional local fencing on `WatchdogSec` and `mesh-bmp` exit (`~bmpAlive`)**:
   - There is zero SAFI 1 `REAL_VIP` interlock in the ownership solver.
   - `WatchdogArmed` covers hung reconcilers, quorum loss while owning, and `~bmpAlive` (including `exit-code`) across **all** owned sub-states including `PH_READY`, guaranteeing local teardown within `WatchdogDeadline + FENCE_TICKS` if `mesh-bmp` does not restart first.
   - Fencing inequality:
     ```text
     DETECT_LAG + Max(LEASE_TICKS, WATCHDOG_TICKS) + FENCE_TICKS < TAKEOVER_HOLD
     ```
4. **Uniform ungraceful `TAKEOVER_HOLD` (`NeedsHoldOnLoss`)**:
   - Surviving hosts arm `TAKEOVER_HOLD` when any observed `OWNED` peer (including `W_OWNED_PAUSED` when `HOLD_ON_PAUSED = TRUE`) vanishes ungracefully, and also when any eligible `HOST_READY`, non-`W_VETOED` peer vanishes ungracefully while the pod is unowned (`~HasObservedOwner(o)`), sealing the `< PROP_DELAY` silent-promote-then-partition window with zero extra wire traffic.
5. **Socket-activated lifecycle (`IS_LAZY`) and make-before-break `WAKE_VIP`**:
   - Sleeping/waking pods maintain SAFI 1 `WAKE_VIP` (`4294967295:196:10`, `LOCAL_PREF 10`) and kernel `table 196` (`pod-wake0`/NFLOG). `WAKE_VIP` never blocks failover.
   - Wake-to-ready keeps `WAKE_VIP` and `table 196` active until `PH_READY` / `W_READY`; clean idle exit re-arms `WAKE_VIP` and `table 196` before leaving `PH_READY` for `PH_PAUSED`, with zero election or `SETTLE_TICKS`.
   - Voluntary drain/evict cancels mid-`WAKING` cleanly (`CLEAN_MIDWAKE_CANCEL = TRUE`), and stopping/fencing flushes `table 196` and `WAKE_VIP` immediately (`FencingFlushesWakeRoute`).
6. **Epochless veto kinds (`HEALTH`, `VOLUNTARY`, `STICKY`)**:
   - Wire state advertises plain `W_VETOED` with zero epochs; local `vetoKind` determines recovery semantics:

| Local `vetoKind` | Kind | Clears Automatically? | Survives Reboot? |
| --- | --- | --- | --- |
| `HEALTH` | Runtime mask (`mesh-stepdown@`) | Only when a peer reaches `W_READY` (`HealthVetoNoPingPong`) | No |
| `VOLUNTARY` | Runtime mask (voluntary roll / evict) | When any peer holds any `OwnedWireStates` sub-state | No |
| `STICKY` | Persistent `/etc` mask (`StickyEvict`) | Never (`StickyVetoNeverAutoUnevicts`) | Yes (re-advertises `W_VETOED`) |

7. **Sequential multi-pod placement (`PodMeshV05MultiPod.tla`)**:
   - Pass 1 reserves existing `OWNED` pods (across all four sub-states) and locally fencing pods with strict no-pre-emption.
   - Pass 2 folds unowned pods in priority order `1..NumPods`, immediately deducting RAM/CPU and `Conflicts=` constraints for each winner before evaluating the next pod (`PLACE_SEQUENTIAL_DEDUCT = TRUE`).

---

## 2. Reproducible Verification

Verified inside an ephemeral overlay container over `builder-amd64-v3` using OpenJDK headless, `tla2tools.jar` (`tlaplus/tlaplus` latest release), SANY, and TLC (`-workers 4 -deadlock -Xmx4g`, `CHECK_DEADLOCK TRUE`, zero state-space `CONSTRAINT`).

```bash
cd systemd-pod/tla
./run-tlc.sh --dir v05 --all
```

### 2.1 Positive Configurations (7/7 PASS — 591,233 generated / 125,847 distinct states)

| Spec | Config | Scenario | Result | States Generated | Distinct States | Depth |
| --- | --- | --- | --- | ---: | ---: | ---: |
| `PodMeshV05Core.tla` | [`MC_V05Core_ColdBootSettle.cfg`](MC_V05Core_ColdBootSettle.cfg) | Active pod, `ASYNC_BOOT=TRUE`, `PROP_DELAY=1`, `SETTLE_TICKS=3`, `DETECT_LAG=1`, `TAKEOVER_HOLD=4`, `MAX_FAULTS=1` | **PASS** (`rc=0`) | 82,340 | 16,277 | 30 |
| `PodMeshV05Core.tla` | [`MC_V05Core_FaultFencing.cfg`](MC_V05Core_FaultFencing.cfg) | Lazy pod, symmetric partitions, `ALLOW_RECONCILER_HANG=TRUE`, `ALLOW_BMP_CRASH=TRUE`, unconditional `~bmpAlive` fencing, `TAKEOVER_HOLD=3`, `MAX_FAULTS=1`, `MAX_WAKES=1` | **PASS** (`rc=0`) | 49,779 | 9,858 | 21 |
| `PodMeshV05Core.tla` | [`MC_V05Core_HealthVeto.cfg`](MC_V05Core_HealthVeto.cfg) | Lazy pod, `ALLOW_HEALTH_FAIL=TRUE`, `MAX_FAULTS=1`, `MAX_DRAINS=0`, `MAX_WAKES=2`, `HEALTH` veto clears only on peer `W_READY` | **PASS** (`rc=0`) | 100,166 | 19,550 | 27 |
| `PodMeshV05Core.tla` | [`MC_V05Core_SocketLifecycle.cfg`](MC_V05Core_SocketLifecycle.cfg) | Lazy pod, `PROP_DELAY=1`, `SETTLE_TICKS=3`, make-before-break wake and idle exit, mid-`WAKING` cancel, `MAX_DRAINS=1`, `MAX_WAKES=1` | **PASS** (`rc=0`) | 61,343 | 11,223 | 25 |
| `PodMeshV05Core.tla` | [`MC_V05Core_StickyVeto.cfg`](MC_V05Core_StickyVeto.cfg) | Lazy pod, `ALLOW_STICKY_VETO=TRUE`, `MAX_FAULTS=0`, `MAX_DRAINS=1`, `MAX_WAKES=1`, verifies `StickyVetoNeverOwned` and `StickyVetoNeverAutoUnevicts` (from `PH_STOPPED` and `OwnedPhases`) | **PASS** (`rc=0`) | 17,063 | 3,966 | 20 |
| `PodMeshV05MultiPod.tla` | [`MC_V05MultiPod_CapacityChurn.cfg`](MC_V05MultiPod_CapacityChurn.cfg) | 2 mixed pods, tight RAM/CPU, non-trivial `InstalledOn`, `START_HOST3_OFFLINE=TRUE`, `ALLOW_CAPACITY_JITTER=TRUE`, `MAX_DRAINS=1`, `MAX_JITTER=1` | **PASS** (`rc=0`) | 178,767 | 38,115 | 41 |
| `PodMeshV05MultiPod.tla` | [`MC_V05MultiPod_ConflictsSettle.cfg`](MC_V05MultiPod_ConflictsSettle.cfg) | 2 symmetric `Conflicts=` mixed pods, `ASYNC_BOOT=TRUE`, `PROP_DELAY=1`, `SETTLE_TICKS=3`, `MAX_DRAINS=1`, `MAX_CRASHES=1`, `MAX_PARTITIONS=1`, `MAX_TOTAL_FAULTS=1` | **PASS** (`rc=0`) | 101,775 | 26,858 | 44 |
| **Total (7/7)** | — | — | **7/7 PASS** | **591,233** | **125,847** | **max 44** |

### 2.2 Adversarial Negative-Boundary Proofs (9/9 Expected Failures)

| # | Config (`adversarial/`) | Boundary / Disabled Guard | Exit | Violated Invariant | States Generated | Distinct States | Depth |
| ---: | --- | --- | ---: | --- | ---: | ---: | ---: |
| 1 | [`Neg_V05_HealthUnevictOnPausedPingPong.cfg`](adversarial/Neg_V05_HealthUnevictOnPausedPingPong.cfg) | `UNSAFE_HEALTH_UNEVICT_ON_PAUSED=TRUE`, `POD_ALWAYS_UNHEALTHY=TRUE` | `12` | `HealthVetoNoPingPong` | 417 | 162 | 16 |
| 2 | [`Neg_V05_MidWakeCancelOrphanRoute.cfg`](adversarial/Neg_V05_MidWakeCancelOrphanRoute.cfg) | `CLEAN_MIDWAKE_CANCEL=FALSE` | `12` | `NoOrphanedOwnedOrWakeOnDrainedVetoed` | 186 | 112 | 8 |
| 3 | [`Neg_V05_NonTransitiveSplitWithoutRR.cfg`](adversarial/Neg_V05_NonTransitiveSplitWithoutRR.cfg) | `USE_CORE_RR=FALSE`, `ALLOW_LATERAL_SPLIT=TRUE` | `12` | `AtMostOneOwner` | 2,472 | 1,010 | 12 |
| 4 | [`Neg_V05_ShortHoldFencingSplitBrain.cfg`](adversarial/Neg_V05_ShortHoldFencingSplitBrain.cfg) | `TAKEOVER_HOLD=2` (`= DETECT_LAG + Max(LEASE, WATCHDOG) + FENCE`) | `12` | `NoTakeoverEligibleWhileFencing` | 1,386 | 574 | 10 |
| 5 | [`Neg_V05_TightSettleBoundarySplit.cfg`](adversarial/Neg_V05_TightSettleBoundarySplit.cfg) | `PROP_DELAY=1`, `SETTLE_TICKS=2` (`= 2 * PROP_DELAY`) | `12` | `AtMostOneOwner` | 1,732 | 696 | 10 |
| 6 | [`Neg_V05_WatchdogNoFenceSplitBrain.cfg`](adversarial/Neg_V05_WatchdogNoFenceSplitBrain.cfg) | `ALLOW_RECONCILER_HANG=TRUE`, `WATCHDOG_FENCE_ENABLED=FALSE` | `12` | `AtMostOneOwner` | 2,865 | 1,049 | 12 |
| 7 | [`Neg_V05_ZeroHoldPausedSplitBrain.cfg`](adversarial/Neg_V05_ZeroHoldPausedSplitBrain.cfg) | `HOLD_ON_PAUSED=FALSE` | `12` | `AtMostOneOwner` | 1,851 | 751 | 11 |
| 8 | [`Neg_V05_ZeroSettleColdBootSplit.cfg`](adversarial/Neg_V05_ZeroSettleColdBootSplit.cfg) | `PROP_DELAY=1`, `SETTLE_TICKS=0`, `ASYNC_BOOT=TRUE` | `12` | `AtMostOneOwner` | 442 | 149 | 5 |
| 9 | [`Neg_V05MultiPod_NonSequentialPlaceConflicts.cfg`](adversarial/Neg_V05MultiPod_NonSequentialPlaceConflicts.cfg) | `PLACE_SEQUENTIAL_DEDUCT=FALSE` | `12` | `ConflictsRespected` | 9 | 6 | 6 |
