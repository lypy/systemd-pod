# `systemd-pod` v0.5.0 Anchorless Deterministic Leaderless Protocol — Architecture, Wire Contract & TLA+ Suite

Architecture, facts-only BGP wire and `systemd` fencing contract, and exhaustive TLC formal verification suite for the **`v0.5.0` anchorless deterministic leaderless clustering protocol** ([`PodMeshV05Core.tla`](PodMeshV05Core.tla) for single-pod socket-activated lifecycle, dual-RIB VIP interlock, `WatchdogSec` local fencing, epoch-free veto recovery, and cold-boot silent settling; [`PodMeshV05MultiPod.tla`](PodMeshV05MultiPod.tla) for priority-ordered multi-pod placement, `Conflicts=` anti-affinity, tight RAM/CPU capacity accounting, no-pre-emption, and auto-levelling on dynamic host joins).

`v0.5.0` is built on a single guiding principle: **determinism over coordination**. Rather than running a distributed voting protocol across root anchors with monotonic ballot epochs and wire-level claim handshakes, every host publishes **100% factual local metadata** over BGP and independently computes identical placement decisions through a pure local deterministic function. Core switches (`cr-00` and `cr-01` running `lypy-switchd`) act strictly as dumb SAFI 1 and SAFI 133 route reflectors with BGP Graceful Restart disabled on cluster sessions, zero switch ASIC/TCAM FlowSpec programming, and zero L7 application awareness.

---

## 1. Architecture: Determinism Over Coordination

### 1.1 Zero Voting, Zero Epochs, Zero Anchors

In `v0.5.0`, the entire distributed consensus layer from [`v0.4.2`](../v04/README.md) — root anchor triads (`T_0`), `CLAIM_INTENT`, `CLAIM_GRANT`, wire-level `W_CLAIMING`, 31-bit ballot epochs, `RELEASED(e)`, `SPLIT_VOID(e)`, anchor boot cooldowns, persistent/ephemeral vote directories, and 3-tier spillover relay trees — is deleted outright:

| Architectural Dimension | `v0.4.2` Stateless Causal BGP | `v0.5.0` Anchorless Deterministic Protocol |
| --- | --- | --- |
| **Quorum & Topology** | Fixed 3-host root anchor triad `T_0` (2-of-3 votes) + 2/3-tier valley-free spillover relays | **Flat host membership** dual-homed to dumb core route reflectors (`cr-00`/`cr-01`); simple majority of configured hosts (`2 × |visible| > |Hosts|`) |
| **Wire Protocol** | Stateful voting & handshakes (`CLAIM_INTENT`, `CLAIM_GRANT`, `RELEASED`, `SPLIT_VOID`, 31-bit epoch) | **100% facts-only metadata**: host capacity/drain (`HOST_CAPACITY`), pod eligibility (`ELIGIBLE`), local ownership sub-states (`OWNED_PAUSED`, `WAKING`, `OWNED_RUNNING`, `READY`), and epoch-free `VETOED` |
| **Pre-Promotion Coordination** | Wire-level `CLAIM_INTENT` → 2-of-3 `CLAIM_GRANT` ballot round | **Zero wire messages**: purely local silent `settleTimer` (`SETTLE_MS > 2 × PROP_DELAY`), resetting silently to `0` on any outranking fact |
| **Epochs & State Directories** | 31-bit NLRI-packed epochs, `/run` grant/split-void/released tracking, `BOOT_COOLDOWN`, post-reboot grant adoption | **Zero epochs, zero boot cooldown, zero vote storage**; hosts reboot statelessly into empty RIBs |
| **Idle Network Overhead** | Periodic reconciler polling + epoch-scoped release GC | **Zero periodic BGP heartbeats**; BGP stays completely silent while converged |
| **Split-Brain Barrier on Daemon Failure** | Grant-backed owner lease (`2-of-3 CLAIM_GRANT`) | Simple majority quorum lease + **`systemd` `WatchdogSec=6s` local pod/route fencing** + **SAFI 1 untagged `REAL_VIP` interlock** |
| **Non-Transitive Split Defence** | Grant-backed quorum across 3 anchors | **Core switch route reflection (`cr-00`/`cr-01`)** structurally eliminates lateral host-to-host partial splits |
| **Scheduler Footprint** | `7,662` LOC (`pod-mesh-ctl`) | **~1,000–1,500 LOC** of pure local deterministic reconciliation |

### 1.2 Core Switch Route Reflection (`cr-00` / `cr-01` & `lypy-switchd`)

Every compute host peers over dual-homed links to the pair of core switches (`cr-00` and `cr-01`, running `lypy-switchd` with FRR `bgpd`). The core switches perform **only** standard BGP route reflection for two address families:

1. **AFI 1/2, SAFI 1 (Unicast Forwarding)**: host `/128` loopbacks, container-originated live pod VIPs (`REAL_VIP`), and host-originated sleeping-pod wake VIPs (`WAKE_VIP`).
2. **AFI 2, SAFI 133 (IPv6 FlowSpec Cluster Metadata)**: in-memory control-plane reflection only. SAFI 133 rules are **never** installed into switch ASIC/TCAM hardware tables or Linux kernel FIBs, and switches carry zero L7 or pod-lifecycle awareness.

```mermaid
flowchart TB
    subgraph Core["Core Route Reflectors (cr-00 / cr-01 running lypy-switchd)"]
        direction LR
        CR0["cr-00 FRR bgpd: Dumb SAFI 1 + SAFI 133 RR (no GR, 0 ASIC FlowSpec rules)"]
        CR1["cr-01 FRR bgpd: Dumb SAFI 1 + SAFI 133 RR (no GR, 0 ASIC FlowSpec rules)"]
    end

    subgraph Hosts["Dual-Homed Compute Hosts (Flat Membership, Zero Anchors)"]
        direction LR
        H1["Host 1 (pod-bgp + mesh-bmp): Facts-only + local place() + silent SETTLE_MS"]
        H2["Host 2 (pod-bgp + mesh-bmp): Facts-only + local place() + silent SETTLE_MS"]
        H3["Host 3 (pod-bgp + mesh-bmp): Facts-only + local place() + silent SETTLE_MS"]
    end

    H1 <-->|"SAFI 1 + SAFI 133 (no GR)"| CR0
    H1 <-->|"SAFI 1 + SAFI 133 (no GR)"| CR1
    H2 <-->|"SAFI 1 + SAFI 133 (no GR)"| CR0
    H2 <-->|"SAFI 1 + SAFI 133 (no GR)"| CR1
    H3 <-->|"SAFI 1 + SAFI 133 (no GR)"| CR0
    H3 <-->|"SAFI 1 + SAFI 133 (no GR)"| CR1
```

- **Why core RR is structurally required**: In a peer-to-peer host mesh without core reflection, a single broken lateral link (`Host 1 ↔ Host 2` severed while `Host 3` reaches both) leaves both `Host 1` and `Host 2` holding `2/3` quorum while blind to each other, causing deterministic split-brain (`Neg_V05_NonTransitiveSplitWithoutRR.cfg`, §7.1). Reflecting SAFI 133 through the redundant core pair (`cr-00`/`cr-01`) ensures every connected host observes a symmetric membership partition (`{h}` isolated vs `Hosts \ {h}` connected), eliminating non-transitive splits by construction.
- **BGP Graceful Restart disabled on cluster BGP**: Disabling GR on SAFI 133 and cluster host sessions guarantees a dead, hung, or partitioned host's `HOST_CAPACITY` and `OWNED_*` routes withdraw promptly on BGP hold expiry rather than lingering as stale paths.

### 1.3 The Four Core Rules & Sharp Timing Inequalities

Every safety and liveness guarantee of `v0.5.0` rests on **four deterministic rules** and **two tight timing inequalities**, both proven sharp by exhaustive TLC model checking (§6–§7):

#### Rule 1 — Pure Local Silent Settle (`SETTLE_MS > 2 × PROP_DELAY`)

- No host ever advertises a `CLAIMING` or `CLAIM_INTENT` record on the wire.
- Whenever a host's pure local placement solver `place()` continuously selects `self` — majority quorum active (`HasQuorum`), unit eligible, host undrained, unvetoed, no peer advertising any `OWNED` sub-state, no peer advertising `REAL_VIP`, uniform `TAKEOVER_HOLD` elapsed, and `Conflicts=` + RAM/CPU headroom satisfied — the host advances a **purely local, silent `settleTimer`** up to `SETTLE_MS` (modelled as `SETTLE_TICKS`).
- The instant any observed RIB fact, quorum status, drain flag, veto state, or hold-down changes such that `place()` no longer selects `self`, `settleTimer` resets immediately to `0` locally with **zero BGP announce/withdraw traffic** (`SyncSettleTimers`, `SilentSettleContinuity`).
- Only after `settleTimer` reaches `SETTLE_MS` continuously does the host promote directly on the wire from `W_NONE` to `W_OWNED_PAUSED` (for socket-activated pods) or `W_OWNED_RUNNING` (for active pods).
- **Exact sharpness proven by TLC**:

```text
SETTLE_MS > 2 × PROP_DELAY
```

