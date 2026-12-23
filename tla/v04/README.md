# `systemd-pod` v0.4.2 Stateless Causal BGP Protocol — Design, SAFI 133 Wire Format & TLA+ Suite

Design, RFC 8955/8956 SAFI 133 wire encoding, and exhaustive TLC formal verification suite for the **`v0.4.2` stateless Causal BGP leaderless clustering protocol** ([`PodMeshV04Hybrid.tla`](PodMeshV04Hybrid.tla) for single-pod stateful lifecycle, lazy wake, and stateless anchor reboots; [`PodMeshV04MultiPod.tla`](PodMeshV04MultiPod.tla) for multi-pod `Conflicts=` anti-affinity, capacity accounting, spoke release, and fencing), replacing `systemd-pod` **v0.3.9** (commit `31e2441`, see [`../README.md`](../README.md) and [`../PROTOCOL_MODEL.md`](../PROTOCOL_MODEL.md)).

v0.4.2 enforces **strict single-runner safety (`AtMostOneRunningOwner`) using pure BGP + majority quorum with zero L7/application hints and zero persistent disk state** (all anchor runtime state lives ephemerally in `/run/systemd-pod-mesh/`, protected across reboots by a one-time per-boot cooldown `POD_MESH_TAKEOVER_HOLD_MS`, with automatic post-cooldown active-owner grant adoption, epoch-reset-resilient causal `auto-unevict` + stale `RELEASED` GC, unified `self_can_host` promotion & grantee-side 0 ms reactive `RELEASED(e)` on `Conflicts=`/capacity loss, preventive Pass-2 in-flight reservation, Pass-1 echo-window & stopping-fence capacity reservation, and uninstalled-unit orphan recovery), eliminates **4 of the 5** `v0.3.9` physical timers (leaving only a single fencing inequality), fits inside the **existing 54-byte IPv6 FlowSpec NLRI with zero extra bytes or path attributes**, and structurally eliminates all **8** documented `v0.3.9` bugs plus the `parse_frr_vtysh_stream` JSON key-collision bug.

---

## 1. Architectural Comparison: `v0.3.9` vs `v0.4.2` Stateless Causal BGP Protocol