With bounded propagation delay `PROP_DELAY = 1`, setting `SETTLE_TICKS = 2` (`= 2 × PROP_DELAY`) fails `AtMostOneOwner` during a late-undrain race (`Neg_V05_TightSettleBoundarySplit.cfg`: Host 1 undrains 1 tick after Host 2 begins settling; Host 2 promotes at tick 2 before `HOST_READY(1)` arrives, and Host 1 promotes at tick 3 before `OWNED(2)` arrives). Raising `SETTLE_TICKS` strictly above `2 × PROP_DELAY` (`SETTLE_TICKS = 3`) closes the race exhaustively across cold boot, late undrain, and dynamic host join (`MC_V05Core_ColdBootSettle.cfg`, `MC_V05Core_SocketLifecycle.cfg`, `MC_V05MultiPod_ConflictsSettle.cfg`, `MC_V05MultiPod_CapacityChurn.cfg`). In production over a single-hop core RR fabric (`PROP_DELAY ≤ 250 ms`), `SETTLE_MS = 1000 ms` provides generous margin above `2 × PROP_DELAY`.

#### Rule 2 — Uniform Fencing Inequality, `WatchdogSec=6s` Local Fencing & `NeedsHoldOnLoss`

Whenever an owner loses cluster visibility ungracefully, surviving peers enforce a uniform hold-down `TAKEOVER_HOLD` that strictly outlasts worst-case failure detection plus local owner teardown:

```text
# Abstract tick bound (PodMeshV05Core.tla)
DETECT_LAG + Max(LEASE_TICKS, WATCHDOG_TICKS) + FENCE_TICKS < TAKEOVER_HOLD

# Clock-skew-adjusted production bound (dMin ≤ monotonic rate ≤ dMax, base unit D)
(BGP_HOLD + TRANSIT_DELAY + RECONCILE_LAG) * dMin * dMax
  + (Max(LEASE_MS, WATCHDOG_MS) + FENCE_STOP_MS) * D * dMax
  < TAKEOVER_HOLD_MS * D * dMin
```

- **Why `Max(LEASE, WATCHDOG)` governs fencing**: A host's `mesh-bmp` reconciler can either lose quorum while running (bounded by `LEASE`, e.g. `4 s`) or freeze/hang its event loop (bounded by `systemd` `WatchdogSec=6s`). Because `sd_notify("WATCHDOG=1")` is gated on both a live event loop and active quorum when owning pods (`WatchdogArmed`), a partition followed by a reconciler hang ticks `leaseTimer` and `watchdogTimer` **in parallel** rather than sequentially, keeping total local detection within `Max(LEASE, WATCHDOG)`.
- **Why `WatchdogSec=6s` MUST trigger local pod/route fencing**: Merely killing and restarting a hung `mesh-bmp.service` leaves running containers and kernel wake routes untouched while peers wait out `TAKEOVER_HOLD` and promote a duplicate instance (`Neg_V05_WatchdogNoFenceSplitBrain.cfg`). Wiring `ExecStopPost` / `OnFailure` to locally stop mobile pods, withdraw VIPs, and flush `table 196` ensures the hung host completes fencing strictly inside `TAKEOVER_HOLD`.
- **Why `NeedsHoldOnLoss` arms `TAKEOVER_HOLD` on vanished owners AND vanished eligible peers while unowned**:
  1. If any peer whose last observed state was `W_WAKING`, `W_OWNED_RUNNING`, `W_READY`, or `W_OWNED_PAUSED` vanishes ungracefully, surviving hosts arm `TAKEOVER_HOLD` (`HOLD_ON_PAUSED = TRUE`; see §2.3).
  2. Because `v0.5.0` emits **zero `W_CLAIMING` wire messages**, a host silently settling at `settleTimer = SETTLE_TICKS` advertises `W_NONE` until the exact instant of promotion and could partition before its new `W_OWNED_*` update propagates (`< PROP_DELAY`). `NeedsHoldOnLoss` (`PodMeshV05Core.tla:357–362`) seals this window with **zero extra wire traffic** by also arming `TAKEOVER_HOLD` whenever *any* eligible `HOST_READY`, non-`W_VETOED` peer vanishes ungracefully while the pod is currently unowned (`~HasObservedOwner(o)`).
- **Exact sharpness proven by TLC**: At exact equality (`DETECT_LAG(0) + Max(LEASE(1), WATCHDOG(1)) + FENCE(1) = 2 = TAKEOVER_HOLD`), `NoTakeoverEligibleWhileFencing` fails as a surviving peer becomes eligible to promote while the isolated owner is still in `PH_FENCING` (`Neg_V05_ShortHoldFencingSplitBrain.cfg`); reducing `TAKEOVER_HOLD` to `1` escalates directly to dual-container `AtMostOneOwner` split-brain. At `TAKEOVER_HOLD = 3` (or `4` with `DETECT_LAG = 1`), fencing holds exhaustively (`MC_V05Core_FaultFencing.cfg`, `MC_V05Core_ColdBootSettle.cfg`).

#### Rule 3 — No Pre-Emption, Orthogonal Ownership & Sequential Local Multi-Pod Placement

- **Orthogonal ownership**: `place()` treats all four owned sub-states — `OWNED_PAUSED`, `WAKING`, `OWNED_RUNNING`, and `READY` — identically as `OWNED`. Local wake, readiness, and clean idle-exit transitions never re-run election or arm `SETTLE_MS`.
- **No pre-emption**: Whenever any live host holds `OWNED` (or `REAL_VIP`), ownership stays pinned there. Rejoining hosts with greater headroom (`NoPreemptionOnRejoin`) and transient static-pod capacity jitter (`NoPreemptionOnJitter`) never evict an existing owner.
- **Sequential local priority-ordered multi-pod placement**: In `PodMeshV05MultiPod.tla`, Pass 1 reserves capacity and `Conflicts=` anti-affinity for all observed `OWNED` and `REAL_VIP` pods (plus locally fencing pods). Pass 2 then folds unowned pods purely locally in strict deterministic priority order `(-weight, bundle_id)` (`1..NumPods`), using the byte-identical fractional-headroom comparator `HostBetter` / `BestHost` from [`../PodMeshCommon.tla`](../PodMeshCommon.tla):
  - For each unowned pod `p`, `Pass2Fold` excludes `Conflicts=`-forbidden hosts, `VETOED` hosts, drained hosts, uninstalled hosts (`InstalledOn[p]`), and hosts lacking `PodMem[p]` / `PodCpu[p]` headroom, selects `w = BestHost(...)`, and **immediately deducts `PodMem[p]`, `PodCpu[p]`, and `bOwner[p] = w`** before placing `p + 1` (`PLACE_SEQUENTIAL_DEDUCT = TRUE`).
  - Solving unowned pods independently against only the Pass 1 snapshot causes the highest-headroom host to silently settle and promote two conflicting pods simultaneously (`Neg_V05MultiPod_NonSequentialPlaceConflicts.cfg`, §7.1).
  - When a new host joins dynamically (`START_HOST3_OFFLINE = TRUE`), existing pods remain undisturbed while newly scheduled or voluntarily drained/evicted pods naturally land on the least-loaded host via `BestHost` (**auto-levelling without churn**).
- **Defensive safety valve**: `DualOwnedTieBreakYield` (`PodMeshV05Core.tla:497–526`, `PodMeshV05MultiPod.tla:443`) remains in the solver solely as a deterministic tie-break (lower host ID wins) if an out-of-spec fabric stall ever violates `SETTLE_MS > 2 × PROP_DELAY`.

#### Rule 4 — Dual-RIB SAFI 1 Unicast VIP Interlock

- **`REAL_VIP` always blocks failover (`REAL_VIP_INTERLOCK = TRUE`)**: A running container's inner `bgpd` announces the pod's untagged `/128` (or `/32`) unicast VIP at `LOCAL_PREF 100`. Because the container BGP session is independent of the host `mesh-bmp` daemon, `REAL_VIP` stays visible in SAFI 1 even if `mesh-bmp` crashes and drops all host SAFI 133 routes. Observing `REAL_VIP` in SAFI 1 proves a container is physically live on the fabric and unconditionally blocks every other host from settling or promoting (`Neg_V05_IgnoreRealVipSplitBrain.cfg`).
- **`WAKE_VIP` never blocks failover (`WAKE_VIP_BLOCKS_INTERLOCK = FALSE`)**: A sleeping or waking pod's host-originated wake route carries RFC 8092 Large Community `4294967295:196:10` and `LOCAL_PREF 10`. It carries no running container and MUST be ignored by the VIP interlock; treating `WAKE_VIP` as a blocker deadlocks failover permanently if a stale wake route lingers in the fabric (`Neg_V05_WakeVipBlocksFailoverDeadlock.cfg`).

---

## 2. Socket-Activation Contract (All Four Administrator Requirements)

Socket-activated (`POD_MESH_STARTUP=sleep`) pods separate **cluster ownership** (which host owns the pod and reserves its RAM/CPU and `Conflicts=` slot) from **local container execution** (whether the container is sleeping, waking, running, or passing readiness probes). `PodMeshV05Core.tla` formally verifies all four administrator requirements:

### 2.1 Requirement 1 — Make-Before-Break `WAKE_VIP` + `table 196` ↔ `REAL_VIP` Transitions

Every healthy socket-activated owner maintains unbroken dataplane reachability (`LazyOwnerNeverDark`, `PodMeshV05Core.tla:1595–1599`) in both directions, with **zero election and zero `SETTLE_MS`** on wake or clean idle exit:

```mermaid
stateDiagram-v2
    [*] --> OWNED_PAUSED: Silent SETTLE_MS elapsed (+table 196, +WAKE_VIP LP 10)
    OWNED_PAUSED --> WAKING: NFLOG wake packet (keep table 196 & WAKE_VIP)
    WAKING --> OWNED_RUNNING: Container started (keep table 196 & WAKE_VIP)
    OWNED_RUNNING --> READY: Advertise REAL_VIP LP 100 FIRST, then drop WAKE_VIP & table 196
    READY --> OWNED_PAUSED: Clean idle exit (0 ms): re-arm table 196 & WAKE_VIP FIRST, then drop REAL_VIP
```

- **Wake-to-Ready (`MakeBeforeBreakWakeToReady`, `PodMeshV05Core.tla:1649–1656`)**: `ContainerBecomeReady` (`574–593`) advertises untagged `REAL_VIP` (`LOCAL_PREF 100`) first while `WAKE_VIP` and kernel `table 196` (`pod-wake0`/NFLOG) remain active. Only after `REAL_VIP` is live does `DropWakeAfterReady` (`597–614`) withdraw `WAKE_VIP` and flush `table 196`.
- **Clean Idle Exit (`MakeBeforeBreakReadyToPaused`, `PodMeshV05Core.tla:1659–1666`)**: `BeginIdleExit` (`618–638`) installs kernel `table 196` and advertises `WAKE_VIP` first while `REAL_VIP` stays active. Only then does `FinishIdleExit` (`642–662`) withdraw `REAL_VIP`, stop the container, and transition directly to `PH_PAUSED` / `W_OWNED_PAUSED` without releasing ownership or triggering `SETTLE_MS`.
- **Crash mid-idle-exit**: If `mesh-bmp` crashes during `BeginIdleExit` (`BmpCrash`, `1262–1312`), the in-memory `idleExiting` flag resets to `FALSE`; a subsequent hitless `BmpRestart` (`1333–1365`) adopts the still-running `PH_READY` container and flushes any leftover wake route via `DropWakeAfterReady`.

### 2.2 Requirement 2 — Clean Drain, Evict & Self-Fence from All Four Sub-States

Voluntary maintenance (`DrainHost`, `VoluntaryEvict`), health stepdown (`PodHealthFail`), quorum-loss self-fencing (`StartSelfFence`), and `WatchdogSec` fencing (`WatchdogFence`) handle **every** local owned sub-state uniformly (`PAUSED`, `WAKING`, `RUNNING`, `READY`):

- **Mid-`WAKING` cancellation (`CLEAN_MIDWAKE_CANCEL = TRUE`)**: Draining or evicting a pod while it is mid-`WAKING` cancels startup, transitions through `PH_STOPPING` → `PH_STOPPED`, withdraws `W_WAKING`/`W_OWNED_*`, withdraws `WAKE_VIP`, and flushes kernel `table 196` (`NoOrphanedOwnedOrWakeOnDrainedVetoed`, `PodMeshV05Core.tla:1603–1612`). Omitting mid-`WAKING` cleanup leaves an orphaned waking pod, `WAKE_VIP`, and wake route on a drained host (`Neg_V05_MidWakeCancelOrphanRoute.cfg`).
- **Self-fence wake-route flush (`FencingFlushesWakeRoute`, `NoRunningOrWakeAfterFence`, `PodMeshV05Core.tla:1615–1630`)**: On quorum loss or `WatchdogSec` expiry, fencing immediately flushes `table 196` and withdraws `WAKE_VIP` — even from `PH_PAUSED` or `PH_WAKING` — so an isolated host can never continue attracting or queuing wake packets while peers fail the pod over.

### 2.3 Requirement 3 — Uniform Ungraceful `TAKEOVER_HOLD` Even When Last Observed `OWNED_PAUSED`

When an owner disappears ungracefully, surviving peers enforce the **exact same `TAKEOVER_HOLD`** even if their last observed SAFI 133 state for that owner was `W_OWNED_PAUSED` (`HOLD_ON_PAUSED = TRUE` in `NeedsHoldOnLoss`, `PodMeshV05Core.tla:357–362`). An owner parked in `OWNED_PAUSED` can receive an NFLOG wake packet and start its container (`OWNED_PAUSED → WAKING → OWNED_RUNNING`) immediately before partitioning, before `W_WAKING` propagates to peers. Skipping `TAKEOVER_HOLD` on `OWNED_PAUSED` causes immediate dual ownership and dual concurrent waking containers (`Neg_V05_ZeroHoldPausedSplitBrain.cfg`).

### 2.4 Requirement 4 — Epoch-Free `VETOED` Auto-Unevict (`HEALTH` vs `VOLUNTARY`)

On SAFI 133, a host that cannot currently accept a pod advertises plain `W_VETOED` with **zero epochs**. Locally, the host records `vetoKind ∈ {"NONE", "HEALTH", "VOLUNTARY"}` (`PodMeshV05Core.tla:174`, `AutoUnevict` at `968–992`) to apply the right auto-unevict trigger:

| Local `vetoKind` | Trigger | Wire Record | Auto-Unevict Condition | Why It Is Safe Without Epochs |
| --- | --- | --- | --- | --- |
| **`HEALTH`** | `mesh-stepdown@` (`PodHealthFail` from `WAKING`/`RUNNING`/`READY`) | `W_VETOED` | Peer reaches **`W_READY`** **only** (`HealthVetoOnlyClearsOnPeerReady`, `1683–1689`) | Never clears on `W_OWNED_PAUSED`; a broken lazy pod fails once per host and stops cleanly in all-`VETOED` with **zero ping-pong** (`HealthVetoNoPingPong`, `1638–1643`; `Neg_V05_HealthUnevictOnPausedPingPong.cfg`) |
| **`VOLUNTARY`** | `mesh-evict` / rolling maintenance (`VoluntaryEvict` from any owned sub-state) | `W_VETOED` | Peer holds **any `OwnedWireStates` sub-state** (including `W_OWNED_PAUSED`) | Clears without waking a sleeping pod; no-pre-emption keeps ownership pinned on the peer (`NoPreemptionOnRejoin`, `EventuallyVoluntaryUnevicts`) |

---

## 3. Facts-Only Wire & Local Runtime Contract

Deleting anchors, voting, epochs, `CLAIM_INTENT`, `CLAIM_GRANT`, `W_CLAIMING`, `RELEASED`, `SPLIT_VOID`, `BOOT_COOLDOWN`, and 3-tier spillover routing strips the scheduler down to a compact, ~`1,000–1,500` LOC implementation built around four concise tables:

### 3.1 SAFI 133 IPv6 FlowSpec Records (100% Factual, Zero Epochs)

All cluster records reuse the existing RFC 8956 IPv6 FlowSpec transport in FRR `bgpd` memory (never programmed into host kernels or switch ASICs), with **zero epoch packing** (`dstp = 0` for host records, `dstp = 1` for pod records):

| Record Kind (`svc`) | Wire State (`proto`) | `dst` | `src` | Payload (`srcp` / `pktlen`) | Factual Meaning |
| --- | --- | --- | --- | --- | --- |
| `HOST_CAPACITY` (`0`) | `READY` | `host_v6` | `host_v6` | `alloc_mem_16m` / `alloc_cpu_pct` | Host live, undrained, publishing free memory (`16 MiB` blocks) and CPU (`%`) after static pod + OS reserves |
| `HOST_CAPACITY` (`0`) | `STOPPED` | `host_v6` | `host_v6` | `0` / `0` | Host live for quorum counting, drained (`drain-node`) from acquiring mobile pods |
| `POD_RECORD` (`1`) | `ELIGIBLE` | `pod_v6` | `host_v6` | `0` / `0` | Unit installed and unmasked on `host_v6` |
| `POD_RECORD` (`1`) | `OWNED_PAUSED` | `pod_v6` | `host_v6` | `0` / `0` | Socket-activated pod owned and parked locally (`WAKE_VIP` + `table 196` active) |
| `POD_RECORD` (`1`) | `WAKING` | `pod_v6` | `host_v6` | `0` / `0` | Socket-activated pod starting after NFLOG wake (`WAKE_VIP` + `table 196` retained until `READY`) |
| `POD_RECORD` (`1`) | `OWNED_RUNNING` | `pod_v6` | `host_v6` | `0` / `0` | Active container starting/running prior to readiness probes passing |
| `POD_RECORD` (`1`) | `READY` | `pod_v6` | `host_v6` | `0` / `0` | Container passing readiness probes (`REAL_VIP` active) |
| `POD_RECORD` (`1`) | `VETOED` | `pod_v6` | `host_v6` | `0` / `0` | Host locally barred from hosting `pod_v6` (`HEALTH` or `VOLUNTARY` tracked purely locally) |
| `POD_RECORD` (`1`) | `STOPPED` | `pod_v6` | `host_v6` | `0` / `0` | Administrative cluster-wide stop (`stop-cluster`) |

*(Deleted completely from the wire in `v0.5.0`: `CLAIM_INTENT`, `W_CLAIMING`, `CLAIM_GRANT`, `RELEASED`, `SPLIT_VOID`, and 31-bit epoch fields.)*

### 3.2 SAFI 1 Unicast VIP Routes & Communities

| Route Class | Originator | Large Community | `LOCAL_PREF` | Blocks Failover (`VipInterlock`)? | Behaviour on `mesh-bmp` Crash |
| --- | --- | --- | ---: | :---: | --- |
| **Host Underlay `/128`** | Host `pod-bgp` | — | default | — | Underlay liveness cross-check for SAFI 133 peers (GR disabled on cluster BGP) |
| **`WAKE_VIP`** | Host `mesh-node@` speaker | `4294967295:196:10` | `10` | **Never** (`WAKE_VIP_BLOCKS_INTERLOCK = FALSE`) | Drops with host speaker; even if stale/leaked in fabric, never blocks failover |
| **`REAL_VIP`** | Container inner `bgpd` | *(untagged)* | `100` | **Always** (`REAL_VIP_INTERLOCK = TRUE`) | **Survives `mesh-bmp` crash** while container runs, preventing split-brain until container stops or `mesh-bmp` hitlessly restarts |