| Dimension | `v0.3.9` (`31e2441`) | `v0.4.2` Stateless Causal BGP (`PodMeshV04Hybrid.tla` + `PodMeshV04MultiPod.tla`) |
| --- | --- | --- |
| **Core Ordering Mechanism** | Slot-based `CLAIM_GRANT(slot, epoch)` (epoch only bumped on empty `valid_claimants`) | Strictly monotonic per-pod causal ballot `(epoch, slot)` on *all* pod records + explicit `RELEASED(e)` + strict 3-way `SPLIT_VOID(e)` |
| **Physical Timers Required** | **5** (`INTENT_MS`, `VOLUNTARY_HANDOVER_HOLD_MS`, `LEASE_MS`, `FENCE_STOP_MS`, `TAKEOVER_HOLD_MS`) + `GR_STALEPATH_SEC` | **1 fencing inequality** (`DETECT_LAG + LEASE + FENCE_STOP < TAKEOVER_HOLD = BOOT_COOLDOWN`); **0 timers** for election, handover, or `auto-unevict` |
| **Election / Split-Vote Resolution** | Legacy `intent_ms` or broken `CLAIM_GRANT` (deadlocks on split vote) | 0 ms monotonic ballot bump (`e' > e`) + 0 ms `SPLIT_VOID(e)` on strict 3-way distinct split (`\|{s0,s1,s2}\| = 3`) |
| **Multi-Pod `Conflicts=` & Capacity** | Best-effort Pass-2 deduction without in-flight reservation or promotion capacity guard | Preventive Pass-2 in-flight reservation in strict `(-weight, bundle_id)` order + unified `self_can_host` on `PromotePod` + 0 ms grantee-side reactive `RELEASED(e)` when stopped & unhostable (anchors never revoke at 0 ms on `Conflicts=`/capacity) |
| **Voluntary Handover Latency** | `1,000 ms` (`VOLUNTARY_HANDOVER_HOLD_MS`) | **0 ms** causal handover via `RELEASED(e)` → immediate grant `e + 1` |
| **Ungraceful Crash / Partition Safety** | Relies on `GR_STALE + LEASE + FENCE < TAKEOVER_HOLD` (broken by default in GR: `37s > 24s/32s`) | Grant-backed `2-of-3` `CLAIM_GRANT(self, e)` quorum + full fencing inequality (§1.2) anchored on `CLAIM_GRANT` withdrawal + per-boot anchor cooldown (`BOOT_COOLDOWN = TAKEOVER_HOLD`) + active-owner grant adoption (`3-of-3` rolling-reboot restoration), with **BGP GR disabled on SAFI 133** |
| **Safety Invariants** | `AtMostOneRunningOwner` *(violated by Bugs #5 & #6)* | `AtMostOneRunningOwner`, `AtMostOneExclusiveOwner`, `AntiAffinityRespected`, `CapacityRespected`, `PromoteRespectsCapacity`, `RunningPodNeverKilledByJitter`, `EligibilityRespected` |
| **L7 / Application Awareness** | None | **None** (works for arbitrary unmodified containers/pods) |
| **SAFI 133 Wire Footprint** | 54 B NLRI (`srcp`/`pktlen` only on `CLAIM_GRANT`) | **54 B NLRI** (31-bit bit-packed `epoch` in `dstp[15:1]` + `pktlen`, **0 extra bytes & 0 path attributes**) |
| **Key Operational Requirement** | Unenforced: symmetric SAFI 1 drop required manually | Disable BGP GR on SAFI 133; **100% stateless `/run`-only** anchor votes + one-time per-boot cooldown (`POD_MESH_TAKEOVER_HOLD_MS`) + peer-anchor EOR + post-cooldown active-owner grant adoption; grant-backed lease; **Option 3b** (`GRANT_PIN_GRACE=0`) default |

### 1.1 How All `v0.3.9` Bugs Are Structurally Eliminated

| `v0.3.9` Bug | Class | `v0.3.9` Root Cause (`pod-mesh-ctl`, `31e2441`) | `v0.4.2` Structural Design |
| --- | --- | --- | --- |
| **Bug #1**: Split-Grant Deadlock | Liveness | Shadowed `elif` (`2266`) + same-epoch vote lock (`2247`) + `epoch += 1` unreachable (`2274`) | Monotonic ballot bump `e' > e` + 0 ms `SPLIT_VOID(e)` **strictly on 3-way distinct split** (`\|{s0,s1,s2}\| = 3`); 2-anchor split with 3rd offline withdraws and waits `TAKEOVER_HOLD` (unless both emit `RELEASED(e)`) |
| **Bug #2**: Stale-Grant Failover Deadlock | Liveness | Pass 1 never `ungrant`s; spoke claim skips `else:` (`2270–2276`) | Every ownership transition is epoch-tagged; anchors advance `e' > e` on `RELEASED(e)`, `SPLIT_VOID(e)`, or `TAKEOVER_HOLD` without waiting for empty `valid_claimants` |
| **Bug #3**: Stale-Grant False Re-Claim | Safety | Old `CLAIM_GRANT(s, 1)` matches re-claiming prior owner (`2249–2265`) | Claimants request fresh `claimEpoch = 1 + MaxEpochSeen(n)` and never promote at `<=` a previously released/owned epoch within the boot; across stateless host reboots, `/run` starts empty and root anchors enforce full `BOOT_COOLDOWN = TAKEOVER_HOLD` before voting |
| **Bug #4**: New-Pod Quorum Gate | Liveness | `prev_owned_bundles` popped on hold expiry (`2112, 2191`); Reconcile 2 aborts (`2204–2213`) | Broken new-pod quorum gate removed (1-host and 2-host pods operate whenever a 2-of-3 anchor quorum is live) |
| **Bug #5**: GR Stale-Path Split-Brain | **Safety** | `gr_stalepath_sec (20s) + lease (12s) + fence (5s) = 37s > 24s/32s` (`2017–2032, 2778–2781`) | BGP GR disabled on SAFI 133 mesh sessions (`GR_STALE = 0`), restoring the full fencing inequality (§1.2) |
| **Bug #6**: Pre-Propagation Partition Split-Brain | **Safety** | Unseen `OWNED_RUNNING` lets anchors bypass `TAKEOVER_HOLD` and elect `e + 1` (`2163–2193, 2243–2276`) | Anchor `TAKEOVER_HOLD` starts on **`CLAIM_GRANT(slot, e)` withdrawal** (not missing `OWNED_RUNNING`), and owner lease requires **2-of-3 active `CLAIM_GRANT(self, e)`** (also closes non-transitive ISL splits) |
| **Bug #7**: Orphaned `OWNED_RUNNING` on Drain While `WAKING` | Safety | Pass 1 omits `waking/` / unstarted `OWNED_RUNNING` (`2140–2146, 3668–3709`) | Explicit `WAKING(e)` / `OWNED_RUNNING(e)` withdrawal + `RELEASED(e)` emitted from *all* non-`STOPPED` phases (`PAUSED`, `WAKING`, `RUNNING`, `READY`); for `BindsTo` bundles, `RELEASED(root, e)` only after *all* members stop; stale `RELEASED(e_old)` GC'd once all 3 configured anchors are live and each holds `> e_old` or a live grant for another host |
| **Bug #8**: Lazy Pod `auto-unevict` Ping-Pong | Liveness | `auto_unevict` triggers on `OWNED_PAUSED` without verifying healthy wake (`2154–2156`) | Causal `auto-unevict`: active, waking, and wake-failure evictions clear `VETOED(e_evict)` **strictly** on peer `READY(e')` (never on `OWNED_PAUSED`); non-sticky voluntary evictions of already-paused sleeping pods and multi-member `BindsTo` sleeping bundles (`"paused"` marker across all members, `pod-mesh-ctl:2869–2925, 5781–5867`) additionally clear on peer `OWNED_PAUSED(e')`. Clearing requires `e' > e_evict`, or `(is_owner_evict and e' > 0 and exact-epoch 2-of-3 live CLAIM_GRANT majority for peer)` so owner evictions survive simultaneous 3-anchor epoch resets while standby evictions never unmask prematurely |
| **Parser Bug**: `parse_frr_vtysh_stream` Key Collision | Safety | Deduplicates by `(dst, src, svc, state)` (`1939, 1965–1973`), dropping higher-epoch `CLAIM_GRANT` | NLRI-encoded epoch (distinct prefixes) + full NLRI key `(dst, src, svc, state, epoch_hi, srcp, pktlen)` + order-independent max-epoch merge in `_index_safi_rib_v04` |

*(Note on bug numbering: `PROTOCOL_MODEL.md` §4 lists the `parse_frr_vtysh_stream` key collision as Bug #6, whereas `../bugs/Bug6_PrePropPartitionSplitBrain.cfg` reproduces the pre-propagation symmetric-partition split-brain. Both are eliminated above.)*

### 1.2 Fencing Inequality, Grant-Backed Quorum & Stateless Operational Requirements

1. **Full fencing inequality (`check_fencing_inequality`, `pod-mesh-ctl:565–602`; external `MeshProtocol.lean` proof):**
   Accounting for BGP hold detection, propagation lag, reconciler scheduling, and bounded clock-rate skew (`dMin ≤ rate ≤ dMax`, base unit `D`), v0.4.2 requires:
   ```text
   (BGP_HOLD + TRANSIT_DELAY + RECONCILE_LAG) * dMin * dMax
     + (LEASE + FENCE_STOP) * D * dMax
     < TAKEOVER_HOLD * D * dMin
   ```
   *(In abstract TLA+ ticks with uniform rate: `DETECT_LAG + LEASE_TIME + FENCE_TIME < TAKEOVER_HOLD = BOOT_COOLDOWN`.)*
2. **Grant-backed quorum & withdrawal-anchored hold timer:**
   - An active owner at epoch `e` retains its lease **only** while observing **2-of-3 active `CLAIM_GRANT(self, e)`** records in SAFI 133 (not merely host-level `HOST_CAPACITY`). This closes both pre-propagation partitions (`Bug #6`) and **non-transitive ISL splits** (where an isolated owner and a new claimant remain mutually reachable through a single bridge anchor; caught in `#33`).
   - An anchor's `TAKEOVER_HOLD` timer starts at the exact instant the anchor **withdraws `CLAIM_GRANT(slot, e)`** — never on missing `OWNED_RUNNING`, and never at 0 ms on `Conflicts=` or host capacity drops (see §1.4 and Trap A in §7.1).
   - **Strict `SPLIT_VOID(e)` rule:** 0 ms `SPLIT_VOID(e)` fast-advance is permitted **only** when all 3 root anchors voted in `e` for **3 distinct slots** (`|{s0, s1, s2}| = 3`). If only 2 anchors voted for distinct slots and the 3rd anchor is offline/unseen, anchors **must** withdraw their epoch-`e` grants and wait full `TAKEOVER_HOLD` before advancing to `e + 1` (unless both slots emit `RELEASED(e)`).
   - **Withdrawal propagation:** `CLAIM_GRANT` withdrawals (`NO_GRT`) **must** propagate promptly to all reachable peers (fixed in `BgpSyncObserver` after `#51` #1).
3. **Disable BGP Graceful Restart on SAFI 133** mesh peerings so stale `HOST_CAPACITY` / `CLAIM_GRANT` / `OWNED_*` records can never refresh an isolated owner's lease beyond `POD_MESH_LEASE_MS`. In FRR (`compose_frr_config`, `pod-mesh-ctl:4397–4624`, line `4552`), apply `neighbor mesh-{lateral,up,down} graceful-restart-disable` (overrides global `bgp graceful-restart` per peer; FRR's F-bit cannot be toggled per-AFI/SAFI on a shared session) and omit `(AFI=2, SAFI=133)` from `build_bgp_open_and_keepalive`'s GR capability tuple (`pod-mesh-ctl:2048–2074`, lines `2060–2067`). If unicast GR is required for fabric forwarding, isolate SAFI 133 on a dedicated session or disable GR globally on host `pod-bgp`.
4. **Hitless `pod-bgp` and `mesh-bmp.service` restarts:**
   - **Option 3b — Recommended default (`POD_MESH_GRANT_PIN_GRACE_MS=0`):** Voluntarily drain owned pods via 0 ms `RELEASED(e)` before restarting `pod-bgp`, revoke grants immediately on peer down (`GRANT_PIN_GRACE = 0`), and run tighter defaults (`POD_MESH_LEASE_MS=4000`, `POD_MESH_FENCE_STOP_MS=5000`, `POD_MESH_TAKEOVER_HOLD_MS=18000` in 2-level / `26000` in 3-level spillover; `POD_MESH_RECONCILE_LAG_MS=1000`, `POD_MESH_CLOCK_SKEW_PPM=500`). Verified in `MC_V04Hybrid_Safety.cfg`, `MC_V04Hybrid_Liveness.cfg`, `MC_V04Hybrid_StatelessReboot.cfg`, and all three `MC_V04MultiPod_*.cfg` profiles.
   - **Option 3a — Optional hitless pin (`POD_MESH_GRANT_PIN_GRACE_MS > 0`, ~6000–8000 ms):** Anchors pin `CLAIM_GRANT(slot, e)` for a short grace window across a transient `pod-bgp` peer bounce before revoking and starting `TAKEOVER_HOLD`, avoiding spurious failovers while preserving safety (since `TAKEOVER_HOLD` starts *after* revocation). Verified in `MC_V04Hybrid_PinGrace.cfg` (with non-zero `DETECT_LAG = 1`).
   - **Same-boot `mesh-bmp.service` restart:** Recovers `owned-epoch/*`, `released-epoch/*`, `grants/*`, `split-voids/*`, and `reconciler-state.json` strictly from `/run/systemd-pod-mesh/` (`load_reconciler_state`/`save_reconciler_state`, `pod-mesh-ctl:633–755`, using `atomic_write_durable` at `369–393` for `owned-epoch/*` and `released-epoch/*`) so the restarted reconciler preserves active ownership and current-boot votes without self-fencing. If `/run/systemd-pod-mesh/anchor-boot-ready` already exists, the one-time per-boot cooldown is skipped (`init_anchor_boot_cooldown`, `402–427`); mid-cooldown restarts preserve the original `anchor-boot-start` deadline. `eor_synced` always resets to `False` on `cmd_bmp()` startup (`7336–7338`) until peer-anchor EOR or fallback timeout expiry.
5. **Stateless `/run`-only anchor design, rolling-reboot grant adoption & epoch-reset resilience:**
   - **Per-boot anchor cooldown (`mark_anchor_boot_ready` `396–399`, `init_anchor_boot_cooldown` `402–427`, `anchor_voting_ready` `2537–2539`):**
     - Root anchors require **zero persistent disk storage** (`mesh-bmp.service` uses `ReadWritePaths=/run/systemd-pod-mesh`, `pod-mesh-ctl:5205`). All current-boot grants, split-voids, and reconciler state live in volatile `/run/systemd-pod-mesh/` tmpfs and are wiped on host reboot.
     - On `cmd_bmp()` startup (`7311, 7331`) — *before* BMP connect or EOR — an anchor without `/run/systemd-pod-mesh/anchor-boot-ready` records `/run/systemd-pod-mesh/anchor-boot-start` and arms a one-time cooldown of duration `POD_MESH_TAKEOVER_HOLD_MS` (`18,000 ms` 2-level / `26,000 ms` 3-level spillover, `73, 91, 1360`; no extra environment variable).
     - The cooldown ticks and writes `anchor-boot-ready` unconditionally upon expiry — even while `~raw_quorum` or before `bgpd` connects (`compute_reconcile_plan` `2532–2536`, `reconcile_once` `7176, 7201`, `cmd_bmp` `7459–7469`).
     - **Behaviour during cooldown (`anchor_voting_ready = (self_v6 in anchor_set) and state.eor_synced and not anchor_cooldown_active`, `2537–2539`):**
       - *Allowed:* `cmd_speak` (`6347–6817`) advertises `HOST_CAPACITY(READY)` and `ELIGIBLE`/`VETOED` immediately (so the anchor counts in `live_anchors` / `raw_quorum`), Pass 0 lease checks, Pass 1 active-owner tracking & `mesh-ready@`, Pass 1.5 `unrelease` GC (`3038–3052`), and Pass 2 `stale_self` `RELEASED(e)` emission (`3637–3653`).
       - *Blocked:* Pass 1.5 `AnchorDoAdoptActiveOwner`/`AnchorDoRestore`/`AnchorDoClear` (`3054`), **all** Pass 2 `AnchorReconcile` (`AnchorDo*` at `3253`), and anchor `ClaimPod`/self-grant (`3657, 3686`).
     - Because `BOOT_COOLDOWN = TAKEOVER_HOLD > DETECT_LAG + LEASE + FENCE_STOP`, any pre-reboot owner that depended on the rebooted anchor's vote finishes self-fencing before the anchor can cast any post-reboot vote. `Neg_V04Hybrid_ShortBootCooldownSplitBrain.cfg` (§7.1) formally proves this bound is sharp.
   - **Expanded EOR sync window & 1-peer-anchor EOR (`compute_eor_sync_window_ms` `7296–7301`, `consume_bmp_events_with_peers` `6933–6956`, `cmd_bmp` `7397–7398, 7439, 7459–7469`):**
     - On BMP client `accept`, the fallback EOR deadline is `max(BMP_EOR_SYNC_CAP_MS, takeover_hold_ms + max(2000, bgp_hold_sec * 1000))` (`24 s` 2-level / `32 s` 3-level; floor `takeover_hold_ms + 2 s`).
     - `state.eor_synced` flips to `True` upon receiving BMP EOR from **any 1 peer anchor** (`bool(eor_peers & peer_anchors)`, ignoring `mesh-local`) or upon fallback deadline expiry; voting still requires **both** `eor_synced` **and** `not anchor_cooldown_active`.
   - **Rolling-reboot grant adoption (`AnchorDoAdoptActiveOwner`, `pod-mesh-ctl:3113–3163`, `PodMeshV04Hybrid.tla:539–558`):**
     - In Pass 1.5 (under `anchor_voting_ready` and `b.bundle_id in bundle_owners`, evaluated before `AnchorDoRestore` `elif` at `3164–3174`), when an active non-drained, non-vetoed, non-released owner `w` exists at `ownEp > 0` with `not has_grant or ownEp > g_epoch`, `ownEp > max_spl`, an existing **exact-epoch `2-of-3` live `CLAIM_GRANT(w, ownEp)` majority** (`HasExactGrantMajority`), and no live anchor advertising a grant `> ownEp`, the anchor adopts `(w, ownEp)` (syncing `max_spl` if needed, clearing `ungraceful_lost_ms`/`grant_pin_ms`/`grant_hold_ms`, and emitting `grant`).
     - This restores full `3-of-3` grant redundancy once a rebooted anchor finishes cooldown and EOR (and upgrades initial `2-of-3` startups to `3-of-3`), ensuring sequential rolling anchor reboots never fence healthy running pods and stale `RELEASED` GC never stalls.
   - **Epoch-reset-resilient causal `auto-unevict`, stale `RELEASED` GC & `BindsTo` sleeping bundles (`cmd_evict` `5781–5867`, `_unlink_sibling_auto_unevict` `5766–5778`, `_read_v6_and_epoch` `525–543`, `_read_triple_file` `5322–5338`, `reconcile_once` `7147–7197`, `compute_reconcile_plan` `2869–2925, 3038–3052`):**
     - Non-sticky `cmd_evict` records `"owner"` when evicting the active owner (`evictWasOwner` in `PodMeshV04Hybrid.tla`) and `"paused"` when evicting an already-paused sleeping pod/bundle — writing the markers across all members of a sleeping `BindsTo` bundle (consistent for both `cmd_evict(root)` and `cmd_evict(child)`).
     - `compute_reconcile_plan` checks `any(...)` across `b.members` and clears eviction on live peer `h != self_v6` advertising `READY(e')` (or `OWNED_PAUSED(e')` for paused-evict) when `e' > ev_ep` **or** `(is_owner_evict and e' > 0 and exact-epoch 2-of-3 live CLAIM_GRANT majority for h at e')`. Owner evictions therefore auto-unevict cleanly even after simultaneous 3-anchor amnesia resets epochs to `1`, while standby non-owner evictions (`is_owner_evict = False`) remain strictly gated on `e' > ev_ep`.
     - Pass 1.5 stale `RELEASED` GC (`3038–3052`, `PodMeshV04Hybrid.tla:790–800`) withdraws `RELEASED(my_wire_rel_ep)` once all 3 configured anchors are live and every anchor advertises either `ep > my_wire_rel_ep` or `(ep > 0 and slot != my_slot)`.
6. **Zero extra FRR path attributes required:** The 31-bit bit-packed NLRI encoding (§3.2) carries `epoch` directly inside the existing 54-byte FlowSpec NLRI — no `send-community large` or `detail json` change required for `epoch` (note `_fetch_bgpd_outputs` queries `show bgp ipv6 flowspec detail json`, `pod-mesh-ctl:2361–2409`, queries at `2380, 2392, 2405`).

### 1.3 Stateless Invariant Trade-Off

Removing persistent on-disk vote history trades cross-boot vote memory for **zero-disk statelessness**, shifting the anchor voting invariant from all-time `SingleGrantPerAnchorPerEpoch` to **per-boot** `SingleGrantPerAnchorPerBootEpoch` (`bootGen'[a] = bootGen[a]` in `PodMeshV04Hybrid.tla:1374–1382`, and per-pod `SingleGrantPerAnchorPerBootEpochPerPod` in `PodMeshV04MultiPod.tla:1579–1588`) while preserving **`AtMostOneRunningOwner`** and **`AtMostOneExclusiveOwner`** strictly via `BOOT_COOLDOWN = TAKEOVER_HOLD > DETECT_LAG + LEASE_TIME + FENCE_TIME`:

- **Cross-boot epoch reuse (safe; `AtMostOneMajorityPerEpoch` applies to non-reboot runs only):** If `{A1, A3}` grant `(1, 1)` and Host `1` is partitioned while `A3` reboots (`bootGen = 1`), Host `1` finishes self-fencing to `PH_STOPPED` during `A3`'s `BOOT_COOLDOWN = TAKEOVER_HOLD`; afterward `{A2, A3}` may legitimately form a second majority `(2, 1)` in epoch `1`. Single-runner safety (`AtMostOneRunningOwner`, `AtMostOneExclusiveOwner`) and per-boot monotonicity (`SingleGrantPerAnchorPerBootEpoch`) hold strictly; all-time `AtMostOneMajorityPerEpoch` holds on non-reboot configurations (`MAX_CRASHES = 0`: `PinGrace`, `Split3`).
- **Rolling anchor reboots & simultaneous 3-anchor amnesia:** Both rolling-reboot grant restoration (`AnchorDoAdoptActiveOwner`, keeping healthy owners continuously `PH_READY` across sequential anchor reboots) and simultaneous 3-anchor epoch-reset recovery (`evictWasOwner` + exact-epoch `2-of-3` grant majority in `CausalAutoUnevict` + cross-host `unrelease` GC) are exhaustively verified in TLC (§7.3).

### 1.4 Multi-Pod Placement, `Conflicts=` Anti-Affinity & Capacity Safety (`v0.4.2`)

Multi-pod scheduling in `compute_reconcile_plan` folds bundles in strict deterministic priority order `(-weight, bundle_id)` (`PodMeshV04MultiPod.tla`, `Pods = 1..NumPods` with `1 < 2`). `v0.4.2` closes four cross-bundle interactions formally verified in [`PodMeshV04MultiPod.tla`](PodMeshV04MultiPod.tla):

1. **Unified `self_can_host` promotion gate & grantee-side 0 ms reactive `RELEASED(e)` (`pod-mesh-ctl:3196–3202, 3529–3588, 3637–3653`; `PodMeshV04MultiPod.tla:487–616, 931–932`):**
   - `self_can_host` is evaluated once per bundle in Pass 2 before `AnchorReconcile` (`not local_drained and self_v6 in allowed_hosts and self_v6 in nodes and nodes[self_v6].rem_mem >= b.total_mem_16m and nodes[self_v6].rem_cpu >= b.total_cpu_pct`), preventing exact-fit double-deduction when an anchor deducts headroom for itself on the same tick.
   - `PromotePod` enforces `promo_eps and self_can_host`, closing the missing memory/CPU capacity check proven in `Neg_V04MultiPod_V041PromoteCapacityBug.cfg` (§7.1).
   - When `not self_can_host` and `locally_stopped`, the grantee (anchor or non-anchor spoke) immediately cancels its claim and emits 0 ms `RELEASED(rel_ep)` covering `my_claim_ep`, observed self-grants, and any local un-echoed persisted self-grant `own_pg_ep`. Anchors **never** revoke a grant at 0 ms on `forbidden_hosts` or host capacity drops: doing so breaks single-runner safety during the pre-echo `OWNED_RUNNING` window (`Neg_V04MultiPod_AnchorZeroMsRevokeSplitBrain.cfg`, §7.1). Running pods are never evicted or killed by static-pod capacity jitter (`RunningPodNeverKilledByJitter`).
2. **Preventive Pass-2 in-flight reservation (`pod-mesh-ctl:3702–3763`; `PodMeshV04MultiPod.tla:408–451`):**
   - At the end of each Pass-2 bundle iteration (in strict priority order, when unowned and not just released), the reconciler reserves tentative `bundle_owners[b]` and deducts headroom for active local claims, live unreleased non-split-voided anchor `persisted_grants`, or highest-epoch / lowest-slot live peer grants. This eliminates same-host multi-pod self-grant churn without livelock, while grantee-side reactive `RELEASED(e)` guarantees liveness even under asynchronous cross-bundle `ELIGIBLE` arrival where preventive reservation alone deadlocks (`Neg_V04MultiPod_PreventiveOnlyAsyncDeadlock.cfg`, §7.1).
3. **Pass-1 pre-echo & stopping-fence reservation (`pod-mesh-ctl:2802–2812, 2931–2987`; `PodMeshV04MultiPod.tla:379–395`):**
   - Locally non-stopped bundles in `fenced_bundle_ids` and locally non-stopped `leftover_ep` bundles (including newly promoted active bundles before `active_units` / BMP echo settles) reserve `bundle_owners[b] = self_v6` and deduct capacity in Pass 1 so no conflicting or over-capacity sibling bundle can promote concurrently.
4. **Uninstalled-unit orphan sweep & `TAKEOVER_HOLD`-guarded `g_ineligible` fallback (`pod-mesh-ctl:3265, 3317, 3373–3416, 3816–3944, 5246–5319, 5390–5407`):**
   - Pass 2b sweeps uninstalled units absent from local discovered `pods`, cancelling claims, emitting `RELEASED(e)`, and later running `unrelease` GC using bracketed `[<v6>]:<slot>:<epoch>` targets (also unlinking matching unit-named `STATE_DIR/{claiming,released}/*` files on disk). As a safety-net fallback for silent/rolling-upgrade peers, anchors treat `g_ineligible = has_grant and not g_down and (g_host not in eligible_hosts)` via withdrawal-anchored `TAKEOVER_HOLD` — never at 0 ms and never on `Conflicts=` or host capacity.

---

## 2. Why an $O(N)$ Full-Cluster Vector Clock Cannot Fit in IPv6 FlowSpec

`encode_safi133_nlri` (`pod-mesh-ctl:1835–1868`, using `pack_pod_nlri_fields` at `1808–1821`) packs each record into a **6-component RFC 8956 IPv6 FlowSpec NLRI** (`53`-byte body, `54` bytes with 1-byte length prefix `0x35`):

```text
+------+-----+-----+----------+------+-----+-----+----------+------+------+------+------+------+------+------+------+------+------+
| Len  | T=1 | 80  | 00 + dst | T=2  | 80  | 00 + src       | T=3  | 0x81 | u8   | T=5  | 0x91 | u16  | T=6  | 0x91 | u16  | T=10 | 0x91 | u16  |
| 1 B  | 1 B | 1 B | 1+16 B   | 1 B  | 1 B | 1+16 B         | 1 B  | 1 B  | 1 B  | 1 B  | 1 B  | 2 B  | 1 B  | 1 B  | 2 B  | 1 B  | 1 B  | 2 B  |
+------+-----+-----+----------+------+-----+-----+----------+------+------+------+------+------+------+------+------+------+------+
|<--- 1 --->|<----- 19 ------>|<--------- 19 -------------->|<----- 3 ---------->|<----- 4 ---------->|<----- 4 ---------->|<----- 4 ---------->|
                                                             proto (state)        dstp (svc+ep_hi)     srcp (slot/mem)      pktlen (ep_lo/cpu)
```

- **Fixed-width budget:** `dst` (128 b) and `src` (128 b) identify the pod/host and originator; `proto` (8 b) encodes `PodWireState`; `dstp` (16 b) previously used only 1 bit for `ServiceKind`. Reclaiming `dstp[15:1]` yields **47 bits** of mutable payload (`15 b epoch_hi + 16 b srcp + 16 b pktlen`).
- **Remaining RFC 8956 components cannot close the gap:** Per RFC 8955 §4 / RFC 8956 §3, each component type (1–13) may appear **at most once** in strict ascending order. Even adding every other numeric IPv6 component (`Type 7` ICMPv6 Type 8 b + `Type 8` ICMPv6 Code 8 b + `Type 11` DSCP 6 b + `Type 13` Flow Label 20 b = 42 b) yields only **89 bits** total (at most `N = 5` × `u16` counters), while abusing traffic-filter fields rejected by hardware ToR ASICs.
- **Scaling impossibility vs `pod-mesh-ctl` cluster limits** (`DEFAULT_FANOUT_TRIADS = 32`, `max_nodes = 3*(1 + K + K^2) = 3,171`, `pod-mesh-ctl:87, 1228`):

| Cluster Size (`N`) | Scope | `u16` Vector Clock Size | `u16` VC + 53 B Base NLRI | Fits 6-Field `(dstp[15:1], srcp, pktlen)` (47 b)? | Fits RFC 8955 1-B Len (≤ 239 B)? | Fits RFC 8955 Max NLRI (≤ 4,095 B)? | Fits RFC 4271 UPDATE (≤ 4,096 B)? |
| ---: | --- | ---: | ---: | :---: | :---: | :---: | :---: |
| `3` | Root triad `T_0` only | 6 B (48 b) | 59 B | No (48 b > 47 b) | Yes | Yes | Yes |
| `99` | 2-level cap (`3*(1+32)`) | 198 B | 251 B | No (34× over) | **No** (needs 2-B len `0xf0fb`) | Yes | Barely (≤ 15 NLRIs/PDU) |
| `3,171` | 3-level cap (`3*(1+32+32²)`) | **6,342 B** | **6,395 B** | No (1,079× over) | **No** | **No** (exceeds 4,095 B hard limit) | **No** (needs RFC 8654 Ext. Msg) |

*(Even in RFC 8092 Large Communities, an $O(N)$ VC of 3,171 × `u32` entries consumes `3,171 × 12 = 38,052` bytes per BGP UPDATE — nearly 10× the 4,096-byte RFC 4271 maximum and incompatible with peers lacking RFC 8654 Extended Messages, which also exhibit framing issues with FRR FlowSpec.)*

**Key v0.4 Insight:** Because **only the 3 root anchors in triad `T_0`** (`nodes[0..2]`, `pod-mesh-ctl:1241`) hold 2-of-3 quorum authority, causal state is **$O(1)$ independent of cluster size `N` up to 3,171 hosts**: a single 31-bit monotonic epoch + 16-bit slot fits cleanly inside the existing **54-byte** NLRI.

---

## 3. Concrete v0.4 SAFI 133 FlowSpec Wire Format

### 3.1 `PodWireState` (`proto`, FlowSpec Type 3, `op=0x81`, u8)

States `1..8` remain identical to `v0.3.9` (`pod-mesh-ctl:109–120`); `v0.4` adds three explicit causal-transition states (`9`, `10`, `11`):

| Code | Wire Name | `v0.3.9` | `v0.4` Wire Payload | Semantics |
| ---: | --- | :---: | --- | --- |
| `1` | `ELIGIBLE` | Yes | `ELIGIBLE` | Unit installed, unmasked, non-failed on `src`. |
| `2` | `READY` | Yes | `READY(slot, e)` | Health passing on `src` at epoch `e`; implies ownership at `e` and triggers causal `auto-unevict` when `e > e_evict` or (for owner evictions) when backed by an exact-epoch `2-of-3` live `CLAIM_GRANT` majority. |
| `3` | `STOPPED` | Yes | `STOPPED` | Cluster-wide admin stop (or `HOST_CAPACITY` drained when `svc=0`). |
| `4` | `VETOED` | Yes | `VETOED(slot, e_evict)` | Host masked/failed/evicted pod at `e_evict` (anchors causal `auto-unevict`). |
| `5` | `CLAIM_INTENT` | Yes | `CLAIM_INTENT(slot, e)` | Claimant requesting election at fresh ballot `e = 1 + MaxEpochSeen(n)`. |
| `6` | `OWNED_RUNNING` | Yes | `OWNED_RUNNING(slot, e)` | Active ownership lock at committed epoch `e`. |
| `7` | `OWNED_PAUSED` | Yes | `OWNED_PAUSED(slot, e)` | Lazy pod parked at epoch `e` (container stopped, wake VIPs advertised). Triggers causal `auto-unevict` (`e > e_evict`, or exact-epoch `2-of-3` live `CLAIM_GRANT` majority for owner evictions) **only** when voluntarily evicted while already `OWNED_PAUSED` (never on active/waking eviction). |
| `8` | `CLAIM_GRANT` | Yes | `CLAIM_GRANT(slot, e)` | Root anchor `src ∈ T_0` vote for `slot` at epoch `e`, held ephemerally in `/run/systemd-pod-mesh/grants/` for the current boot; gated after reboot by `BOOT_COOLDOWN = TAKEOVER_HOLD` + peer-anchor EOR; automatically adopted post-cooldown for healthy owners already holding a `2-of-3` live majority; withdrawn immediately on revoke in Option 3b. |
| `9` | `WAKING` | *(local only)* | `WAKING(slot, e)` | Promotes `v0.3.8` local `waking/` onto the wire so drain/evict/peers distinguish waking from running (`Bug #7`). |
| `10` | `RELEASED` | — | `RELEASED(slot, e)` | Explicit voluntary release emitted **after** container stop + VIP withdrawal from *all* non-`STOPPED` phases (for `BindsTo` bundles, `RELEASED(root, e)` only after *all* members stop). Stale `RELEASED(e_old)` is withdrawn once all 3 configured anchors are live and each holds `> e_old` or a live grant for another host. Enables 0 ms handover to `e + 1`. |
| `11` | `SPLIT_VOID` | — | `SPLIT_VOID(e)` | Anchor-originated **3-way-only** split witness (`memSplit` / `advGrt[a][3]` in `PodMeshV04Hybrid.tla`): emitted **strictly** when all 3 root anchors voted for 3 distinct slots (`\|{s0, s1, s2}\| = 3`) in epoch `e` (0 ms advance). A 2-anchor split with the 3rd offline must withdraw and wait `TAKEOVER_HOLD` (unless both slots emit `RELEASED(e)`). |

### 3.2 31-Bit Bit-Packed 54 B NLRI Layout (`dst`, `src`, `proto`, `dstp`, `srcp`, `pktlen`)

v0.4 packs a **31-bit monotonic epoch** (`0..2,147,483,647`, ~68 years at 1 failover/sec) **entirely inside the existing 54-byte FlowSpec NLRI** with **zero extra bytes and zero BGP path attributes**:

```text
HOST_CAPACITY:  dstp = 0  (bit 0 = 0),              srcp = alloc_mem_16m,  pktlen = alloc_cpu_pct
POD_RECORD:     dstp = ((epoch >> 16) << 1) | 1,    srcp = slot (0..3170), pktlen = epoch & 0xFFFF
                ^^^^^^^                             ^^^^                   ^^^^^^
                bit 0 = 1 (POD_RECORD)              0..3170                low 16 bits of epoch
                bits 15:1 = epoch_hi (15 bits)
```

- **Backwards-compatible for `epoch < 65,536`:** `epoch_hi = 0` yields `dstp = 1`, identical to `v0.3.9`.
- **Why v0.4 MUST avoid RFC 8092 Large Communities for `epoch` (two FRR traps):**
  1. **FRR JSON omission:** `show bgp ipv6 flowspec json` omits Large Communities, forcing callers onto the much heavier `show bgp ipv6 flowspec detail json` output on every reconcile.
  2. **BGP best-path suppression:** Because Large Communities are path attributes rather than part of the NLRI key, putting `epoch` in a Large Community lets BGP best-path selection (e.g., lower router-ID relay during spillover convergence) overwrite or suppress a newer epoch behind an older epoch arriving from the same NLRI. Keeping `epoch` **inside the NLRI** (`dstp` + `pktlen`) guarantees every epoch is a distinct prefix in FRR's RIB.

| `svc` (`dstp & 1`) | `state` (`proto`) | `dst` (T=1, 128 b) | `src` (T=2, 128 b) | `dstp` (T=5, u16) | `srcp` (T=6, u16) | `pktlen` (T=10, u16) |
| --- | --- | --- | --- | --- | --- | --- |
| `0` (`HOST_CAPACITY`) | `2` (`READY`) | `host_v6` | `host_v6` | `0` | `alloc_mem_16m` | `alloc_cpu_pct` |
| `0` (`HOST_CAPACITY`) | `3` (`STOPPED`) | `host_v6` | `host_v6` | `0` | `0` | `0` |
| `1` (`POD_RECORD`) | `1` (`ELIGIBLE`), `3` (`STOPPED`) | `pod_v6` | `origin_host_v6` | `1` | `0` | `0` |
| `1` (`POD_RECORD`) | `2` (`READY`), `4` (`VETOED`), `5` (`CLAIM_INTENT`), `6` (`OWNED_RUNNING`), `7` (`OWNED_PAUSED`), `9` (`WAKING`), `10` (`RELEASED`) | `pod_v6` | `origin_host_v6` | `((e >> 16) << 1) \| 1` | `owner_slot` (`0..3170`) | `e & 0xFFFF` |
| `1` (`POD_RECORD`) | `8` (`CLAIM_GRANT`) | `pod_v6` (bundle root) | `anchor_v6 ∈ T_0` | `((e >> 16) << 1) \| 1` | `granted_slot` (`0..3170`) | `e & 0xFFFF` |
| `1` (`POD_RECORD`) | `11` (`SPLIT_VOID`) | `pod_v6` (bundle root) | `anchor_v6 ∈ T_0` | `((e >> 16) << 1) \| 1` | `0` | `e & 0xFFFF` |

*(Existing RFC 8092 namespaces `4294967295:133:{1,2,3}` for local valley-free spillover and `4294967295:196:10` for lazy wake VIPs remain unchanged; no new Large Community namespace or `send-community large` change is needed.)*

### 3.3 Eliminating the `parse_frr_vtysh_stream` Deduplication Collision (`v0.3.9` `31e2441`, `pod-mesh-ctl:1939, 1965–1973`)

In `v0.3.9` (`31e2441`), `parse_frr_vtysh_stream` drops `srcp` and `pktlen` from its dictionary key:

```python
# v0.3.9 BUG (31e2441, pod-mesh-ctl:1965) — drops newer epoch if FRR JSON lists stale entry last!
key = (dst, src, svc, state)
rules_by_key[key] = FlowSpecRule(dst=dst, src=src, state=state, svc=svc, mem_16m=mem16, cpu_pct=cpu)
```

During any epoch transition (`CLAIM_GRANT(s1, e1)` → `CLAIM_GRANT(s2, e2)`, or `RELEASED(e1)` / `OWNED_RUNNING(e2)`), both NLRIs briefly coexist in FRR's RIB while announce and withdraw propagate asynchronously. Keying by `(dst, src, svc, state)` lets the stale entry overwrite the newer one before `_index_safi_rib`'s epoch check (`v0.3.9` `pod-mesh-ctl:2447`) ever executes.

**v0.4 Fix (`parse_frr_vtysh_stream` `2412–2483`, `_index_safi_rib_v04` `3979–4120`):**
1. **Encode `epoch` inside the NLRI** (`dstp[15:1]` + `pktlen`) so BGP treats distinct epochs as distinct prefixes (preventing best-path suppression across spillover relays and premature attribute clobbering).
2. **Key `rules_by_key` by the full NLRI tuple:**
   ```python
   # v0.4 FIX — preserves coexisting epochs/slots verbatim for _index_safi_rib_v04
   svc = ServiceKind(dstp & 1)
   epoch_hi = (dstp >> 1) if svc == ServiceKind.POD_RECORD else 0
   key = (dst, src, svc, state, epoch_hi, srcp, pktlen)
   ```
3. **Order-independent monotonic reduction in `_index_safi_rib_v04` (`pod-mesh-ctl:3979–4120`):** For each `(dst, src, state)`, select the entry with the strictly highest `epoch` (for `CLAIM_GRANT`, tie-break on lower `slot`; never dependent on FRR JSON array order).

---

## 4. Rejected Alternative: Why Timer-Free / L7 External Fencing (Option B) Was Dropped

During v0.4 exploration, a second design (**Option B**: zero physical timers using a 3-anchor vector clock `(c0, c1, c2)` in RFC 8092 Large Communities + external dataplane/L7 fencing tokens on ToR switches and storage/API backends) was evaluated and **formally dropped** for production:

- **Application-level cluster awareness is unworkable in production:** Eliminating the final fencing timer requires *every* side-effecting boundary (ToR VIP policy via `LOCAL_PREF`/inverted `MED`, storage reservations, HTTP/gRPC services) to understand and enforce monotonic epoch fencing tokens. Unmodified containers and general-purpose workloads cannot guarantee this.
- **Higher FRR & operational complexity:** Option B required `neighbor <pg> send-community large` across every peering, forced `show bgp ipv6 flowspec detail json` parsing (`117 B` UPDATEs with 5 Large Communities), and risked BGP best-path suppression if epochs were carried outside the NLRI.
- **Zero-L7 ideas retained inside Option A (`PodMeshV04Hybrid.tla` & `PodMeshV04MultiPod.tla`):**
  1. Strict `Bug #3` immunity across drain/evict within the boot (never re-promoting at `<=` a previously released/owned epoch), combined with per-boot `BOOT_COOLDOWN = TAKEOVER_HOLD` across stateless host reboots.
  2. Clean `RELEASED(e)` emission from *all* non-`STOPPED` phases (`PAUSED`, `WAKING`, `RUNNING`, `READY`) plus stale `RELEASED(e_old)` garbage collection.
  3. Order-independent monotonic highest-epoch grant retention at every observer.

---

## 5. How to Run TLC & Adversarial Negative-Boundary Tests

### Prerequisites

- **Java**: OpenJDK 21+ (verified on OpenJDK `21.0.13.0.3`, 64-bit Server VM)
- **`tla2tools.jar`**: `~/.local/share/tla/tla2tools.jar` (`tlaplus/tlaplus` `v1.8.0`, TLC2 `2026.12.16.022133`, SANY2 `2.2`)
- **Runner**: [`../run-tlc.sh`](../run-tlc.sh) (supports `--dir`, `\* SPEC:` matching, isolated temp metadirs, `-cleanup`, and fail-fast exit codes)

### Passing Verification Suite (8 Configs: 5 `PodMeshV04Hybrid.tla` + 3 `PodMeshV04MultiPod.tla`)

```bash
cd systemd-pod/tla

# 1. Single-pod stateless causal BGP suite (PodMeshV04Hybrid.tla, 5 configs)
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_Safety.cfg          -- -coverage 1  # Option 3b default (GRANT_PIN_GRACE=0, BOOT_COOLDOWN=3)
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_Liveness.cfg        -- -coverage 1  # Option 3b default + 4 Eventually* (no CONSTRAINT)
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_PinGrace.cfg        -- -coverage 1  # Option 3a optional (GRANT_PIN_GRACE=1, DETECT_LAG=1, HOLD=BOOT_COOLDOWN=4)
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_Split3.cfg          -- -coverage 1  # Cold-boot 3-way split & 0 ms SPLIT_VOID(1)
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_StatelessReboot.cfg -- -coverage 1  # 2 stateless anchor reboots, DETECT_LAG=1, BOOT_COOLDOWN=4, adoption + epoch-reset resilience

# 2. Multi-pod Conflicts=, capacity, spoke release & fencing suite (PodMeshV04MultiPod.tla, 3 configs)
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04MultiPod.tla v04/MC_V04MultiPod_ConflictsLiveness.cfg -- -coverage 1  # 3 anchors, Conflicts= pair, ASYNC_BOOT, MAX_DRAINS=1
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04MultiPod.tla v04/MC_V04MultiPod_CapacitySpoke.cfg     -- -coverage 1  # 4 nodes (spoke 4), tight capacity, jitter non-eviction, MAX_DRAINS=1
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04MultiPod.tla v04/MC_V04MultiPod_FaultFencing.cfg      -- -coverage 1  # 3 anchors, Conflicts= + tight capacity, crash + partition fencing

# Or run all 8 passing configs in tla/v04/ at once (skips subdirectories like adversarial/)
./run-tlc.sh --dir v04 --all
```

*(Syntax check only: `./run-tlc.sh --dir v04 --all --sany-only`.)*

### Adversarial Negative-Boundary Tests (Expected TLC Failures, 7 Configs)

Configs in [`adversarial/`](adversarial/) deliberately violate minimal timing bounds or ablate individual v0.4.2 fixes and **MUST exit non-zero (`EXIT=11` deadlock or `EXIT=12` safety invariant violation)** — proving each safety and liveness invariant is sharp and non-vacuous:

```bash
cd systemd-pod/tla

# PodMeshV04Hybrid.tla timing-boundary proofs (3 configs; all MUST fail AtMostOneRunningOwner, EXIT=12)
./run-tlc.sh v04/PodMeshV04Hybrid.tla v04/adversarial/Neg_V04Hybrid_ShortHoldSplitBrain.cfg
./run-tlc.sh v04/PodMeshV04Hybrid.tla v04/adversarial/Neg_V04Hybrid_LagBreaksHoldSplitBrain.cfg
./run-tlc.sh v04/PodMeshV04Hybrid.tla v04/adversarial/Neg_V04Hybrid_ShortBootCooldownSplitBrain.cfg

# PodMeshV04MultiPod.tla multi-pod ablation & Trap A boundary proofs (4 configs)
./run-tlc.sh v04/PodMeshV04MultiPod.tla v04/adversarial/Neg_V04MultiPod_V041ConflictsDeadlock.cfg       # EXIT=11 (deadlock)
./run-tlc.sh v04/PodMeshV04MultiPod.tla v04/adversarial/Neg_V04MultiPod_PreventiveOnlyAsyncDeadlock.cfg # EXIT=11 (deadlock)
./run-tlc.sh v04/PodMeshV04MultiPod.tla v04/adversarial/Neg_V04MultiPod_V041PromoteCapacityBug.cfg      # EXIT=12 (CapacityRespected)
./run-tlc.sh v04/PodMeshV04MultiPod.tla v04/adversarial/Neg_V04MultiPod_AnchorZeroMsRevokeSplitBrain.cfg # EXIT=12 (AtMostOneRunningOwnerPerPod)
```

---

## 6. Exhaustive TLC Verification Results

### 6.1 Single-Pod Stateless Suite (`PodMeshV04Hybrid.tla`, 5 Configs)

Verified with SANY + exhaustive TLC (`--workers 4 --heap 3g -- -coverage 1`) on `PodMeshV04Hybrid.tla` (`1,415` lines, unchanged from `v0.4.1`) — **5/5 configs PASSED exhaustively (`EXIT=0`, `5,314,631` total states generated / `789,143` distinct states, 0 errors, 0 deadlocks)**:

| Configuration | Role / Key Parameters | Properties Verified | States Generated | Distinct States | Depth | Key Coverage / Runtime | Result |
| --- | --- | --- | ---: | ---: | ---: | --- | --- |
| [`MC_V04Hybrid_Safety.cfg`](MC_V04Hybrid_Safety.cfg) | Option 3b default (`GRANT_PIN_GRACE=0`), `DETECT_LAG=0, LEASE=1, FENCE=1, HOLD=BOOT_COOLDOWN=3`, `sleep`, `MAX_CRASHES=1`, `MAX_LAZY_CYCLES=1`, `MAX_EPOCH=3`, `ALLOW_PARTIAL_EOR=FALSE`, `EpochConstraint` | 5 invariants + 2 action props (`SingleGrantPerAnchorPerBootEpoch`, `CausalAutoUnevictOnlyOnNewerReadyOrPausedEvict`) | 652,647 | 111,625 | 42 | `AnchorDoAdoptActiveOwner 8,249`, `bootCooldown` arm `44` / dec `6,376`, `AnchorDoEor 569:1,184`, `CausalAutoUnevict 1,530:7,056`, `QuiescentDone 0:590` (`46s`) | **PASS** (`EXIT=0`) |
| [`MC_V04Hybrid_Liveness.cfg`](MC_V04Hybrid_Liveness.cfg) | Option 3b default (`GRANT_PIN_GRACE=0`), `HOLD=BOOT_COOLDOWN=3`, `sleep`, `MAX_CRASHES=1`, `MAX_LAZY_CYCLES=0`, `MAX_EPOCH=3`, **no `CONSTRAINT`** | 5 invariants + 2 action props + 4 `Eventually*` (`EventuallyOwned`, `EventuallyConvergedSingleOwner`, `EventuallyStableOwnership`, `EventuallyAutoUnevicts`) | 326,890 | 55,935 | 34 | `AnchorDoAdoptActiveOwner 4,132`, `bootCooldown` arm `22` / dec `3,188`, `AnchorDoEor 291:592`, `CausalAutoUnevict 774:3,528`, `QuiescentDone 0:295` (`3m59s`) | **PASS** (`EXIT=0`) |
| [`MC_V04Hybrid_PinGrace.cfg`](MC_V04Hybrid_PinGrace.cfg) | Option 3a optional (`GRANT_PIN_GRACE=1`), `DETECT_LAG=1, LEASE=1, FENCE=1, HOLD=BOOT_COOLDOWN=4`, `ALLOW_LINK_PARTITION=TRUE`, `MAX_CRASHES=0`, `MAX_EPOCH=3`, `EpochConstraint` | 5 invariants (incl. `AtMostOneMajorityPerEpoch`) + `SingleGrantPerAnchorPerBootEpoch` | 1,059,679 | 148,827 | 66 | `AnchorDoAdoptActiveOwner 1,862`, `PartitionLink 12:12`, `AnchorDoClear 43,249`, `AnchorDoWithdraw 18,464`, `QuiescentDone 0:467` (`1m13s`) | **PASS** (`EXIT=0`) |
| [`MC_V04Hybrid_Split3.cfg`](MC_V04Hybrid_Split3.cfg) | Cold-boot 3-way split (`INIT_SPLIT3=TRUE`, `InstalledOn=Anchors={1,2,3}`, `HOLD=BOOT_COOLDOWN=3`, `MAX_CRASHES=0`, `MAX_EPOCH=2`, `ASYNC_BOOT=TRUE`) | 4 invariants (incl. `AtMostOneMajorityPerEpoch`) + `SingleGrantPerAnchorPerBootEpoch` + 3 `Eventually*` | 848,697 | 64,979 | 16 | `AnchorDoSplit3 2,116`, `AnchorDoAdoptActiveOwner 7,059`, `Tick = 0:0` (**0 ms** `SPLIT_VOID(1)`), `QuiescentDone 0:30` (`3m15s`) | **PASS** (`EXIT=0`) |
| [`MC_V04Hybrid_StatelessReboot.cfg`](MC_V04Hybrid_StatelessReboot.cfg) | Stateless multi-reboot (`MAX_CRASHES=2`, `MAX_PARTITIONS=1`, `MAX_EVICTS=1`, `MAX_TOTAL_FAULTS=2`, `DETECT_LAG=1, LEASE=1, FENCE=1, HOLD=BOOT_COOLDOWN=4`, `sleep`, `StatelessRebootConstraint`) | 5 invariants + 2 action props (`SingleGrantPerAnchorPerBootEpoch`, `CausalAutoUnevictOnlyOnNewerReadyOrPausedEvict`) | 2,426,718 | 407,777 | 58 | `AnchorDoAdoptActiveOwner 20,404`, `HostCrash 442:1,825`, `HostRecover 2,173:2,985`, `bootCooldown` dec `174,122`, `AnchorDoEor 10,562:24,434`, `AnchorDoEorFallback 115:148`, `Yield` stale-self `9,008`, `CausalAutoUnevict 769:3,528`, `QuiescentDone 0:2,781` (`3m00s`) | **PASS** (`EXIT=0`) |

- **Union action coverage (`PodMeshV04Hybrid.tla`):** **27/27 top-level actions** (`Init` + 26 `Next` disjuncts, including both `AnchorDoEorPeer` and `AnchorDoEorFallback`) and **7/7 `AnchorDo*` sub-actions** (`AnchorDoAdoptActiveOwner 41,706`, `AnchorDoRestore 72,010`, `AnchorDoSplit3 2,116`, `AnchorDoWithdraw 24,428`, `AnchorDoClear 45,037`, `AnchorDoGrant 364,441`, `AnchorDoSameSlotUpgrade 2,549`) exercised across the 5 configs — **0 dead actions**.
- **Unweakened & non-vacuous invariants:** `AtMostOneRunningOwner` (`212,992` active-owner RHS evals) and `AtMostOneExclusiveOwner` (`307,700` non-stopped RHS evals) remain completely unweakened; `bootCooldown` armed `3,051×` and decremented `183,686×` (including while `~RawQuorum`); `CausalAutoUnevictOnlyOnNewerReadyOrPausedEvict` evaluated non-vacuously across `14,112` `CausalAutoUnevict` transitions; `AtMostOneMajorityPerEpoch` (`PodMeshV04Hybrid.tla:1358–1362`) gains cross-trace force in non-reboot configs (`PinGrace`, `Split3`, `MAX_CRASHES=0`) via conjunction with `SingleGrantPerAnchorPerBootEpoch` (`1374–1382`).

### 6.2 Multi-Pod Suite (`PodMeshV04MultiPod.tla`, `v0.4.2`, 3 Configs)

Verified with SANY + exhaustive TLC (`--workers 4 --heap 3g -- -coverage 1`) on `PodMeshV04MultiPod.tla` (`1,608` lines, self-contained `EXTENDS Integers, FiniteSets`, embedding exact `HostBetter`/`BestHost` fractional headroom from `PodMeshCommon.tla` and aligned 1-to-1 with `pod-mesh-ctl`, `7,662` lines) — **3/3 configs PASSED exhaustively (`EXIT=0`, `241,957` total states generated / `35,518` distinct states, 0 errors, 0 deadlocks, full `EventuallyBothPodsOwned` liveness with `CHECK_DEADLOCK TRUE` and no `CONSTRAINT`)**:

| Configuration | Role / Key Parameters | Properties Verified | States Generated | Distinct States | Depth | Key Coverage / Runtime | Result |
| --- | --- | --- | ---: | ---: | ---: | --- | --- |
| [`MC_V04MultiPod_ConflictsLiveness.cfg`](MC_V04MultiPod_ConflictsLiveness.cfg) | 3 anchors (`host 3 = hs-02` highest headroom `maxMem=4` vs `3`), symmetric `Conflicts=` pair (`1 <-> 2`), `ASYNC_BOOT=TRUE`, `SYNC_WAVE_BOOT=TRUE` (async per-observer post-drain), `MAX_EPOCH=3`, `MAX_DRAINS=1` | 6 invariants (`TypeOK`, `AtMostOneRunningOwnerPerPod`, `AtMostOneExclusiveOwnerPerPod`, `AntiAffinityRespected`, `CapacityRespected`, `EligibilityRespected`) + `SingleGrantPerAnchorPerBootEpochPerPod` + `EventuallyBothPodsOwned` | 87,649 | 10,019 | 39 | Preventive Pass-2 reserve + grantee reactive `RELEASED(e)` `130` + `DrainNode`/`UndrainNode` (`30s`) | **PASS** (`EXIT=0`) |
| [`MC_V04MultiPod_CapacitySpoke.cfg`](MC_V04MultiPod_CapacitySpoke.cfg) | 4 nodes (`anchors={1,2,3}`, non-anchor `spoke 4 = hs-04` highest headroom `maxMem=4` vs `3`, `InstalledOn={1,2,4}` so anchor `3` is a pure voting anchor), `PodConflicts={}`, tight memory (`PodMem=3` each), `ASYNC_BOOT=TRUE`, `ALLOW_CAPACITY_JITTER=TRUE` (`4 -> 2 < 3`), `MAX_DRAINS=1`, `MAX_JITTER=1`, `MAX_TOTAL_FAULTS=1` | 6 invariants (non-vacuous `EligibilityRespected`) + `SingleGrantPerAnchorPerBootEpochPerPod` + `PromoteRespectsCapacity` + `RunningPodNeverKilledByJitter` + `EventuallyBothPodsOwned` | 121,515 | 20,741 | 38 | `AnnounceEligible 49:150`, spoke reactive `RELEASED(e)` `70`, `CapacityJitter 14:28`, `CapacityRestore 14:14`, `BgpSyncHost 0:168`, `BgpSyncOnePeer 0:168`, `DrainNode 28:28`, `UndrainNode 84:84`, `QuiescentDone 0:180` (`1m01s`) | **PASS** (`EXIT=0`) |
| [`MC_V04MultiPod_FaultFencing.cfg`](MC_V04MultiPod_FaultFencing.cfg) | 3 anchors (`host 3` highest headroom), symmetric `Conflicts=` + tight memory (`PodMem=3`, `HostMaxMem=<<3,3,4>>`), `DETECT_LAG=0, LEASE=1, FENCE=1, HOLD=BOOT_COOLDOWN=3`, `SYNC_WAVE_BOOT=FALSE`, `MAX_CRASHES=1`, `MAX_PARTITIONS=1`, `MAX_TOTAL_FAULTS=1` | 6 invariants + `SingleGrantPerAnchorPerBootEpochPerPod` + `EventuallyBothPodsOwned` | 32,793 | 4,758 | 37 | `HostCrash 3:3`, `HostRecover 3:3`, `AnchorDoEor 3:6`, `PartitionIsolate 3:3`, `HealNetwork 4:4`, `ReconcileStartFence 33:60`, `FinishFence 68:98`, `Tick 220:694`, `QuiescentDone 0:18` (`16s`) | **PASS** (`EXIT=0`) |

- **Union action coverage (`PodMeshV04MultiPod.tla`):** **20/20 top-level actions** (`Init` + 19 `Next` disjuncts: `AnnounceEligible`, `ReconcileNode`, `PodStartComplete`, `ReconcileStartFence`, `FinishFence`, `AnchorDoEor`, `BgpSyncObserver`, `BgpSyncHost`, `BgpSyncOnePeer`, `DrainNode`, `UndrainNode`, `CapacityJitter`, `CapacityRestore`, `PartitionIsolate`, `HealNetwork`, `HostCrash`, `HostRecover`, `Tick`, `QuiescentDone`) exercised across the 3 configs — **0 dead actions**.
- **Independent reactive-only sanity proof:** Running `MC_V04MultiPod_ConflictsLiveness.cfg` with `FIX_PREVENTIVE_RESERVE=FALSE, FIX_REACTIVE_RELEASE=TRUE` (`MAX_DRAINS=0`) passes exhaustively (`228,172` states generated / `22,243` distinct, depth `27`, `51s`, `EXIT=0`), confirming that grantee-side reactive `RELEASED(e)` alone ensures liveness without deadlock, while preventive Pass-2 reservation eliminates wasted churn epochs and cuts the state space by more than 2.5×.

### 6.3 Modelling Scope & Assumptions (Audit Notes)

1. **`GrantRevokeUnseen` & `PeerHelloUnseen` (`PodMeshV04Hybrid.tla:1163–1179`, `PodMeshV04MultiPod.tla:1415–1427`)**: `GrantRevokeUnseen` blocks `Tick` until reachable anchor grant withdrawals reach live owners/active claimants (equivalent to folding `DETECT_LAG` into `StopDeadline`); `PeerHelloUnseen` delivers initial BGP hellos from unpartitioned reachable peers within 1 tick once a rebooted anchor reaches `AnchorVotingReady`, preserving the full 0-tick 1-peer EOR voting window without allowing unbounded blindness across ticks.
2. **`ClearUnreachableRib` (`PodMeshV04Hybrid.tla:1009–1012`, `PodMeshV04MultiPod.tla:1233–1239`)**: clears unreachable peers at `t=0` (detection delay is modelled explicitly via `DETECT_LAG`, set to `1` in `PinGrace` and `StatelessReboot`, and `0` in `Safety`/`Liveness`/`FaultFencing`).
3. **`AnchorDoEor` & `ALLOW_PARTIAL_EOR` (`PodMeshV04Hybrid.tla:480–512`)**: gating `AnchorDoEor` on `bootCooldown[a] = 0` is sound partial-order reduction (`AnchorVotingReady` already requires `bootCooldown[a] = 0` and `BgpSyncObserver` delivers RIB updates during cooldown). The 5 single-pod exhaustive configs set `ALLOW_PARTIAL_EOR=FALSE`, while unpartitioned partial EOR (`ALLOW_PARTIAL_EOR=TRUE`) is stress-tested across `80,000` multi-fault 4-node spoke traces / `7.84M` states in §7.2.
4. **Constraints & multi-pod POR**: in `PodMeshV04Hybrid.tla`, `Safety` and `PinGrace` bound epochs via `EpochConstraint`, `StatelessReboot` adds `~(evictCount > 0 /\ TotalFaults > 1)`, and `Liveness` runs with **no `CONSTRAINT`**. In `PodMeshV04MultiPod.tla`, all 3 passing configs run with **no `CONSTRAINT`** and `CHECK_DEADLOCK TRUE`: `PodStartComplete` waits for peer `OWNED_RUNNING` echo (preserving the full pre-echo `PH_STARTING` Trap-A window while avoiding redundant `4×` post-echo phase interleavings), `SYNC_WAVE_BOOT=TRUE` coalesces unfaulted cold-boot sync waves in `ConflictsLiveness` and `CapacitySpoke` while running full per-observer async sync post-fault (and `FaultFencing` plus all 4 negative configs run with `SYNC_WAVE_BOOT=FALSE`), and `BgpSyncHost`/`BgpSyncOnePeer` activate during static-pod capacity jitter windows.
5. **Node count, fault timing & minor sound over-approximations**: all 5 `PodMeshV04Hybrid.tla` exhaustive configs use `Nodes={1,2,3}` and `FAULTS_AFTER_OWNED=TRUE` (4-node spoke + `FAULTS_AFTER_OWNED=FALSE` + `ALLOW_PARTIAL_EOR=TRUE` multi-fault chaos is covered in §7.2 and §7.3; 4-node multi-pod spoke is exhaustively verified in `MC_V04MultiPod_CapacitySpoke.cfg`).

---

## 7. Adversarial Stress-Test, Negative-Boundary & Targeted Property Results

Verified across `PodMeshV04Hybrid.tla` and `PodMeshV04MultiPod.tla`: all **7/7** negative-boundary configs fail cleanly on their exact expected properties (`EXIT=11`/`EXIT=12`), all **3/3** targeted `PodMeshV04Hybrid.tla` exhaustive probes **PASS (`EXIT=0`)**, and the `80,000`-trace / `7,839,255`-state 4-node spoke multi-fault simulation passes with **0 split-brains, 0 errors, and 0 deadlocks**:

### 7.1 Negative-Boundary Counterexamples (Expected `FAIL`, 7 Configs)

| Config (`adversarial/`) | Minimal Assumption / Fix Ablated | Violated Property | Trace Length | States Gen / Distinct | Runtime | Verdict |
| --- | --- | --- | ---: | --- | ---: | --- |
| [`Neg_V04Hybrid_ShortHoldSplitBrain.cfg`](adversarial/Neg_V04Hybrid_ShortHoldSplitBrain.cfg) | `DETECT_LAG(0) + LEASE(1) + FENCE(1) == TAKEOVER_HOLD(2)` (`BOOT_COOLDOWN=2, MAX_CRASHES=0`) | `AtMostOneRunningOwner` (`<<"FENCING","STARTING","STOPPED">>`, epochs `<<1,2,0>>`) | 22 states | 14,126 / 3,501 | 5s | **EXPECTED FAIL** (exit 12) |
| [`Neg_V04Hybrid_LagBreaksHoldSplitBrain.cfg`](adversarial/Neg_V04Hybrid_LagBreaksHoldSplitBrain.cfg) | Naive `LEASE+FENCE(2) < HOLD(3)` holds, full `DETECT_LAG(1)+LEASE(1)+FENCE(1) == HOLD(3)` fails (`BOOT_COOLDOWN=3, MAX_CRASHES=0`) | `AtMostOneRunningOwner` (`<<"FENCING","STARTING","STOPPED">>`, epochs `<<1,2,0>>`) | 23 states | 14,852 / 3,746 | 3s | **EXPECTED FAIL** (exit 12) |
| [`Neg_V04Hybrid_ShortBootCooldownSplitBrain.cfg`](adversarial/Neg_V04Hybrid_ShortBootCooldownSplitBrain.cfg) | Normal fencing **VALID** (`DETECT_LAG(1)+LEASE(1)+FENCE(1)=3 < HOLD(4)`), exact stateless boundary `BOOT_COOLDOWN=3` (`MAX_PARTITIONS=1, MAX_CRASHES=1, MAX_TOTAL_FAULTS=2`) | **Same-epoch `e=1`** `AtMostOneRunningOwner` split-brain after single partition + single anchor reboot (`<<"FENCING","STARTING","STOPPED">>`, epochs `<<1,1,0>>`) | 26 states | 55,669 / 15,691 | 7s | **EXPECTED FAIL** (exit 12) |
| [`Neg_V04MultiPod_V041ConflictsDeadlock.cfg`](adversarial/Neg_V04MultiPod_V041ConflictsDeadlock.cfg) | `FIX_PREVENTIVE_RESERVE=FALSE, FIX_REACTIVE_RELEASE=FALSE` (`v0.4.1` `Conflicts=` behaviour, `ASYNC_BOOT=FALSE`, `0` faults) | **Deadlock** (`pod 1` running on host `3`, `pod 2` permanently wedged on unreleased epoch-1 self-grant) | 12 states | 119,859 / 19,899 | 9s | **EXPECTED FAIL** (exit 11) |
| [`Neg_V04MultiPod_PreventiveOnlyAsyncDeadlock.cfg`](adversarial/Neg_V04MultiPod_PreventiveOnlyAsyncDeadlock.cfg) | `FIX_PREVENTIVE_RESERVE=TRUE, FIX_REACTIVE_RELEASE=FALSE, ASYNC_BOOT=TRUE` (proves preventive Pass-2 reservation alone is insufficient under async cross-pod `ELIGIBLE` arrival) | **Deadlock** (`pod 1` arrives after `pod 2` self-grant on host `3`, promotes `pod 1`, and permanently wedges `pod 2`) | 13 states | 139,946 / 22,855 | 12s | **EXPECTED FAIL** (exit 11) |
| [`Neg_V04MultiPod_V041PromoteCapacityBug.cfg`](adversarial/Neg_V04MultiPod_V041PromoteCapacityBug.cfg) | `FIX_PROMOTE_CAPACITY_GUARD=FALSE` (`PodConflicts={}`, `PodMem=3` each vs `HostMaxMem[3]=4`) | `CapacityRespected` (host `3` promotes both `pod 1` and `pod 2`, overcommitting memory `6 > 4`) | 9 states | 6,663 / 1,324 | 4s | **EXPECTED FAIL** (exit 12) |
| [`Neg_V04MultiPod_AnchorZeroMsRevokeSplitBrain.cfg`](adversarial/Neg_V04MultiPod_AnchorZeroMsRevokeSplitBrain.cfg) | `UNSAFE_ANCHOR_ZERO_MS_REVOKE=TRUE` (Trap A: 0 ms anchor revocation on `Conflicts=`/capacity loss with `ALLOW_CAPACITY_JITTER=TRUE`, `FAULTS_AFTER_OWNED=FALSE`) | `AtMostOneRunningOwnerPerPod` (anchors revoke un-echoed `PH_STARTING` grant at 0 ms and elect a second simultaneous runner on `pod 2` at epoch `2`) | 13 states | 72,989 / 10,769 | 6s | **EXPECTED FAIL** (exit 12) |

*(**Sharpness positive controls:** raising `BOOT_COOLDOWN` from `3` to `4` (`= TAKEOVER_HOLD`) on `Neg_V04Hybrid_ShortBootCooldownSplitBrain.cfg` passes exhaustively with `EXIT=0`; setting `UNSAFE_ANCHOR_ZERO_MS_REVOKE=FALSE` on `Neg_V04MultiPod_AnchorZeroMsRevokeSplitBrain.cfg` checks `3,387,735` states / `337,252` distinct through depth `21` with **0 errors**, confirming 0 ms anchor revocation is the sole cause of the Trap A split-brain.)*

### 7.2 Multi-Fault 4-Node Spoke Simulation (`CHECK_DEADLOCK TRUE`)

Run on `PodMeshV04Hybrid.tla` (`Nodes={1,2,3,4}`, `Anchors={1,2,3}`, `InstalledOn={1,2,4}`, `PodStartup="sleep"`, `DETECT_LAG=1, LEASE=1, FENCE=1, HOLD=BOOT_COOLDOWN=4, GRANT_PIN_GRACE=1`, `MAX_EPOCH=12`, `MAX_CRASHES=4`, `MAX_PARTITIONS=2`, `MAX_EVICTS=2`, `MAX_DRAINS=1`, `MAX_TOTAL_FAULTS=6`, `MAX_LAZY_CYCLES=1`, `FAULTS_AFTER_OWNED=FALSE`, `ALLOW_LINK_PARTITION=TRUE`, `ALLOW_PARTIAL_EOR=TRUE`, `CHECK_DEADLOCK TRUE`), verifying `TypeOK`, `AtMostOneRunningOwner`, `AtMostOneExclusiveOwner`, `DrainedHostAcquiresNoNewPods`, `NoRunningWithoutQuorumAfterLease`, `SingleGrantPerAnchorPerBootEpoch`, and `CausalAutoUnevictOnlyOnNewerReadyOrPausedEvict`:

| Stress Run | Topology & Parameters | Traces | States Checked | Runtime | Verdict |
| --- | --- | ---: | ---: | ---: | --- |
| `v0.4.1` 4-node multi-fault storm (`-workers 4 -simulate num=20000 -depth 65`) | `Nodes={1,2,3,4}`, `Anchors={1,2,3}`, `InstalledOn={1,2,4}`, `sleep`, `MAX_CRASHES=4, MAX_PARTITIONS=2, MAX_EVICTS=2, MAX_DRAINS=1, MAX_TOTAL_FAULTS=6`, `PIN=1`, `ALLOW_LINK_PARTITION=TRUE`, `ALLOW_PARTIAL_EOR=TRUE`, `FAULTS_AFTER_OWNED=FALSE`, `CHECK_DEADLOCK TRUE` | 80,000 *(20k/worker)* | 7,839,255 | 5m04s | **PASS** (0 split-brains / 0 deadlocks) |

*(Prior `v0.4.0` baseline also passed an 8-suite 4-node spoke matrix across `75,000` traces / `7,392,173` states covering `active`/`sleep`, `PIN=0/1/2`, `ASYNC_BOOT=TRUE`, and `Anchors={2,3,4}` with 0 errors and 0 deadlocks.)*

### 7.3 Targeted Exhaustive Verification Probes (`PodMeshV04Hybrid.tla`)

Dedicated exhaustive TLC proofs extending `PodMeshV04Hybrid.tla` verify rolling-reboot continuity, 3-anchor epoch-reset recovery, and strict causal `auto-unevict` soundness:

| Targeted Exhaustive Probe | Verified Property & Behaviour | States Gen / Distinct | Depth | Runtime | Verdict |
| --- | --- | --- | ---: | ---: | --- |
| **Rolling-reboot grant adoption** (`3-of-3` on Host `1` → `A2` crash/reboot & cooldown+EOR → `A2` adopts `(1,1)` → `A3` crash/reboot & adopts `(1,1)`) | `HealthyOwnerNeverFences` (`localPhase[1] = PH_READY /\ localEpoch[1] = 1 /\ quorumActive[1] /\ leaseElapsed[1] = 0`) and `EventuallyBothRollingRebootsComplete` hold across all interleavings — healthy Host `1` never fences or loses lease | 3,519 / 740 | 40 | 3s | **PASS** (`EXIT=0`) |
| **Simultaneous 3-anchor amnesia + partitioned evicted spoke** (`Nodes={1,2,3,4}`, `Anchors={2,3,4}`, `InstalledOn={1,2}`) | Spoke `1` evicted at `e=1` (`evictWasOwner=TRUE`) & isolated; all 3 anchors `{2,3,4}` crash/reboot simultaneously, resetting epochs to `1` and electing `A2` at `PH_READY(1)` with `3-of-3` grants; after `HealNetwork`, `EventuallyAutoUnevicts` passes and stale `RELEASED(1)` is GC'd (`advOwn[1][3] = 0`) | 225,957 / 37,039 | 48 | 1m32s | **PASS** (`EXIT=0`) |
| **Standby non-owner eviction & ghost non-premature `auto-unevict`** (`Nodes={1,2,3}`, `InstalledOn={1,2}`, `sleep`, `MAX_CRASHES=1`, `MAX_EVICTS=1`) | Ghost property `NeverPrematureAutoUnevict` confirms `CausalAutoUnevict` never triggers prematurely on stale pre-eviction `W_READY` or on same-epoch standby non-owner evictions (`evictWasOwner=FALSE`), only after genuine post-eviction takeover | 936,493 / 178,609 | 55 | 40s | **PASS** (`EXIT=0`) |

### 7.4 Real Issues Caught & Resolved During v0.4 Adversarial & Multi-Pod Audits

1. **Non-transitive `PartitionLink(1,2)` bridge split-brain (`#33`)**: early Option A let an isolated owner keep `RawQuorum=TRUE` via bridge anchor `3` while `2` and `3` promoted epoch `2` — resolved by grant-backed 2-of-3 `LeaseQuorum(n)`.
2. **Missing `NO_GRT` withdrawal propagation (`#51` #1)**: `BgpSyncGrant` failed to clear withdrawn grants (`advGrt = NO_GRT`), causing State-38/State-31 deadlocks and a `TwoWaySplitObserved` split-brain window — resolved in `BgpSyncObserver`.
3. **4-node spoke runtime exception (`#51` #2)**: early `ClaimPod` evaluated `eorSynced[4]` via `n \notin Anchors \/ eorSynced[n]` — resolved with `n \in Anchors => AnchorVotingReady(n)` (`PodMeshV04Hybrid.tla:678`).
4. **Stateless spec fidelity & timer-guard refinements (`#86`)**: guarded `AnchorReconcile` on `localPhase[a] # PH_FENCING` + `LeaseQuorum(a)` refresh, aligned `PinOverdue`/`Tick`/`PartitionSettled` pin guards to `~AnchorSeesActiveOwner /\ ~inHold`, and required `ribGrt[o][a][2] >= targetEp` in `GrantRevokeUnseen`.
5. **Multi-pod `Conflicts=` stale self-grant deadlock & `PromotePod` capacity guard (`v0.4.2`, `#115`–`#116`)**: without Pass-2 tentative reservation and grantee-side reactive `RELEASED(e)`, a highest-headroom host could self-grant two conflicting bundles across consecutive ticks, promote the higher-priority bundle, and permanently wedge the conflicting sibling at epoch `1` (`Neg_V04MultiPod_V041ConflictsDeadlock.cfg`); preventive reservation alone still deadlocks under async cross-pod `ELIGIBLE` arrival (`Neg_V04MultiPod_PreventiveOnlyAsyncDeadlock.cfg`); omitting memory/CPU checks on `PromotePod` allowed concurrent overcommit (`Neg_V04MultiPod_V041PromoteCapacityBug.cfg`); and naive 0 ms anchor revocation caused pre-echo split-brain (`Neg_V04MultiPod_AnchorZeroMsRevokeSplitBrain.cfg`). All four are closed in `v0.4.2` (§1.4, §6.2).

*(Historical note, pre-`#54`: prior to being dropped, Option B survived 2,524,248 simulation states / 40,000 traces with `ENFORCE_EXTERNAL_FENCE=TRUE`, and failed `AtMostOneEffectiveOwner` in 22 states with `ENFORCE_EXTERNAL_FENCE=FALSE` — confirming external fencing was strictly necessary without timers.)*

---

## 8. Related Documentation & Source References

- Ground-truth `v0.3.9` extraction & bug catalogue: [`../PROTOCOL_MODEL.md`](../PROTOCOL_MODEL.md)
- `v0.3.9` TLA+ suite & bug reproduction README: [`../README.md`](../README.md)
- Companion cluster documentation: [`../../docs/clustering-protocol.md`](../../docs/clustering-protocol.md) and [`../../docs/clustering.md`](../../docs/clustering.md)
- Primary production code (**`v0.4.2`**; §1.1 and §3.3 `v0.3.9` root-cause citations refer to commit `31e2441`):
  - `host/usr/lib/systemd/pod-mesh-ctl` (**7,662 lines**) — `DEFAULT_FANOUT_TRIADS` (`87`), `PodWireState` (`109–120`), `ReconcilerState` (`253–271`), `atomic_write_durable` (`369–393`), `mark_anchor_boot_ready` / `init_anchor_boot_cooldown` (`396–427`), `_read_v6_and_epoch` (`525–543`), `check_fencing_inequality` (`565–602`), `load_reconciler_state` / `save_reconciler_state` (`633–755`), `compute_spillover_topology` (`1220–1285`), `load_mesh_config` (`1313–1440`), `pack_pod_nlri_fields` / `unpack_safi133_fields` / `encode_safi133_nlri` (`1808–1868`), `build_bgp_open_and_keepalive` (`2048–2074`), `build_notify_packet` (`2117–2218`), `_fetch_bgpd_outputs` / `parse_frr_vtysh_stream` (`2361–2483`), `compute_reconcile_plan` (`2486–3976`: `anchor_voting_ready` `2537–2539`, Pass 1 stopping-fence reserve `2802–2812`, causal `auto-unevict` `2869–2925`, Pass 1 `leftover_ep` echo-window reserve `2931–2987`, `unrelease` GC `3038–3052`, `AnchorDoAdoptActiveOwner` `3113–3163`, `AnchorDoRestore` `3164–3174`, `self_can_host` `3196–3202`, `g_ineligible` & `AnchorDoWithdraw` `3265, 3317, 3373–3416`, `PromotePod` & reactive `not self_can_host` `RELEASED(e)` `3529–3588`, `my_claim_ep == 0` `stale_self` `3637–3653`, `ClaimPod` `3654–3700`, preventive Pass-2 reservation `3702–3763`, Pass 2b orphan sweep `3816–3944`, Pass 3 `3946–3968`), `_index_safi_rib_v04` (`3979–4120`), `_emit_spillover_route_maps` / `compose_frr_config` (`4359–4624`, `graceful-restart-disable` `4552`), `cmd_bootstrap` (`5138–5243`, `ReadWritePaths` `5205`), `_resolve_unit_v6` / `_parse_notify_target` / `_read_triple_file` (`5246–5338`), `cmd_notify` (`5377–5740`), `_unlink_sibling_auto_unevict` (`5766–5778`), `cmd_evict` (`5781–5867`), `cmd_unevict` (`5870–5879`), `_build_initial_speak_snapshot` / `_build_initial_speak_updates` / `cmd_speak` (`6347–6817`), `consume_bmp_events_with_peers` (`6933–6956`), `reconcile_once` (`7100–7264`), `compute_bmp_wait_ms` (`7283–7293`), `compute_eor_sync_window_ms` (`7296–7301`), `cmd_bmp` (`7304–7504`).
  - `host/usr/lib/systemd/pod-runtime` (**3,735 lines**) — `-M bmp` injection (`1298–1299, 1458–1460`), `compose-frr` interception (`2614–2616`), and `mesh-*` dispatch (`3729–3730`).