### 3.3 Local Host Runtime State (`/run`-Ephemeral, Zero Persistent Disk)

| Local State Field | Scope | Persistence | Role |
| --- | --- | --- | --- |
| `localPhase[p]` | Per pod | In-memory + live `systemd` units | `STOPPED`, `PAUSED`, `WAKING`, `RUNNING`, `READY`, `STOPPING`, `FENCING` |
| `settleTimer[p]` | Per pod | In-memory only | Pure local silent timer (`0..SETTLE_MS`), reset immediately to `0` whenever `place()` stops picking `self` |
| `holdTimer[p]` / `inHold[p]` | Per pod | In-memory only | Uniform `TAKEOVER_HOLD` armed by `NeedsHoldOnLoss` on vanished owner or vanished eligible peer while unowned |
| `leaseTimer` / `quorumActive` | Host / per pod | In-memory only | Counts down `LEASE_MS` upon losing majority quorum (`2 × |visible| <= |Hosts|`) |
| `vetoKind[p]` | Per pod | Ephemeral `/run/systemd-pod-mesh/` | Distinguishes local `"HEALTH"` (`mesh-stepdown@`, clears only on peer `READY`) vs `"VOLUNTARY"` (clears on any peer `OWNED`) |
| `hasWakeRoute[p]` | Per pod | Kernel `table 196` (`pod-wake0`) | Armed in `PAUSED`/`WAKING` and during `BeginIdleExit`; flushed on `DropWakeAfterReady`, drain, evict, and fence |
| `idleExiting[p]` | Per pod | In-memory only | Tracks two-step make-before-break `READY → PAUSED` handoff; cleared on `mesh-bmp` restart |

### 3.4 `systemd` `WatchdogSec=6s` Local Fencing Contract

To guarantee that a frozen or crashed `mesh-bmp.service` reconciler cannot leave an active container or wake route running past `TAKEOVER_HOLD`:

```ini
# /run/systemd/system/mesh-bmp.service (v0.5.0 watchdog fencing wiring)
[Unit]
OnFailure=mesh-fence-all.service

[Service]
Type=notify
NotifyAccess=main
WatchdogSec=6s
Restart=on-failure
RestartSec=1s
ExecStopPost=/usr/lib/systemd/pod-runtime mesh-fence-if-unclean
```

1. **Quorum-coupled watchdog petting**: `mesh-bmp.service` sends `sd_notify("WATCHDOG=1")` only after completing a reconciliation pass while the event loop is healthy **and** (if owning any pod) majority quorum holds. Losing quorum while owning pods stops watchdog petting so `WatchdogSec=6s` runs in parallel with `LEASE_MS` (bounding partition-then-hang by `Max(LEASE, WATCHDOG)`).
2. **Unclean exit / watchdog kill fencing**: When `systemd` kills `mesh-bmp.service` with `SIGABRT` on `WatchdogSec=6s` timeout (or if `mesh-bmp` exits without an active core-connected `REAL_VIP` container), `ExecStopPost` / `OnFailure=mesh-fence-all.service` enforces local fencing within `FENCE_STOP_MS`: stops all local `pod-mesh-*.service` containers (`SIGKILL` fallback), withdraws local `WAKE_VIP`/`OWNED_*` routes, and flushes kernel `table 196`.
3. **Hitless `mesh-bmp` restart**: A brief crash or planned restart of `mesh-bmp.service` while the host stays connected to the core switches and a `READY` container's inner `bgpd` keeps `REAL_VIP` advertised is protected by `REAL_VIP_INTERLOCK`; on restart, `mesh-bmp` inspects running `systemd` units, hitlessly re-adopts `PH_READY`, and resumes normal reconciliation with zero pod disruption.

---

## 4. Model Suite Overview & Exact Line Citations

Both TLA+ specifications under `systemd-pod/tla/v05/` are **completely self-contained** (`EXTENDS Integers, FiniteSets` only) and embed the exact `HostBetter` / `BestHost` fractional-headroom comparator copied byte-for-byte from [`../PodMeshCommon.tla`](../PodMeshCommon.tla), ensuring standalone TLC runs and `./run-tlc.sh --dir v05 --all` execute cleanly without external module path dependencies.

### 4.1 [`PodMeshV05Core.tla`](PodMeshV05Core.tla) (`1,706` lines)

Single-pod exhaustive protocol model covering the 100% facts-only dual-RIB fabric, core switch route reflection vs lateral splits, socket-activated make-before-break lifecycle, `WatchdogSec` local fencing, `mesh-bmp` crash/restart + `REAL_VIP` interlock, epoch-free `HEALTH` vs `VOLUNTARY` veto recovery, and pure local silent `SETTLE_TICKS > 2 × PROP_DELAY`.

| Component | Operators / Symbols | Verified Line Range |
| --- | --- | --- |
| **Parameters & Assumptions** | `CONSTANTS` (26 parameters / negative-boundary toggles), `ASSUME` | `81–107`, `109–136` |
| **Facts-Only Wire & Phase Domains** | `HostStates`, `PodWireStates` / `OwnedWireStates` (zero `W_CLAIMING`), `AllPhases` / `OwnedPhases` / `ActiveContainerPhases`, `VetoKinds`, `LeaseDeadline` / `WatchdogDeadline` | `142–178` |
| **Placement Comparator** | `HostBetter`, `BestHost`, `HostBetterId`, `BestEligibleHost` | `185–210` |
| **State Variables** | `physVars`, `advVars`, `ribVars`, `locVars`, `tmrVars` (`31` state variables) | `215–264` |
| **Quorum, Dual-RIB Interlock & Pure `place()`** | `PeerDirty`, `CleanDirtyAge`, `VisibleLiveHosts`, `HasQuorum`, `ConnectedToCore`, `ObservedOwners`, `RealVipObserved`, `WakeVipObserved`, `VipInterlockBlocked`, `PlaceSelectsSelfWith` / `PlaceSelectsSelf` | `269–339` |
| **Silent Settle Reset, Uniform Hold & Watchdog** | `SyncSettleTimers`, `NeedsHoldOnLoss`, `WatchdogArmed`, `CanTickSettle`, `NeedLeaseTick`, `PropOverdue`, `LeaseFenceOverdue`, `WatchdogOverdue`, `FinishFenceOverdue`, `ClusterConverged` | `343–411` |
| **Initial State & Ownership Actions** | `Init`, `RefreshQuorum`, `PromotePod`, `DualOwnedTieBreakYield`, `ReconcileOwnership` | `416–530` |
| **Socket Lifecycle (Make-Before-Break)** | `NflogWake`, `ContainerStarted`, `ContainerBecomeReady`, `DropWakeAfterReady`, `BeginIdleExit`, `FinishIdleExit`, `PodStopComplete` | `536–687` |
| **Self-Fence & `WatchdogSec` Fencing** | `StartSelfFence`, `WatchdogFence`, `FinishFence` | `693–817` |
| **Drain, Evict, Health Fail & Auto-Unevict** | `DrainHost`, `UndrainHost`, `VoluntaryEvict`, `PodHealthFail`, `AutoUnevict` | `823–992` |
| **Partitions, Crashes, Hangs & `mesh-bmp`** | `PartitionIsolate`, `PartitionLateralSplit`, `NetworkPartition`, `HealNetwork`, `HostCrash`, `HostRecover`, `ReconcilerHang`, `BmpCrash`, `OrphanStopContainer`, `BmpRestart` | `998–1365` |
| **Propagation, Time, Quiescence & Spec** | `BgpDeliver`, `Tick`, `QuiescentDone`, `Next` (`28` action disjuncts), `HostProgress`, `Fairness`, `Spec` | `1371–1529` |
| **Safety Invariants (`11`)** | `TypeOK` (`1534–1566`), `AtMostOneOwner` (`1569–1572`), `AtMostOneRunningContainer` (`1575–1578`), `SilentSettleContinuity` (`1582–1583`), `NoTakeoverEligibleWhileFencing` (`1588–1592`), `LazyOwnerNeverDark` (`1595–1599`), `NoOrphanedOwnedOrWakeOnDrainedVetoed` (`1603–1612`), `FencingFlushesWakeRoute` (`1615–1618`), `NoRunningOrWakeAfterFence` (`1621–1630`), `DrainedHostAcquiresNoNewPods` (`1633–1634`), `HealthVetoNoPingPong` (`1638–1643`) | `1534–1643` |
| **Action & Liveness Properties (`8`)** | `MakeBeforeBreakWakeToReady` (`1649–1656`), `MakeBeforeBreakReadyToPaused` (`1659–1666`), `NoPreemptionOnRejoin` (`1669–1680`), `HealthVetoOnlyClearsOnPeerReady` (`1683–1689`), `EventuallyOwned` (`1692–1693`), `EventuallyStableOwnership` (`1695–1696`), `EventuallyVoluntaryUnevicts` (`1698–1699`), `EventuallyHealthUnevictsWhenPeerStablyReady` (`1701–1704`) | `1649–1704` |

### 4.2 [`PodMeshV05MultiPod.tla`](PodMeshV05MultiPod.tla) (`1,150` lines)

Multi-pod exhaustive placement model verifying priority-ordered sequential local `place()` deduction (`PLACE_SEQUENTIAL_DEDUCT`), symmetric `Conflicts=` anti-affinity, tight RAM/CPU budgets, non-trivial `InstalledOn` eligibility, mixed active + socket-activated workloads, static-pod `CapacityJitter`, dynamic host join/auto-levelling (`START_HOST3_OFFLINE = TRUE`), and uniform ungraceful `TAKEOVER_HOLD`.

| Component | Operators / Symbols | Verified Line Range |
| --- | --- | --- |
| **Parameters, Helpers & Profiles** | `CONSTANTS` / `ASSUME` / `StopDeadline` (`61–117`), `MinInt` / `MaxInt` / `HasMajority` / `SumOver` (`122–132`), `HostBetter` / `BestHost` (`134–148`), `Prof_MixedLazy` / `Prof_Conflicts_*` / `Prof_Capacity_*` (`155–177`) | `61–177` |
| **Wire Domains & State Variables** | `HostStates`, `OwnedWireStates` / `AllPodWireStates`, `AllLocalPhases`, `VetoKinds` (`182–219`), `VARIABLES` (`224–263`) | `182–263` |
| **View & Pass 1 Reservation** | `VisibleLiveHosts`, `RawQuorum`, `OwnedPeers`, `RealVipPeers`, `AllOwnerPeers`, `Pass1Owner`, `InitRemMem`, `InitRemCpu`, `ObsMaxMem` | `270–331` |
| **Pure-Local Sequential Pass 2 `place()` Fold** | `Pass2UnownedWinner` (`341–382`, sequential RAM/CPU + `Conflicts=` deduction when `PLACE_SEQUENTIAL_DEDUCT = TRUE`), `Pass2UnownedSelect` (`384–396`), `Pass2UnownedHold` (`398–415`), `Pass2Unowned` (`417–438`), `Pass2Owned` (`440–456`, defensive tie-break + epoch-free voluntary auto-unevict), `Pass2Fold` (`458–472`) | `339–472` |
| **Initial State & Multi-Pod Actions** | `Init` (`477–524`), `AnnounceEligible` (`529–543`), `ReconcileHost` (`549–583`), `LocalSocketWake` / `LocalWakeStarted` / `LocalPodReady` / `LocalIdlePause` (`589–640`), `ReconcileStartFence` / `FinishFence` (`645–679`), `BgpSyncObserver` / `BgpSyncHostOnly` / `ClearUnreachableRib` (`685–725`), `CanHostPodNow` / `DrainNode` / `UndrainNode` / `EvictPod` (`730–807`), `CapacityJitter` / `CapacityRestore` (`812–839`), `PartitionIsolate` / `PartitionSettled` / `HealNetwork` / `HostCrash` / `HostRecover` (`844–925`), `Tick` (`930–969`), `QuiescentDone` (`975–998`), `Next` (`21` action disjuncts, `1003–1026`), `Fairness` / `Spec` (`1028–1030`) | `477–1030` |
| **Safety Invariants (`7`)** | `TypeOK` (`1035–1071`), `AtMostOneOwnerPerPod` (`1074–1077`), `AtMostOneRunningContainerPerPod` (`1080–1083`), `ConflictsRespected` (`1086–1089`), `IsSettlingOrOwned` / `NoConflictingSettlesOnSameHost` (`1093–1099`), `CapacityRespected` (`1102–1106`), `EligibilityRespected` (`1109–1112`) | `1035–1112` |
| **Action & Liveness Properties (`4`)** | `PromoteRespectsCapacity` (`1119–1125`), `NoPreemptionOnRejoin` (`1128–1134`), `NoPreemptionOnJitter` (`1137–1144`), `EventuallyBothPodsOwned` (`1147–1148`) | `1119–1148` |

### 4.3 Modelling Scope Notes

- **Zero state-space `CONSTRAINT`, strict deadlock checking**: All `6` passing configurations and all `11` adversarial configurations run with `CHECK_DEADLOCK TRUE` and **no `CONSTRAINT`**. `QuiescentDone` (`PodMeshV05Core.tla:1449–1470`, `PodMeshV05MultiPod.tla:982–998`) is enabled exclusively in healthy, converged, owned states (or all-`HEALTH`-vetoed under `POD_ALWAYS_UNHEALTHY`), guaranteeing that any stalled promotion, stuck veto, or blocked failover triggers an immediate TLC deadlock error (`EXIT=11`).
- **Bounded asynchronous propagation**: `PodMeshV05Core.tla` tracks per-pair `dirtyAge[o][s] ∈ 0..PROP_DELAY` (`238, 389–393, 1371–1420`) with per-link `BgpDeliver(o, s)`; `PodMeshV05MultiPod.tla` tracks per-observer core-RR `ribAge[o] ∈ 0..PROP_DELAY` (`244, 685–715, 938–968`), including out-of-order `HOST_CAPACITY` delivery (`BgpSyncHostOnly`) during static-pod capacity jitter.
- **Sound partial-order reduction in multi-pod wakes**: `LocalSocketWake` / `LocalWakeStarted` / `LocalPodReady` / `LocalIdlePause` (`PodMeshV05MultiPod.tla:589–640`) wait for currently reachable peers to observe the prior local phase — a guard that is trivially `TRUE` when an owner is partitioned, preserving full ungraceful mid-wake partition races while pruning redundant unfaulted echo interleavings.

---

## 5. Reproducible Verification Commands

### Prerequisites

- **Java**: OpenJDK 21+ (verified on OpenJDK `21.0.13.0.3`, 64-bit Server VM)
- **`tla2tools.jar`**: `~/.local/share/tla/tla2tools.jar` (`tlaplus/tlaplus` `v1.8.0`)
- **Runner**: [`../run-tlc.sh`](../run-tlc.sh) (supports `--dir`, `\* SPEC:` header resolution, isolated temp metadirs, `-cleanup`, and fail-fast exit codes)

### Exhaustive Passing Suite (6 Configurations: 4 Core + 2 Multi-Pod)

```bash
cd systemd-pod/tla

# Run SANY + all 6 passing configurations in tla/v05/ at once (skips adversarial/)
./run-tlc.sh --dir v05 --all

# Syntax and semantic check only (SANY)
./run-tlc.sh --dir v05 --all --sany-only

# Individual Core configurations (PodMeshV05Core.tla, 4 configs)
./run-tlc.sh --workers 2 --heap 2g v05/PodMeshV05Core.tla v05/MC_V05Core_SocketLifecycle.cfg -- -coverage 1
./run-tlc.sh --workers 2 --heap 2g v05/PodMeshV05Core.tla v05/MC_V05Core_FaultFencing.cfg    -- -coverage 1
./run-tlc.sh --workers 2 --heap 2g v05/PodMeshV05Core.tla v05/MC_V05Core_HealthVeto.cfg      -- -coverage 1
./run-tlc.sh --workers 2 --heap 2g v05/PodMeshV05Core.tla v05/MC_V05Core_ColdBootSettle.cfg  -- -coverage 1

# Individual Multi-Pod configurations (PodMeshV05MultiPod.tla, 2 configs)
./run-tlc.sh --workers 2 --heap 2g v05/PodMeshV05MultiPod.tla v05/MC_V05MultiPod_ConflictsSettle.cfg -- -coverage 1
./run-tlc.sh --workers 2 --heap 2g v05/PodMeshV05MultiPod.tla v05/MC_V05MultiPod_CapacityChurn.cfg   -- -coverage 1
```

### Adversarial Negative-Boundary Suite (11 Expected Failures: 10 Core + 1 Multi-Pod)

Every configuration in [`adversarial/`](adversarial/) disables a single invariant guard or violates a minimal timing boundary and **MUST exit non-zero (`EXIT=11` deadlock or `EXIT=12` safety violation)**, proving each protocol rule is strictly necessary and non-vacuous:

```bash
cd systemd-pod/tla

# PodMeshV05Core.tla negative-boundary proofs (10 configs)
./run-tlc.sh --workers 4 --heap 3g v05/PodMeshV05Core.tla v05/adversarial/Neg_V05_ZeroSettleColdBootSplit.cfg       # EXIT=12 (AtMostOneOwner)
./run-tlc.sh --workers 4 --heap 3g v05/PodMeshV05Core.tla v05/adversarial/Neg_V05_TightSettleBoundarySplit.cfg      # EXIT=12 (AtMostOneOwner)
./run-tlc.sh --workers 4 --heap 3g v05/PodMeshV05Core.tla v05/adversarial/Neg_V05_ZeroHoldPausedSplitBrain.cfg      # EXIT=12 (AtMostOneOwner)
./run-tlc.sh --workers 4 --heap 3g v05/PodMeshV05Core.tla v05/adversarial/Neg_V05_ShortHoldFencingSplitBrain.cfg    # EXIT=12 (NoTakeoverEligibleWhileFencing)
./run-tlc.sh --workers 4 --heap 3g v05/PodMeshV05Core.tla v05/adversarial/Neg_V05_WatchdogNoFenceSplitBrain.cfg     # EXIT=12 (AtMostOneOwner)
./run-tlc.sh --workers 4 --heap 3g v05/PodMeshV05Core.tla v05/adversarial/Neg_V05_IgnoreRealVipSplitBrain.cfg       # EXIT=12 (AtMostOneOwner)
./run-tlc.sh --workers 4 --heap 3g v05/PodMeshV05Core.tla v05/adversarial/Neg_V05_WakeVipBlocksFailoverDeadlock.cfg # EXIT=11 (Deadlock)
./run-tlc.sh --workers 4 --heap 3g v05/PodMeshV05Core.tla v05/adversarial/Neg_V05_HealthUnevictOnPausedPingPong.cfg # EXIT=12 (HealthVetoNoPingPong)
./run-tlc.sh --workers 4 --heap 3g v05/PodMeshV05Core.tla v05/adversarial/Neg_V05_MidWakeCancelOrphanRoute.cfg      # EXIT=12 (NoOrphanedOwnedOrWakeOnDrainedVetoed)
./run-tlc.sh --workers 4 --heap 3g v05/PodMeshV05Core.tla v05/adversarial/Neg_V05_NonTransitiveSplitWithoutRR.cfg   # EXIT=12 (AtMostOneOwner)

# PodMeshV05MultiPod.tla negative-boundary proof (1 config)
./run-tlc.sh --workers 2 --heap 2g v05/PodMeshV05MultiPod.tla v05/adversarial/Neg_V05MultiPod_NonSequentialPlaceConflicts.cfg # EXIT=12 (ConflictsRespected)
```

---

## 6. Exhaustive Passing Verification Results

Verified with SANY (`EXIT=0`, `0` errors, `0` warnings) and exhaustive TLC (`--workers 2 --heap 2g -- -coverage 1`, `CHECK_DEADLOCK TRUE`, no `CONSTRAINT`): **6/6 configurations PASSED exhaustively** across **`696,934`** generated states and **`126,574`** distinct states with **0 safety violations, 0 liveness violations, 0 deadlocks, and 0 dead actions**.

### 6.1 Core Protocol Suite (`PodMeshV05Core.tla`, 4 Configs)

| Configuration | Key Parameters & Scenario | Invariants & Properties Verified | States Generated | Distinct States | Depth | Runtime | Result |
| --- | --- | --- | ---: | ---: | ---: | ---: | --- |
| [`MC_V05Core_SocketLifecycle.cfg`](MC_V05Core_SocketLifecycle.cfg) | `IS_LAZY=TRUE`, `PROP_DELAY=1`, `SETTLE_TICKS=3`, `TAKEOVER_HOLD=3`, `CLEAN_MIDWAKE_CANCEL=TRUE`, `MAX_DRAINS=1`, `MAX_WAKES=1`, `MAX_FAULTS=0` (all 4 sub-state voluntary drains/evicts + make-before-break wake & idle exit) | 11 invariants + 6 properties (`MakeBeforeBreakWakeToReady`, `MakeBeforeBreakReadyToPaused`, `NoPreemptionOnRejoin`, `EventuallyOwned`, `EventuallyStableOwnership`, `EventuallyVoluntaryUnevicts`) | 75,351 | 11,223 | 25 | 55s | **PASS** (`EXIT=0`) |
| [`MC_V05Core_FaultFencing.cfg`](MC_V05Core_FaultFencing.cfg) | `IS_LAZY=TRUE`, `PROP_DELAY=0`, `SETTLE_TICKS=1`, `DETECT_LAG=0`, `LEASE=WATCHDOG=FENCE=1`, `TAKEOVER_HOLD=3`, `HOLD_ON_PAUSED=TRUE`, `WATCHDOG_FENCE_ENABLED=TRUE`, `REAL_VIP_INTERLOCK=TRUE`, `STALE_WAKE_VIP_FAULT=TRUE`, `ALLOW_RECONCILER_HANG=TRUE`, `ALLOW_BMP_CRASH=TRUE`, `MAX_FAULTS=1`, `MAX_WAKES=1` | 11 invariants + 5 properties (`MakeBeforeBreakWakeToReady`, `MakeBeforeBreakReadyToPaused`, `NoPreemptionOnRejoin`, `EventuallyOwned`, `EventuallyStableOwnership`) | 74,365 | 13,419 | 23 | 31s | **PASS** (`EXIT=0`) |
| [`MC_V05Core_HealthVeto.cfg`](MC_V05Core_HealthVeto.cfg) | `IS_LAZY=TRUE`, `ALLOW_HEALTH_FAIL=TRUE`, `UNSAFE_HEALTH_UNEVICT_ON_PAUSED=FALSE`, `POD_ALWAYS_UNHEALTHY=FALSE`, `MAX_FAULTS=1`, `MAX_WAKES=2` (epoch-free `HEALTH` vs `VOLUNTARY` veto recovery) | 11 invariants + 7 properties (`MakeBeforeBreakWakeToReady`, `MakeBeforeBreakReadyToPaused`, `NoPreemptionOnRejoin`, `HealthVetoOnlyClearsOnPeerReady`, `EventuallyOwned`, `EventuallyStableOwnership`, `EventuallyHealthUnevictsWhenPeerStablyReady`) | 118,188 | 19,909 | 27 | 42s | **PASS** (`EXIT=0`) |
| [`MC_V05Core_ColdBootSettle.cfg`](MC_V05Core_ColdBootSettle.cfg) | `IS_LAZY=FALSE`, `ASYNC_BOOT=TRUE`, `PROP_DELAY=1`, `SETTLE_TICKS=3`, `DETECT_LAG=1`, `LEASE=WATCHDOG=FENCE=1`, `TAKEOVER_HOLD=4`, `MAX_FAULTS=1`, `MAX_DRAINS=0`, `MAX_WAKES=0` (cold-boot view skew + non-zero `DETECT_LAG` fencing + stateless rejoin) | 10 invariants (active pod) + 3 properties (`NoPreemptionOnRejoin`, `EventuallyOwned`, `EventuallyStableOwnership`) | 95,456 | 17,050 | 30 | 55s | **PASS** (`EXIT=0`) |
| **Core Suite Total (4/4)** | — | **All 11 invariants + all 8 properties verified** | **363,360** | **61,601** | **max 30** | **3m03s** | **4/4 PASS** |

- **Core union action coverage (`29/29` top-level actions — `Init` + `28/28` `Next` disjuncts, `0` dead actions; `distinct:total`)**: `RefreshQuorum` (`3,496:22,525`), `ReconcileOwnership` (`475:948`), `NflogWake` (`690:1,967`), `ContainerStarted` (`1,434:3,758`), `ContainerBecomeReady` (`3,171:8,419`), `DropWakeAfterReady` (`3,301:17,112`), `BeginIdleExit` (`145:258`), `FinishIdleExit` (`568:1,499`), `PodStopComplete` (`270:411`), `StartSelfFence` (`241:432`), `WatchdogFence` (`103:450`), `FinishFence` (`211:523`), `DrainHost` (`358:744`), `UndrainHost` (`1,151:3,880`), `VoluntaryEvict` (`80:241`), `PodHealthFail` (`61:185`), `AutoUnevict` (`103:220`), `NetworkPartition` (`185:1,635`), `HealNetwork` (`578:4,165`), `HostCrash` (`92:1,635`), `HostRecover` (`297:563`), `ReconcilerHang` (`7:103`), `BmpCrash` (`6:103`), `OrphanStopContainer` (`14:14`), `BmpRestart` (`176:483`), `BgpDeliver` (`37,198:253,861`), `Tick` (`7,186:37,714`), `QuiescentDone` (`0:45`).

### 6.2 Multi-Pod Placement Suite (`PodMeshV05MultiPod.tla`, 2 Configs)

| Configuration | Key Parameters & Scenario | Invariants & Properties Verified | States Generated | Distinct States | Depth | Runtime | Result |
| --- | --- | --- | ---: | ---: | ---: | ---: | --- |
| [`MC_V05MultiPod_ConflictsSettle.cfg`](MC_V05MultiPod_ConflictsSettle.cfg) | 3 hosts (`HostMaxMem = <<3,3,4>>`), 2 symmetric `Conflicts=` pods (Pod 1 active, Pod 2 lazy), `ASYNC_BOOT=TRUE`, `PROP_DELAY=1`, `SETTLE_TICKS=3`, `TAKEOVER_HOLD=3`, `PLACE_SEQUENTIAL_DEDUCT=TRUE`, `MAX_WAKES=1`, `MAX_DRAINS=1`, `MAX_CRASHES=1`, `MAX_PARTITIONS=1`, `MAX_TOTAL_FAULTS=1` | 7 invariants (`TypeOK`, `AtMostOneOwnerPerPod`, `AtMostOneRunningContainerPerPod`, `ConflictsRespected`, `NoConflictingSettlesOnSameHost`, `CapacityRespected`, `EligibilityRespected`) + 4 properties (`PromoteRespectsCapacity`, `NoPreemptionOnRejoin`, `NoPreemptionOnJitter`, `EventuallyBothPodsOwned`) | 121,295 | 26,858 | 44 | 1m02s | **PASS** (`EXIT=0`) |
| [`MC_V05MultiPod_CapacityChurn.cfg`](MC_V05MultiPod_CapacityChurn.cfg) | Tight RAM/CPU (`3 + 2 = 5 > 4`), non-trivial `InstalledOn` (`Pod 1: {1,2,3}`, `Pod 2: {1,3}`), mixed active + lazy, `START_HOST3_OFFLINE=TRUE` (dynamic host-3 join & auto-levelling), `ALLOW_CAPACITY_JITTER=TRUE`, `PROP_DELAY=1`, `SETTLE_TICKS=3`, `PLACE_SEQUENTIAL_DEDUCT=TRUE`, `MAX_WAKES=1`, `MAX_DRAINS=1`, `MAX_JITTER=1`, `MAX_TOTAL_FAULTS=1` | Same 7 invariants + 4 properties (verifying non-vacuous `EligibilityRespected`, `PromoteRespectsCapacity`, `NoPreemptionOnRejoin`, `NoPreemptionOnJitter`, `EventuallyBothPodsOwned`) | 212,279 | 38,115 | 41 | 2m16s | **PASS** (`EXIT=0`) |
| **Multi-Pod Total (2/2)** | — | **All 7 invariants + all 4 properties verified** | **333,574** | **64,973** | **max 44** | **3m18s** | **2/2 PASS** |

- **Multi-Pod union action coverage (`21/21` `Next` actions — `22/22` including `Init`, `0` dead actions; `distinct:total`)**:
  - `MC_V05MultiPod_ConflictsSettle.cfg` (`18` `Next` actions): `AnnounceEligible` (`25:25`), `ReconcileHost` (`5,217:30,461`), `LocalSocketWake` (`998:1,282`), `LocalWakeStarted` (`1,016:1,282`), `LocalPodReady` (`3,519:4,528`), `LocalIdlePause` (`1,007:1,258`), `ReconcileStartFence` (`525:828`), `FinishFence` (`468:1,472`), `BgpSyncObserver` (`8,914:69,900`), `DrainNode` (`40:40`), `UndrainNode` (`40:80`), `EvictPod` (`40:40`), `PartitionIsolate` (`8:40`), `HealNetwork` (`80:80`), `HostCrash` (`8:40`), `HostRecover` (`40:40`), `Tick` (`4,912:9,856`), `QuiescentDone` (`0:42`).
  - `MC_V05MultiPod_CapacityChurn.cfg` (adds the remaining `3` `Next` actions): `ReconcileHost` (`7,247:49,289`), `LocalSocketWake` (`1,040:1,468`), `LocalWakeStarted` (`1,075:1,468`), `LocalPodReady` (`4,282:5,492`), `LocalIdlePause` (`1,071:1,468`), `BgpSyncObserver` (`15,785:141,138`), `BgpSyncHostOnly` (`88:1,215`), `DrainNode` (`75:80`), `UndrainNode` (`62:114`), `EvictPod` (`50:50`), `CapacityJitter` (`77:80`), `CapacityRestore` (`77:80`), `HostRecover` (`218:268`), `Tick` (`6,967:10,038`), `QuiescentDone` (`0:30`).

### 6.3 Subtle Protocol Edge Cases Uncovered & Verified by TLC

1. **Silent-promote-then-partition `< PROP_DELAY` window**: Because a settling host emits zero BGP updates until promotion, it can promote and partition before `W_OWNED_*` propagates to peers. Arming `TAKEOVER_HOLD` in `NeedsHoldOnLoss` (`PodMeshV05Core.tla:357–362`) whenever an eligible `HOST_READY`, non-`W_VETOED` peer vanishes while unowned seals the race completely with **zero wire traffic**.
2. **Exact sharpness of `SETTLE_TICKS > 2 × PROP_DELAY`**: Exhaustive checking proves `SETTLE_TICKS = 2 × PROP_DELAY` is insufficient under late undrain (`Neg_V05_TightSettleBoundarySplit.cfg`), whereas `SETTLE_TICKS = 3` (`> 2 × PROP_DELAY`) eliminates all view-skew races across cold boot, late undrain, and dynamic host join.
3. **Synchronous `settleTimer` continuity & parallel `WatchdogSec` countdown**: Resetting `settleTimer` synchronously via `SyncSettleTimers` (`PodMeshV05Core.tla:343–348`) enforces `SilentSettleContinuity` (`1582–1583`) so a stale pre-partition timer can never fire immediately upon `HealNetwork`. Running `WatchdogArmed` (`368–377`) in parallel with `leaseTimer` upon quorum loss guarantees a partition followed by a reconciler hang finishes fencing within `DETECT_LAG + Max(LEASE_TICKS, WATCHDOG_TICKS) + FENCE_TICKS < TAKEOVER_HOLD`.
4. **Mid-idle-exit `BmpCrash` recovery**: Crashing `mesh-bmp` between `BeginIdleExit` and `FinishIdleExit` clears in-memory `idleExiting` (`PodMeshV05Core.tla:1290`), ensuring hitless `BmpRestart` (`1333–1365`) cleanly adopts the running `PH_READY` container and flushes any leftover wake route via `DropWakeAfterReady`.
5. **Dynamic Host 3 join mid-silent-`SETTLE_TICKS`**: In `MC_V05MultiPod_CapacityChurn.cfg` (`START_HOST3_OFFLINE = TRUE`), Host 3 joining while Host 2 is mid-settle stays 100% split-brain-free with zero `W_CLAIMING`: `HOST_CAPACITY(3)` itself is the outranking wire fact, and `SETTLE_TICKS = 3 > 2 × PROP_DELAY` ensures either `HOST_CAPACITY(3)` resets Host 2's silent timer before promotion or Host 2's `OWNED` resets Host 3's silent timer before promotion.

---

## 7. Adversarial Negative-Boundary Proofs

All **11/11** negative-boundary configurations under [`adversarial/`](adversarial/) (`10` against `PodMeshV05Core.tla` + `1` against `PodMeshV05MultiPod.tla`) exit non-zero on their exact expected safety invariant or deadlock condition, confirming that every protocol rule and timing bound in `v0.5.0` is necessary and sharp.

### 7.1 Complete Negative-Boundary Table (11 Expected Failures)

| # | Config (`adversarial/`) | Disabled Guard / Boundary Condition | Exit | Violated Property | Trace | Gen / Distinct | Depth | Counterexample Summary |
| ---: | --- | --- | ---: | --- | ---: | --- | ---: | --- |
| 1 | [`Neg_V05_ZeroSettleColdBootSplit.cfg`](adversarial/Neg_V05_ZeroSettleColdBootSplit.cfg) | `PROP_DELAY=1, SETTLE_TICKS=0, ASYNC_BOOT=TRUE, IS_LAZY=FALSE` | `12` | `AtMostOneOwner` | 5 | 491 / 160 | 5 | Cold-boot view skew: Host 1 receives `BgpDeliver(1,2)` (`{1,2}` quorum → promotes to `PH_RUNNING`); Host 2 receives `BgpDeliver(2,3)` (`{2,3}` quorum, blind to Host 1 → promotes to `PH_RUNNING`). Immediate dual running containers without silent settle. |
| 2 | [`Neg_V05_TightSettleBoundarySplit.cfg`](adversarial/Neg_V05_TightSettleBoundarySplit.cfg) | `PROP_DELAY=1, SETTLE_TICKS=2, MAX_DRAINS=1, IS_LAZY=FALSE` (`SETTLE_TICKS = 2 × PROP_DELAY`) | `12` | `AtMostOneOwner` | 10 | 2,135 / 716 | 11 | Proves `SETTLE_TICKS > 2 × PROP_DELAY` is sharp: `DrainHost(1)` → `BgpDeliver(2,1)` → `Tick` (`settleTimer[2]=1`) → `UndrainHost(1)` → `Tick` (`settleTimer[2]=2`, `settleTimer[1]=1`) → `ReconcileOwnership(2)` before `HOST_READY(1)` arrives → `BgpDeliver(2,1)` → `Tick` → `ReconcileOwnership(1)` before `OWNED(2)` arrives. |
| 3 | [`Neg_V05_ZeroHoldPausedSplitBrain.cfg`](adversarial/Neg_V05_ZeroHoldPausedSplitBrain.cfg) | `IS_LAZY=TRUE, HOLD_ON_PAUSED=FALSE, MAX_FAULTS=1, MAX_WAKES=1` | `12` | `AtMostOneOwner` | 7 | 2,190 / 864 | 12 | Requirement 3: Host 1 promotes to `PH_PAUSED`, delivers `W_OWNED_PAUSED` to Host 2, then `PartitionIsolate(1)`. With `HOLD_ON_PAUSED=FALSE`, Host 2 skips `TAKEOVER_HOLD` (`inHold[2]=FALSE`), ticks `settleTimer → 1`, and promotes to `PH_PAUSED` while isolated Host 1 still holds `PH_PAUSED` + `WAKE_VIP` + `table 196` within its un-fenced lease window. |
| 4 | [`Neg_V05_ShortHoldFencingSplitBrain.cfg`](adversarial/Neg_V05_ShortHoldFencingSplitBrain.cfg) | `DETECT_LAG=0, LEASE=WATCHDOG=FENCE=1, TAKEOVER_HOLD=2, PROP_DELAY=0, SETTLE_TICKS=1` | `12` | `NoTakeoverEligibleWhileFencing` | 7 | 1,617 / 641 | 12 | Proves `DETECT_LAG + Max(LEASE, WATCHDOG) + FENCE < TAKEOVER_HOLD` is exact (`2` fails vs `3` passing): Host 1 promotes, partitions (`PartitionIsolate(1)`), ticks once, starts `StartSelfFence(1)` (`PH_FENCING`), and on the next `Tick` Host 2's `TAKEOVER_HOLD=2` expires (`PlaceSelectsSelf(2)=TRUE`) while Host 1 is still in `PH_FENCING`. |
| 5 | [`Neg_V05_WatchdogNoFenceSplitBrain.cfg`](adversarial/Neg_V05_WatchdogNoFenceSplitBrain.cfg) | `ALLOW_RECONCILER_HANG=TRUE, WATCHDOG_FENCE_ENABLED=FALSE, IS_LAZY=FALSE, MAX_FAULTS=1` | `12` | `AtMostOneOwner` | 9 | 3,823 / 1,237 | 13 | Host 1 promotes to `PH_RUNNING`, then `ReconcilerHang(1)` drops SAFI 133 while leaving Host 1's container frozen in `PH_RUNNING`. Without `systemd` `WatchdogSec` local fencing, Host 1 never kills its container; after `TAKEOVER_HOLD(3) + SETTLE_TICKS(1)` (`Tick` × 4), Host 2 promotes to `PH_RUNNING` → dual running containers. |
| 6 | [`Neg_V05_IgnoreRealVipSplitBrain.cfg`](adversarial/Neg_V05_IgnoreRealVipSplitBrain.cfg) | `ALLOW_BMP_CRASH=TRUE, REAL_VIP_INTERLOCK=FALSE, IS_LAZY=FALSE, MAX_FAULTS=1` | `12` | `AtMostOneOwner` | 12 | 8,785 / 2,164 | 15 | Host 1 reaches `PH_READY` (container inner `bgpd` advertises untagged `REAL_VIP`), then `BmpCrash(1)` drops SAFI 133 while `advRealVip[1]=TRUE` persists in SAFI 1 (`BgpDeliver(2,1)`, `BgpDeliver(3,1)`). With `REAL_VIP_INTERLOCK=FALSE`, Host 2 ignores `REAL_VIP`, waits `Tick` × 4, and promotes a second container (`<<READY, RUNNING, STOPPED>>`). |
| 7 | [`Neg_V05_WakeVipBlocksFailoverDeadlock.cfg`](adversarial/Neg_V05_WakeVipBlocksFailoverDeadlock.cfg) | `IS_LAZY=TRUE, WAKE_VIP_BLOCKS_INTERLOCK=TRUE, STALE_WAKE_VIP_FAULT=TRUE, MAX_FAULTS=1` | `11` | Deadlock (blocks `EventuallyOwned`) | 13 | 4,197 / 1,264 | 15 | Requirement 1 / Rule 4: Host 1 promotes to `PH_PAUSED` (`advWakeVip[1]=TRUE`), then `HostCrash(1)` leaks `staleWakeVip[1]=TRUE`. After `HostRecover(1)`, `BgpDeliver` × 4, `Tick` × 3, and `RefreshQuorum(1)`, all 3 hosts are healthy and converged (`PH_STOPPED`), yet `WAKE_VIP_BLOCKS_INTERLOCK=TRUE` permanently blocks `PlaceSelectsSelf` on every host. |
| 8 | [`Neg_V05_HealthUnevictOnPausedPingPong.cfg`](adversarial/Neg_V05_HealthUnevictOnPausedPingPong.cfg) | `IS_LAZY=TRUE, ALLOW_HEALTH_FAIL=TRUE, POD_ALWAYS_UNHEALTHY=TRUE, UNSAFE_HEALTH_UNEVICT_ON_PAUSED=TRUE, MAX_WAKES=3` | `12` | `HealthVetoNoPingPong` | 12 | 506 / 176 | 19 | Requirement 4: Host 1 promotes to `PH_PAUSED`, wakes (`NflogWake(1)`), fails health (`PodHealthFail(1)` → `vetoKind[1]="HEALTH"`, `failedSinceReady[1]=TRUE`), and stops (`PodStopComplete(1)`). Host 2 takes over into `PH_PAUSED` (`W_OWNED_PAUSED`) without reaching `READY`; `BgpDeliver(1,2)` triggers `AutoUnevict(1)`, clearing Host 1's `HEALTH` veto prematurely → ping-pong. |
| 9 | [`Neg_V05_MidWakeCancelOrphanRoute.cfg`](adversarial/Neg_V05_MidWakeCancelOrphanRoute.cfg) | `IS_LAZY=TRUE, CLEAN_MIDWAKE_CANCEL=FALSE, MAX_DRAINS=1, MAX_WAKES=1` | `12` | `NoOrphanedOwnedOrWakeOnDrainedVetoed` | 5 | 241 / 131 | 7 | Requirement 2: Host 1 promotes to `PH_PAUSED`, receives `NflogWake(1)` (`PH_WAKING`), then `DrainHost(1)` fires mid-`WAKING`. With `CLEAN_MIDWAKE_CANCEL=FALSE`, Host 1 becomes `drained[1]=TRUE` while retaining orphaned `localPhase[1]=PH_WAKING`, `advPod[1]=W_WAKING`, `advWakeVip[1]=TRUE`, and `hasWakeRoute[1]=TRUE`. |
| 10 | [`Neg_V05_NonTransitiveSplitWithoutRR.cfg`](adversarial/Neg_V05_NonTransitiveSplitWithoutRR.cfg) | `USE_CORE_RR=FALSE, ALLOW_LATERAL_SPLIT=TRUE, IS_LAZY=FALSE, MAX_FAULTS=1` | `12` | `AtMostOneOwner` | 8 | 2,657 / 1,026 | 12 | `PartitionLateralSplit(1,2)` drops only the Host 1–Host 2 link (`reachable = <<{1,3}, {2,3}, {1,2,3}>>`): both Host 1 and Host 2 retain `2/3` quorum via Host 3, wait out `TAKEOVER_HOLD(3) + SETTLE_TICKS(1)` (`Tick` × 4), and independently promote into `PH_RUNNING` → dual running containers (structurally eliminated by `USE_CORE_RR=TRUE`). |
| 11 | [`Neg_V05MultiPod_NonSequentialPlaceConflicts.cfg`](adversarial/Neg_V05MultiPod_NonSequentialPlaceConflicts.cfg) | `PodMeshV05MultiPod.tla`: `PLACE_SEQUENTIAL_DEDUCT=FALSE` (simultaneous cold boot of 2 `Conflicts=` pods) | `12` | `ConflictsRespected` | 6 | 9 / 6 | 6 | Independent per-pod `place()` ignores earlier Pass-2 winners: `ReconcileHost(3)` starts silently settling both conflicting pods (`settling[3]=<<TRUE, TRUE>>`, wire `advPod` stays `W_NONE`), `Tick` × 3 advances `settleTimer[3] → <<3, 3>>`, and `ReconcileHost(3)` promotes both on Host 3 (`<<OWNED_RUNNING, OWNED_PAUSED>>`). |

### 7.2 Sharpness Positive Controls

Each critical boundary above was independently verified on its safe side (and escalation side) to confirm the exact threshold:

- **#8 Safe-Side Control (`POD_ALWAYS_UNHEALTHY=TRUE, UNSAFE_HEALTH_UNEVICT_ON_PAUSED=FALSE, MAX_WAKES=3`)**: **PASS (`EXIT=0`)**, `0` errors, `0` deadlocks — **`842`** generated / **`274`** distinct / depth **`24`** (`1s`). Coverage (`NflogWake 12:12`, `PodHealthFail 48:75`, `AutoUnevict 0:0`, `QuiescentDone 0:4`) confirms all 3 hosts wake, fail health once, and terminate cleanly in all-`VETOED` with zero ping-pong.
- **#1 & #2 Settle Sharpness**: `SETTLE_TICKS = 1 (= PROP_DELAY)` under `ASYNC_BOOT=TRUE` also violates `AtMostOneOwner` (`EXIT=12`, `6`-state trace, `990` generated / `313` distinct); `SETTLE_TICKS = 2 (= 2 × PROP_DELAY)` violates `AtMostOneOwner` on late undrain (#2); `SETTLE_TICKS = 3 (> 2 × PROP_DELAY)` passes exhaustively across all `PROP_DELAY = 1` configurations (§6.1–§6.2).
- **#3 Hold-on-Paused Sharpness & Container Escalation**: Flipping only `HOLD_ON_PAUSED=TRUE` passes exhaustively (`EXIT=0`, `57,597` generated / `9,935` distinct / depth `21`). Keeping `HOLD_ON_PAUSED=FALSE` with `MAX_WAKES=2` escalates to a direct `AtMostOneRunningContainer` violation (`EXIT=12`, `9`-state trace: `NflogWake(1)` races `PartitionIsolate(1)`, followed by `ReconcileOwnership(2)` and `NflogWake(2)` producing dual concurrent `PH_WAKING` containers).
- **#4 Fencing Bound Sharpness & Dual-Container Escalation**: Raising `TAKEOVER_HOLD` from `2` (`= 0 + Max(1,1) + 1`) to `3` passes exhaustively (`MC_V05Core_FaultFencing.cfg`). Lowering `TAKEOVER_HOLD` to `1` escalates to full dual-container `AtMostOneOwner` split-brain (`EXIT=12`, `8`-state trace: Host 2 promotes to `PH_RUNNING` while Host 1 is still in `PH_FENCING`).
- **#11 Sequential Multi-Pod Placement Sharpness**: Flipping `PLACE_SEQUENTIAL_DEDUCT` from `FALSE` to `TRUE` passes exhaustively across both `MC_V05MultiPod_ConflictsSettle.cfg` and `MC_V05MultiPod_CapacityChurn.cfg` (§6.2).

---

## 8. Related Documentation & Source References

- `v0.5.0` Core TLA+ specification: [`PodMeshV05Core.tla`](PodMeshV05Core.tla)
- `v0.5.0` Multi-Pod TLA+ specification: [`PodMeshV05MultiPod.tla`](PodMeshV05MultiPod.tla)
- Shared deterministic placement comparator (`HostBetter` / `BestHost`): [`../PodMeshCommon.tla`](../PodMeshCommon.tla)
- SANY & TLC verification runner: [`../run-tlc.sh`](../run-tlc.sh)
- Prior `v0.4.2` stateless causal BGP specification & verification suite: [`../v04/README.md`](../v04/README.md)
- `v0.3.9` baseline protocol model & TLA+ suite: [`../README.md`](../README.md) and [`../PROTOCOL_MODEL.md`](../PROTOCOL_MODEL.md)
- Production cluster documentation: [`../../docs/clustering-protocol.md`](../../docs/clustering-protocol.md) and [`../../docs/clustering.md`](../../docs/clustering.md)
