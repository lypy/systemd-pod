# `systemd-pod` v0.4.0 Stateless Causal BGP Protocol — Design, SAFI 133 Wire Format & TLA+ Suite

Design, RFC 8955/8956 SAFI 133 wire encoding, and exhaustive TLC formal verification suite for the **live `v0.4.0` (`f65bdd1`) stateless Causal BGP leaderless clustering protocol** ([`PodMeshV04Hybrid.tla`](PodMeshV04Hybrid.tla)), replacing `systemd-pod` **v0.3.9** (commit `31e2441`, see [`../README.md`](../README.md) and [`../PROTOCOL_MODEL.md`](../PROTOCOL_MODEL.md)).

v0.4.0 enforces **strict single-runner safety (`AtMostOneRunningOwner`) using pure BGP + majority quorum with zero L7/application hints and zero persistent disk state** (all anchor runtime state lives ephemerally in `/run/systemd-pod-mesh/`, protected across reboots by a one-time per-boot cooldown `POD_MESH_TAKEOVER_HOLD_MS`), eliminates **4 of the 5** `v0.3.9` physical timers (leaving only a single fencing inequality), fits inside the **existing 54-byte IPv6 FlowSpec NLRI with zero extra bytes or path attributes**, and structurally eliminates all **8** documented `v0.3.9` bugs plus the `parse_frr_vtysh_stream` JSON key-collision bug.

---

## 1. Architectural Comparison: `v0.3.9` vs `v0.4.0` Stateless Causal BGP Protocol

| Dimension | `v0.3.9` (`31e2441`) | `v0.4.0` Stateless Causal BGP (`f65bdd1` / `PodMeshV04Hybrid.tla`) |
| --- | --- | --- |
| **Core Ordering Mechanism** | Slot-based `CLAIM_GRANT(slot, epoch)` (epoch only bumped on empty `valid_claimants`) | Strictly monotonic per-pod causal ballot `(epoch, slot)` on *all* pod records + explicit `RELEASED(e)` + strict 3-way `SPLIT_VOID(e)` |
| **Physical Timers Required** | **5** (`INTENT_MS`, `VOLUNTARY_HANDOVER_HOLD_MS`, `LEASE_MS`, `FENCE_STOP_MS`, `TAKEOVER_HOLD_MS`) + `GR_STALEPATH_SEC` | **1 fencing inequality** (`DETECT_LAG + LEASE + FENCE_STOP < TAKEOVER_HOLD = BOOT_COOLDOWN`); **0 timers** for election, handover, or `auto-unevict` |
| **Election / Split-Vote Resolution** | Legacy `intent_ms` or broken `CLAIM_GRANT` (deadlocks on split vote) | 0 ms monotonic ballot bump (`e' > e`) + 0 ms `SPLIT_VOID(e)` on strict 3-way distinct split (`\|{s0,s1,s2}\| = 3`) |
| **Voluntary Handover Latency** | `1,000 ms` (`VOLUNTARY_HANDOVER_HOLD_MS`) | **0 ms** causal handover via `RELEASED(e)` → immediate grant `e + 1` |
| **Ungraceful Crash / Partition Safety** | Relies on `GR_STALE + LEASE + FENCE < TAKEOVER_HOLD` (broken by default in GR: `37s > 24s/32s`) | Grant-backed `2-of-3` `CLAIM_GRANT(self, e)` quorum + full fencing inequality (§1.2) anchored on `CLAIM_GRANT` withdrawal + per-boot anchor cooldown (`BOOT_COOLDOWN = TAKEOVER_HOLD`), with **BGP GR disabled on SAFI 133** |
| **Safety Invariant** | `AtMostOneRunningOwner` *(violated by Bugs #5 & #6)* | `AtMostOneRunningOwner` & `AtMostOneExclusiveOwner` *(single physical runner everywhere, across non-transitive ISL splits and stateless anchor reboots)* |
| **L7 / Application Awareness** | None | **None** (works for arbitrary unmodified containers/pods) |
| **SAFI 133 Wire Footprint** | 54 B NLRI (`srcp`/`pktlen` only on `CLAIM_GRANT`) | **54 B NLRI** (31-bit bit-packed `epoch` in `dstp[15:1]` + `pktlen`, **0 extra bytes & 0 path attributes**) |
| **Key Operational Requirement** | Unenforced: symmetric SAFI 1 drop required manually | Disable BGP GR on SAFI 133; **100% stateless `/run`-only** anchor votes + one-time per-boot cooldown (`POD_MESH_TAKEOVER_HOLD_MS`) + peer-anchor EOR; grant-backed lease; **Option 3b** (`GRANT_PIN_GRACE=0`) default |

### 1.1 How All `v0.3.9` Bugs Are Structurally Eliminated

| `v0.3.9` Bug | Class | `v0.3.9` Root Cause (`pod-mesh-ctl`, `31e2441`) | `v0.4.0` Structural Fix (`f65bdd1`) |
| --- | --- | --- | --- |
| **Bug #1**: Split-Grant Deadlock | Liveness | Shadowed `elif` (`2266`) + same-epoch vote lock (`2247`) + `epoch += 1` unreachable (`2274`) | Monotonic ballot bump `e' > e` + 0 ms `SPLIT_VOID(e)` **strictly on 3-way distinct split** (`\|{s0,s1,s2}\| = 3`); 2-anchor split with 3rd offline withdraws and waits `TAKEOVER_HOLD` (unless both emit `RELEASED(e)`) |
| **Bug #2**: Stale-Grant Failover Deadlock | Liveness | Pass 1 never `ungrant`s; spoke claim skips `else:` (`2270–2276`) | Every ownership transition is epoch-tagged; anchors advance `e' > e` on `RELEASED(e)`, `SPLIT_VOID(e)`, or `TAKEOVER_HOLD` without waiting for empty `valid_claimants` |
| **Bug #3**: Stale-Grant False Re-Claim | Safety | Old `CLAIM_GRANT(s, 1)` matches re-claiming prior owner (`2249–2265`) | Claimants request fresh `claimEpoch = 1 + MaxEpochSeen(n)` and never promote at `<=` a previously released/owned epoch within the boot; across stateless host reboots, `/run` starts empty and root anchors enforce full `BOOT_COOLDOWN = TAKEOVER_HOLD` before voting |
| **Bug #4**: New-Pod Quorum Gate | Liveness | `prev_owned_bundles` popped on hold expiry (`2112, 2191`); Reconcile 2 aborts (`2204–2213`) | Broken new-pod quorum gate removed (1-host and 2-host pods operate whenever a 2-of-3 anchor quorum is live) |
| **Bug #5**: GR Stale-Path Split-Brain | **Safety** | `gr_stalepath_sec (20s) + lease (12s) + fence (5s) = 37s > 24s/32s` (`2017–2032, 2778–2781`) | BGP GR disabled on SAFI 133 mesh sessions (`GR_STALE = 0`), restoring the full fencing inequality (§1.2) |
| **Bug #6**: Pre-Propagation Partition Split-Brain | **Safety** | Unseen `OWNED_RUNNING` lets anchors bypass `TAKEOVER_HOLD` and elect `e + 1` (`2163–2193, 2243–2276`) | Anchor `TAKEOVER_HOLD` starts on **`CLAIM_GRANT(slot, e)` withdrawal** (not missing `OWNED_RUNNING`), and owner lease requires **2-of-3 active `CLAIM_GRANT(self, e)`** (also closes non-transitive ISL splits) |
| **Bug #7**: Orphaned `OWNED_RUNNING` on Drain While `WAKING` | Safety | Pass 1 omits `waking/` / unstarted `OWNED_RUNNING` (`2140–2146, 3668–3709`) | Explicit `WAKING(e)` / `OWNED_RUNNING(e)` withdrawal + `RELEASED(e)` emitted from *all* non-`STOPPED` phases (`PAUSED`, `WAKING`, `RUNNING`, `READY`); for `BindsTo` bundles, `RELEASED(root, e)` only after *all* members stop; stale `RELEASED(e_old)` GC'd once all configured anchors are live and `> e_old` |
| **Bug #8**: Lazy Pod `auto-unevict` Ping-Pong | Liveness | `auto_unevict` triggers on `OWNED_PAUSED` without verifying healthy wake (`2154–2156`) | Causal `auto-unevict` + **Fix C**: active, waking, and wake-failure evictions clear `VETOED(e_evict)` **strictly** on peer `READY(e' > e_evict)` (never on `OWNED_PAUSED`); non-sticky voluntary evictions of already-paused sleeping pods (`"paused"` marker, `pod-mesh-ctl:2888–2891, 5352–5370`) additionally clear on peer `OWNED_PAUSED(e' > e_evict)` |
| **Parser Bug**: `parse_frr_vtysh_stream` Key Collision | Safety | Deduplicates by `(dst, src, svc, state)` (`1939, 1965–1973`), dropping higher-epoch `CLAIM_GRANT` | NLRI-encoded epoch (distinct prefixes) + full NLRI key `(dst, src, svc, state, epoch_hi, srcp, pktlen)` + order-independent max-epoch merge in `_index_safi_rib_v04` |

*(Note on bug numbering: `PROTOCOL_MODEL.md` §4 lists the `parse_frr_vtysh_stream` key collision as Bug #6, whereas `../bugs/Bug6_PrePropPartitionSplitBrain.cfg` reproduces the newly discovered pre-propagation symmetric-partition split-brain. Both are eliminated above.)*

### 1.2 Fencing Inequality, Grant-Backed Quorum & Stateless Operational Requirements

1. **Full fencing inequality (`check_fencing_inequality`, `pod-mesh-ctl:563–600`; external `MeshProtocol.lean` proof):**
   Accounting for BGP hold detection, propagation lag, reconciler scheduling, and bounded clock-rate skew (`dMin ≤ rate ≤ dMax`, base unit `D`), v0.4.0 requires:
   ```text
   (BGP_HOLD + TRANSIT_DELAY + RECONCILE_LAG) * dMin * dMax
     + (LEASE + FENCE_STOP) * D * dMax
     < TAKEOVER_HOLD * D * dMin
   ```
   *(In abstract TLA+ ticks with uniform rate: `DETECT_LAG + LEASE_TIME + FENCE_TIME < TAKEOVER_HOLD = BOOT_COOLDOWN`.)*
2. **Grant-backed quorum & withdrawal-anchored hold timer:**
   - An active owner at epoch `e` retains its lease **only** while observing **2-of-3 active `CLAIM_GRANT(self, e)`** records in SAFI 133 (not merely host-level `HOST_CAPACITY`). This closes both pre-propagation partitions (`Bug #6`) and **non-transitive ISL splits** (where an isolated owner and a new claimant remain mutually reachable through a single bridge anchor; caught in `#33`).
   - An anchor's `TAKEOVER_HOLD` timer starts at the exact instant the anchor **withdraws `CLAIM_GRANT(slot, e)`** — never on missing `OWNED_RUNNING`.
   - **Strict `SPLIT_VOID(e)` rule:** 0 ms `SPLIT_VOID(e)` fast-advance is permitted **only** when all 3 root anchors voted in `e` for **3 distinct slots** (`|{s0, s1, s2}| = 3`). If only 2 anchors voted for distinct slots and the 3rd anchor is offline/unseen, anchors **must** withdraw their epoch-`e` grants and wait full `TAKEOVER_HOLD` before advancing to `e + 1` (unless both slots emit `RELEASED(e)`).
   - **Withdrawal propagation:** `CLAIM_GRANT` withdrawals (`NO_GRT`) **must** propagate promptly to all reachable peers (fixed in `BgpSyncObserver` after `#51` #1).
3. **Disable BGP Graceful Restart on SAFI 133** mesh peerings so stale `HOST_CAPACITY` / `CLAIM_GRANT` / `OWNED_*` records can never refresh an isolated owner's lease beyond `POD_MESH_LEASE_MS`. In FRR (`compose_frr_config`, `pod-mesh-ctl:4025–4252`, line `4180`), apply `neighbor mesh-{lateral,up,down} graceful-restart-disable` (overrides global `bgp graceful-restart` per peer; FRR's F-bit cannot be toggled per-AFI/SAFI on a shared session) and omit `(AFI=2, SAFI=133)` from `build_bgp_open_and_keepalive`'s GR capability tuple (`pod-mesh-ctl:2046–2072`, lines `2058–2065`). If unicast GR is required for fabric forwarding, isolate SAFI 133 on a dedicated session or disable GR globally on host `pod-bgp`.
4. **Hitless `pod-bgp` and `mesh-bmp.service` restarts:**
   - **Option 3b — Recommended default (`POD_MESH_GRANT_PIN_GRACE_MS=0`):** Voluntarily drain owned pods via 0 ms `RELEASED(e)` before restarting `pod-bgp`, revoke grants immediately on peer down (`GRANT_PIN_GRACE = 0`), and run tighter defaults (`POD_MESH_LEASE_MS=4000`, `POD_MESH_FENCE_STOP_MS=5000`, `POD_MESH_TAKEOVER_HOLD_MS=18000` in 2-level / `26000` in 3-level spillover; `POD_MESH_RECONCILE_LAG_MS=1000`, `POD_MESH_CLOCK_SKEW_PPM=500`). Verified in `MC_V04Hybrid_Safety.cfg`, `MC_V04Hybrid_Liveness.cfg`, and `MC_V04Hybrid_StatelessReboot.cfg`.
   - **Option 3a — Optional hitless pin (`POD_MESH_GRANT_PIN_GRACE_MS > 0`, ~6000–8000 ms):** Anchors pin `CLAIM_GRANT(slot, e)` for a short grace window across a transient `pod-bgp` peer bounce before revoking and starting `TAKEOVER_HOLD`, avoiding spurious failovers while preserving safety (since `TAKEOVER_HOLD` starts *after* revocation). Verified in `MC_V04Hybrid_PinGrace.cfg` (with non-zero `DETECT_LAG = 1`).
   - **Same-boot `mesh-bmp.service` restart:** Recovers `owned-epoch/*`, `released-epoch/*`, `grants/*`, `split-voids/*`, and `reconciler-state.json` strictly from `/run/systemd-pod-mesh/` (`load_reconciler_state`/`save_reconciler_state`, `pod-mesh-ctl:631–753`, using `atomic_write_durable` at `367–391` for `owned-epoch/*` and `released-epoch/*`) so the restarted reconciler preserves active ownership and current-boot votes without self-fencing. If `/run/systemd-pod-mesh/anchor-boot-ready` already exists, the one-time per-boot cooldown is skipped (`init_anchor_boot_cooldown`, `400–425`); mid-cooldown restarts preserve the original `anchor-boot-start` deadline. `eor_synced` always resets to `False` on `cmd_bmp()` startup (`6865–6869`) until peer-anchor EOR or fallback timeout expiry.
5. **Stateless `/run`-only anchor design — Fixes A, B, and C (`f65bdd1`):**
   - **Fix A — Per-boot anchor cooldown (`mark_anchor_boot_ready` `394–397`, `init_anchor_boot_cooldown` `400–425`, `anchor_voting_ready` `2526–2535`):**
     - Root anchors require **zero persistent disk storage** (`mesh-bmp.service` uses `ReadWritePaths=/run/systemd-pod-mesh`, `pod-mesh-ctl:4833`). All current-boot grants, split-voids, and reconciler state live in volatile `/run/systemd-pod-mesh/` tmpfs and are wiped on host reboot.
     - On `cmd_bmp()` startup (`6842, 6860–6863`) — *before* BMP connect or EOR — an anchor without `/run/systemd-pod-mesh/anchor-boot-ready` records `/run/systemd-pod-mesh/anchor-boot-start` and arms a one-time cooldown of duration `POD_MESH_TAKEOVER_HOLD_MS` (`18,000 ms` 2-level / `26,000 ms` 3-level spillover, `71, 89, 1358`; no extra environment variable).
     - The cooldown ticks and writes `anchor-boot-ready` unconditionally upon expiry — even while `~raw_quorum` or before `bgpd` connects (`compute_reconcile_plan` `2528–2532`, `reconcile_once` `6707, 6731–6732`, `cmd_bmp` `6906–6911, 6993–7000`).
     - **Behavior during cooldown (`anchor_voting_ready = (self_v6 in anchor_set) and state.eor_synced and not anchor_cooldown_active`, `2533–2535`):**
       - *Allowed:* `cmd_speak` (`5883–6353`) advertises `HOST_CAPACITY(READY)` and `ELIGIBLE`/`VETOED` immediately (so the anchor counts in `live_anchors` / `raw_quorum`), Pass 0 lease checks, Pass 1 active-owner tracking & `mesh-ready@`, Pass 1.5 `unrelease` GC (`2996–3004`), and Pass 2 `stale_self` `RELEASED(e)` emission (`3462–3474`).
       - *Blocked:* Pass 1.5 `AnchorDoRestore`/`AnchorDoClear` (`3006`), **all** Pass 2 `AnchorReconcile` (`AnchorDo*` at `3143`), and anchor `ClaimPod`/self-grant (`3478, 3507`).
     - Because `BOOT_COOLDOWN = TAKEOVER_HOLD > DETECT_LAG + LEASE + FENCE_STOP`, any pre-reboot owner that depended on the rebooted anchor's vote finishes self-fencing before the anchor can cast any post-reboot vote. `Neg_V04Hybrid_ShortBootCooldownSplitBrain.cfg` (§7.1) formally proves this bound is sharp.
   - **Fix B — Expanded EOR sync window & 1-peer-anchor EOR (`compute_eor_sync_window_ms` `6826–6831`, `consume_bmp_events_with_peers` `6469–6492`, `cmd_bmp` `6927–6928, 6968–6973, 6989–6992`):**
     - On BMP client `accept`, the fallback EOR deadline is `max(BMP_EOR_SYNC_CAP_MS, takeover_hold_ms + max(2000, bgp_hold_sec * 1000))` (`24 s` 2-level / `32 s` 3-level; floor `takeover_hold_ms + 2 s`).
     - `state.eor_synced` flips to `True` upon receiving BMP EOR from **any 1 peer anchor** (`bool(eor_peers & peer_anchors)`, ignoring `mesh-local`) or upon fallback deadline expiry; voting still requires **both** `eor_synced` **and** `not anchor_cooldown_active`.
   - **Fix C — Paused voluntary eviction `auto-unevict` (`cmd_evict` `5352–5370`, `reconcile_once` `6684–6700`, `compute_reconcile_plan` `2497, 2888–2891`):**
     - Non-sticky `cmd_evict` of a sleeping pod whose bundle members are already paused (not active, not failed) writes `"<v6> <evict_ep> paused"` to `/run/systemd-pod-mesh/auto-unevict/<unit>`. `compute_reconcile_plan` permits causal `auto-unevict` on peer `OWNED_PAUSED(e' > evict_ep)` *in addition* to `READY(e' > evict_ep)`, while active, waking, and wake-failure evictions remain strictly gated on `READY(e' > evict_ep)`.
6. **Zero extra FRR path attributes required:** The 31-bit bit-packed NLRI encoding (§3.2) carries `epoch` directly inside the existing 54-byte FlowSpec NLRI — no `send-community large` or `detail json` change required for `epoch` (note `_fetch_bgpd_outputs` queries `show bgp ipv6 flowspec detail json`, `pod-mesh-ctl:2359–2407`, queries at `2378, 2390, 2403`).

### 1.3 Stateless Invariant Trade-Off & Verified Live `f65bdd1` Edge Cases

Removing persistent on-disk vote history trades cross-boot vote memory for **zero-disk statelessness**, shifting the anchor voting invariant from all-time `SingleGrantPerAnchorPerEpoch` to **per-boot** `SingleGrantPerAnchorPerBootEpoch` (`bootGen'[a] = bootGen[a]` in `PodMeshV04Hybrid.tla:1307–1315`) while preserving **`AtMostOneRunningOwner`** and **`AtMostOneExclusiveOwner`** strictly via `BOOT_COOLDOWN = TAKEOVER_HOLD > DETECT_LAG + LEASE + FENCE_STOP`.

Four edge cases of live `f65bdd1` were identified in code analysis (`#81` §4) and empirically verified in TLC (`#87` §3, `#88` §2):

1. **Cross-boot epoch reuse (safe; `AtMostOneMajorityPerEpoch` applies to non-reboot runs only):** If `{A1, A3}` grant `(1, 1)` and Host `1` is partitioned while `A3` reboots (`bootGen = 1`), Host `1` finishes self-fencing to `PH_STOPPED` during `A3`'s `BOOT_COOLDOWN = TAKEOVER_HOLD`; afterward `{A2, A3}` may legitimately form a second majority `(2, 1)` in epoch `1` (`#87` §3 #1, depth 28). Single-runner safety (`AtMostOneRunningOwner`, `AtMostOneExclusiveOwner`) and per-boot monotonicity (`SingleGrantPerAnchorPerBootEpoch`) hold strictly; all-time `AtMostOneMajorityPerEpoch` holds on non-reboot configurations (`MAX_CRASHES = 0`: `PinGrace`, `Split3`).
2. **Rolling-reboot grant-adoption gap (availability — healthy owner self-fences):** When `A2` reboots while Host `1` remains healthy (`READY(1)`) on `{A1, A3}`, `A2` finishes cooldown with empty `memGrant` (`has_grant = False`). Because Pass 1 places Host `1` in `bundle_owners`, Pass 1.5 (`pod-mesh-ctl:3006–3073`) skips non-granted anchors and Pass 2 (`3077`) skips `bundle_owners`, so **`A2` never re-grants `(1, 1)` for the healthy running owner**. A subsequent rolling reboot of `A3` drops Host `1` to 1-of-3 grants (`A1`) and triggers self-fencing of a healthy pod (and stalls stale `RELEASED(e_old)` GC at `3002` until the next failover). Confirmed in TLC for both 2-of-3 and 3-of-3 initial grants (`#87` §3 #2).
3. **Simultaneous 3-anchor amnesia + partitioned evicted spoke (liveness edge case):** Live `f65bdd1` adopts epochs solely from surviving BGP RIB records (`_max_epoch_seen`, `2643–2668`; `peers_ahead`, `3316–3328`) with no persistent epoch counter. If all 3 anchors reboot simultaneously with no surviving peer advertising `epoch > 0`, epochs reset to `1`. A spoke evicted non-stickily at `e_evict >= 1` while partitioned sees `READY(1)` (`1 <= e_evict`) after healing and remains masked (`EventuallyAutoUnevicts` stalls) until future failovers reach `e > e_evict` or manual `mesh-unevict`/reboot (`#87` §3 #3).
4. **Multi-member `BindsTo` sleeping bundle fallback in Fix C (`pod-mesh-ctl:2888` vs `5362`):** `cmd_evict(root)` writes the `"paused"` token only to `auto-unevict/<root>`, whereas `compute_reconcile_plan:2888` checks `m.name in paused_auto_unevict_units` for every member `m` in `b.members`. Multi-member `BindsTo` sleeping bundles therefore safely fall back to requiring peer `READY(e' > evict_ep)` rather than `OWNED_PAUSED(e' > evict_ep)` (not modeled in the single-pod TLA+ spec).

---

## 2. Why an $O(N)$ Full-Cluster Vector Clock Cannot Fit in IPv6 FlowSpec

`encode_safi133_nlri` (`pod-mesh-ctl:1833–1866`, using `pack_pod_nlri_fields` at `1806–1819`) packs each record into a **6-component RFC 8956 IPv6 FlowSpec NLRI** (`53`-byte body, `54` bytes with 1-byte length prefix `0x35`):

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
- **Scaling impossibility vs `pod-mesh-ctl` cluster limits** (`DEFAULT_FANOUT_TRIADS = 32`, `max_nodes = 3*(1 + K + K^2) = 3,171`, `pod-mesh-ctl:85, 1226`):

| Cluster Size (`N`) | Scope | `u16` Vector Clock Size | `u16` VC + 53 B Base NLRI | Fits 6-Field `(dstp[15:1], srcp, pktlen)` (47 b)? | Fits RFC 8955 1-B Len (≤ 239 B)? | Fits RFC 8955 Max NLRI (≤ 4,095 B)? | Fits RFC 4271 UPDATE (≤ 4,096 B)? |
| ---: | --- | ---: | ---: | :---: | :---: | :---: | :---: |
| `3` | Root triad `T_0` only | 6 B (48 b) | 59 B | No (48 b > 47 b) | Yes | Yes | Yes |
| `99` | 2-level cap (`3*(1+32)`) | 198 B | 251 B | No (34× over) | **No** (needs 2-B len `0xf0fb`) | Yes | Barely (≤ 15 NLRIs/PDU) |
| `3,171` | 3-level cap (`3*(1+32+32²)`) | **6,342 B** | **6,395 B** | No (1,079× over) | **No** | **No** (exceeds 4,095 B hard limit) | **No** (needs RFC 8654 Ext. Msg) |

*(Even in RFC 8092 Large Communities, an $O(N)$ VC of 3,171 × `u32` entries consumes `3,171 × 12 = 38,052` bytes per BGP UPDATE — nearly 10× the 4,096-byte RFC 4271 maximum and incompatible with peers lacking RFC 8654 Extended Messages, which also exhibit framing issues with FRR FlowSpec.)*

**Key v0.4 Insight:** Because **only the 3 root anchors in triad `T_0`** (`nodes[0..2]`, `pod-mesh-ctl:1239`) hold 2-of-3 quorum authority, causal state is **$O(1)$ independent of cluster size `N` up to 3,171 hosts**: a single 31-bit monotonic epoch + 16-bit slot fits cleanly inside the existing **54-byte** NLRI.

---

## 3. Concrete v0.4 SAFI 133 FlowSpec Wire Format

### 3.1 `PodWireState` (`proto`, FlowSpec Type 3, `op=0x81`, u8)

States `1..8` remain identical to `v0.3.9` (`pod-mesh-ctl:107–118`); `v0.4` adds three explicit causal-transition states (`9`, `10`, `11`):

| Code | Wire Name | `v0.3.9` | `v0.4` Wire Payload | Semantics |
| ---: | --- | :---: | --- | --- |
| `1` | `ELIGIBLE` | Yes | `ELIGIBLE` | Unit installed, unmasked, non-failed on `src`. |
| `2` | `READY` | Yes | `READY(slot, e)` | Health passing on `src` at epoch `e`; implies ownership at `e` and always triggers causal `auto-unevict` when `e > e_evict`. |
| `3` | `STOPPED` | Yes | `STOPPED` | Cluster-wide admin stop (or `HOST_CAPACITY` drained when `svc=0`). |
| `4` | `VETOED` | Yes | `VETOED(slot, e_evict)` | Host masked/failed/evicted pod at `e_evict` (anchors causal `auto-unevict`). |
| `5` | `CLAIM_INTENT` | Yes | `CLAIM_INTENT(slot, e)` | Candidate requesting election at fresh ballot `e = 1 + MaxEpochSeen(n)`. |
| `6` | `OWNED_RUNNING` | Yes | `OWNED_RUNNING(slot, e)` | Active ownership lock at committed epoch `e`. |
| `7` | `OWNED_PAUSED` | Yes | `OWNED_PAUSED(slot, e)` | Lazy pod parked at epoch `e` (container stopped, wake VIPs advertised). Triggers Fix C causal `auto-unevict` (`e > e_evict`) **only** when the peer was voluntarily evicted while already `OWNED_PAUSED` (never on active/waking eviction). |
| `8` | `CLAIM_GRANT` | Yes | `CLAIM_GRANT(slot, e)` | Root anchor `src ∈ T_0` vote for `slot` at epoch `e`, held ephemerally in `/run/systemd-pod-mesh/grants/` for the current boot; gated after reboot by `BOOT_COOLDOWN = TAKEOVER_HOLD` + peer-anchor EOR; withdrawn immediately on revoke in Option 3b. |
| `9` | `WAKING` | *(local only)* | `WAKING(slot, e)` | Promotes `v0.3.8` local `waking/` onto the wire so drain/evict/peers distinguish waking from running (`Bug #7`). |
| `10` | `RELEASED` | — | `RELEASED(slot, e)` | Explicit voluntary release emitted **after** container stop + VIP withdrawal from *all* non-`STOPPED` phases (for `BindsTo` bundles, `RELEASED(root, e)` only after *all* members stop). Stale `RELEASED(e_old)` is withdrawn once all configured anchors are live and `e' > e_old` is seen. Enables 0 ms handover to `e + 1`. |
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

**v0.4 Fix (`parse_frr_vtysh_stream` `2410–2481`, `_index_safi_rib_v04` `3607–3748`):**
1. **Encode `epoch` inside the NLRI** (`dstp[15:1]` + `pktlen`) so BGP treats distinct epochs as distinct prefixes (preventing best-path suppression across spillover relays and premature attribute clobbering).
2. **Key `rules_by_key` by the full NLRI tuple:**
   ```python
   # v0.4 FIX — preserves coexisting epochs/slots verbatim for _index_safi_rib_v04
   svc = ServiceKind(dstp & 1)
   epoch_hi = (dstp >> 1) if svc == ServiceKind.POD_RECORD else 0
   key = (dst, src, svc, state, epoch_hi, srcp, pktlen)
   ```
3. **Order-independent monotonic reduction in `_index_safi_rib_v04` (`pod-mesh-ctl:3607–3748`):** For each `(dst, src, state)`, select the entry with the strictly highest `epoch` (for `CLAIM_GRANT`, tie-break on lower `slot`; never dependent on FRR JSON array order).

---

## 4. Rejected Alternative: Why Timer-Free / L7 External Fencing (Option B) Was Dropped

During v0.4 exploration, a second design (**Option B**: zero physical timers using a 3-anchor vector clock `(c0, c1, c2)` in RFC 8092 Large Communities + external dataplane/L7 fencing tokens on ToR switches and storage/API backends) was evaluated and **formally dropped** for production:

- **Application-level cluster awareness is unworkable in production:** Eliminating the final fencing timer requires *every* side-effecting boundary (ToR VIP policy via `LOCAL_PREF`/inverted `MED`, storage reservations, HTTP/gRPC services) to understand and enforce monotonic epoch fencing tokens. Unmodified containers and general-purpose workloads cannot guarantee this.
- **Higher FRR & operational complexity:** Option B required `neighbor <pg> send-community large` across every peering, forced `show bgp ipv6 flowspec detail json` parsing (`117 B` UPDATEs with 5 Large Communities), and risked BGP best-path suppression if epochs were carried outside the NLRI.
- **Zero-L7 ideas retained inside Option A (`PodMeshV04Hybrid.tla`):**
  1. Strict `Bug #3` immunity across drain/evict within the boot (never re-promoting at `<=` a previously released/owned epoch), combined with per-boot `BOOT_COOLDOWN = TAKEOVER_HOLD` across stateless host reboots.
  2. Clean `RELEASED(e)` emission from *all* non-`STOPPED` phases (`PAUSED`, `WAKING`, `RUNNING`, `READY`) plus stale `RELEASED(e_old)` garbage collection.
  3. Order-independent monotonic highest-epoch grant retention at every observer.

---

## 5. How to Run TLC & Adversarial Negative-Boundary Tests

### Prerequisites

- **Java**: OpenJDK 21+ (verified on OpenJDK `21.0.13.0.3`, 64-bit Server VM)
- **`tla2tools.jar`**: `~/.local/share/tla/tla2tools.jar` (`tlaplus/tlaplus` `v1.8.0`, TLC2 `2026.12.16.022133`, SANY2 `2.2`)
- **Runner**: [`../run-tlc.sh`](../run-tlc.sh) (supports `--dir`, `\* SPEC:` matching, isolated temp metadirs, `-cleanup`, and fail-fast exit codes)

### Passing Verification Suite (`PodMeshV04Hybrid.tla`, 5 Configs)

```bash
cd systemd-pod/tla

# Run SANY + exhaustive TLC on all 5 passing stateless v0.4.0 configs
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_Safety.cfg          -- -coverage 1  # Option 3b default (GRANT_PIN_GRACE=0, BOOT_COOLDOWN=3)
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_Liveness.cfg        -- -coverage 1  # Option 3b default + 4 Eventually* (no CONSTRAINT)
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_PinGrace.cfg        -- -coverage 1  # Option 3a optional (GRANT_PIN_GRACE=1, DETECT_LAG=1, HOLD=BOOT_COOLDOWN=4)
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_Split3.cfg          -- -coverage 1  # Cold-boot 3-way split & 0 ms SPLIT_VOID(1)
./run-tlc.sh --workers 4 --heap 3g v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_StatelessReboot.cfg -- -coverage 1  # 2 stateless anchor reboots, DETECT_LAG=1, BOOT_COOLDOWN=4, Fix A/B/C

# Or run all 5 passing configs in tla/v04/ at once (skips subdirectories like adversarial/)
./run-tlc.sh --dir v04 --all
```

*(Syntax check only: `./run-tlc.sh --dir v04 --all --sany-only`.)*

### Adversarial Negative-Boundary Tests (Expected TLC Failures, 3 Configs)

Configs in [`adversarial/`](adversarial/) deliberately violate the protocol's minimal timing inequalities and **MUST exit non-zero (`EXIT=12`)** with a split-brain counterexample — proving `AtMostOneRunningOwner` is sharp and non-vacuous:

```bash
cd systemd-pod/tla

# 1. Exact zero-lag hold boundary: DETECT_LAG(0) + LEASE(1) + FENCE(1) == TAKEOVER_HOLD(2) -> MUST fail AtMostOneRunningOwner
./run-tlc.sh v04/PodMeshV04Hybrid.tla v04/adversarial/Neg_V04Hybrid_ShortHoldSplitBrain.cfg

# 2. Non-zero lag hold boundary: naive LEASE+FENCE(2) < HOLD(3) holds, full DETECT_LAG(1)+LEASE(1)+FENCE(1) == HOLD(3) fails
./run-tlc.sh v04/PodMeshV04Hybrid.tla v04/adversarial/Neg_V04Hybrid_LagBreaksHoldSplitBrain.cfg

# 3. Exact stateless boot-cooldown boundary: HOLD(4) > DETECT_LAG(1)+LEASE(1)+FENCE(1)=3 is VALID,
#    but BOOT_COOLDOWN(3) == DETECT_LAG+LEASE+FENCE causes a same-epoch (e=1) split-brain after 1 anchor reboot!
./run-tlc.sh v04/PodMeshV04Hybrid.tla v04/adversarial/Neg_V04Hybrid_ShortBootCooldownSplitBrain.cfg
```

---

## 6. Exhaustive TLC Verification Results

Independently verified by `@tla-stateless-verify` (`#88`, matching `@tla-v04-stateless` `#86` bit-for-bit on states/distinct; `--workers 4 --heap 3g -coverage 1`) — **5/5 configs PASSED exhaustively (`EXIT=0`, `3,655,401` total states generated / `603,242` distinct states, 0 errors, 0 deadlocks)**, SANY clean, full code-fidelity audit against `f65bdd1` (`pod-mesh-ctl`, 7,192 lines) **APPROVED**:

| Configuration | Role / Key Parameters | Properties Verified | States Generated | Distinct States | Depth | Key Coverage / Runtime (`#88`) | Result |
| --- | --- | --- | ---: | ---: | ---: | --- | --- |
| [`MC_V04Hybrid_Safety.cfg`](MC_V04Hybrid_Safety.cfg) | Option 3b default (`GRANT_PIN_GRACE=0`), `DETECT_LAG=0, LEASE=1, FENCE=1, HOLD=BOOT_COOLDOWN=3`, `sleep`, `MAX_CRASHES=1`, `MAX_LAZY_CYCLES=1`, `MAX_EPOCH=3`, `ALLOW_PARTIAL_EOR=FALSE`, `EpochConstraint` | 5 invariants + 2 action props (`SingleGrantPerAnchorPerBootEpoch`, `CausalAutoUnevictOnlyOnNewerReadyOrPausedEvict`) | 396,080 | 77,708 | 43 | `bootCooldown` arm `44` / dec `6,376`, `AnchorDoEor 566:1,184`, `CausalAutoUnevict 915:1,616` (`1,120` Fix C paused / `496` `W_READY`), `QuiescentDone 0:526` (`37s`) | **PASS** (`EXIT=0`) |
| [`MC_V04Hybrid_Liveness.cfg`](MC_V04Hybrid_Liveness.cfg) | Option 3b default (`GRANT_PIN_GRACE=0`), `HOLD=BOOT_COOLDOWN=3`, `sleep`, `MAX_CRASHES=1`, `MAX_LAZY_CYCLES=0`, `MAX_EPOCH=3`, **no `CONSTRAINT`** | 5 invariants + 2 action props + 4 `Eventually*` (`EventuallyOwned`, `EventuallyConvergedSingleOwner`, `EventuallyStableOwnership`, `EventuallyAutoUnevicts`) | 198,626 | 38,987 | 35 | `bootCooldown` arm `22` / dec `3,188`, `AnchorDoEor 286:592`, `CausalAutoUnevict 463:808` (`560` paused / `248` `W_READY`), `QuiescentDone 0:263` (`4m08s`) | **PASS** (`EXIT=0`) |
| [`MC_V04Hybrid_PinGrace.cfg`](MC_V04Hybrid_PinGrace.cfg) | Option 3a optional (`GRANT_PIN_GRACE=1`), `DETECT_LAG=1, LEASE=1, FENCE=1, HOLD=BOOT_COOLDOWN=4`, `ALLOW_LINK_PARTITION=TRUE`, `MAX_CRASHES=0`, `MAX_EPOCH=3`, `EpochConstraint` | 5 invariants (incl. `AtMostOneMajorityPerEpoch`) + `SingleGrantPerAnchorPerBootEpoch` | 1,012,253 | 140,854 | 66 | `PartitionLink 12:12`, `AnchorDoClear 43,171`, `AnchorDoWithdraw 18,305`, `QuiescentDone 0:393` (`1m49s`) | **PASS** (`EXIT=0`) |
| [`MC_V04Hybrid_Split3.cfg`](MC_V04Hybrid_Split3.cfg) | Cold-boot 3-way split (`INIT_SPLIT3=TRUE`, `InstalledOn=Anchors={1,2,3}`, `HOLD=BOOT_COOLDOWN=3`, `MAX_CRASHES=0`, `MAX_EPOCH=2`, `ASYNC_BOOT=TRUE`) | 4 invariants (incl. `AtMostOneMajorityPerEpoch`) + `SingleGrantPerAnchorPerBootEpoch` + 3 `Eventually*` | 213,516 | 21,291 | 17 | `AnchorDoSplit3 1,015`, `Tick = 0:0` (**0 ms** `SPLIT_VOID(1)`), `QuiescentDone 0:21` (`1m50s`) | **PASS** (`EXIT=0`) |
| [`MC_V04Hybrid_StatelessReboot.cfg`](MC_V04Hybrid_StatelessReboot.cfg) | Stateless multi-reboot & Fix A/B/C (`MAX_CRASHES=2`, `MAX_PARTITIONS=1`, `MAX_EVICTS=1`, `MAX_TOTAL_FAULTS=2`, `DETECT_LAG=1, LEASE=1, FENCE=1, HOLD=BOOT_COOLDOWN=4`, `sleep`, `StatelessRebootConstraint`) | 5 invariants + 2 action props (`SingleGrantPerAnchorPerBootEpoch`, `CausalAutoUnevictOnlyOnNewerReadyOrPausedEvict`) | 1,834,926 | 324,402 | 55 | `HostCrash 403:1,657`, `HostRecover 2,108:2,958`, `bootCooldown` dec `173,798`, `AnchorDoEor 10,265:24,326`, `AnchorDoEorFallback 115:148`, `Yield` stale-self `9,008`, `CausalAutoUnevict 450:808` (`560` paused / `248` `W_READY`), `QuiescentDone 0:2,190` (`2m56s`) | **PASS** (`EXIT=0`) |

### 6.1 Union Action Coverage & Non-Vacuity

- **27/27 top-level actions** (`Init` + 26 `Next` disjuncts, including both `AnchorDoEorPeer` and `AnchorDoEorFallback`) and **6/6 `AnchorDo*` sub-actions** (`AnchorDoRestore 45,952`, `AnchorDoSplit3 1,015`, `AnchorDoWithdraw 24,137`, `AnchorDoClear 44,959`, `AnchorDoGrant 324,484`, `AnchorDoSameSlotUpgrade 2,529`) exercised across the 5 configs — **0 dead actions**.
- **Unweakened & non-vacuous invariants (`#88`):**
  - `AtMostOneRunningOwner` (`111,209` active-owner RHS evals) and `AtMostOneExclusiveOwner` (`191,655` non-stopped RHS evals) are bit-for-bit identical to the prior persisted spec.
  - Fix A `bootCooldown` armed `3,024×` on `HostRecover(a)` and decremented `183,362×` on `Tick` (including while `~RawQuorum`, proven by `AnchorDoEorFallback 115:148`); `unrelease` GC hit `12,791×` and `stale_self` `RELEASED(e)` hit `9,008×`.
  - Fix C `CausalAutoUnevictOnlyOnNewerReadyOrPausedEvict` evaluated non-vacuously `3,232×` (`2,240` paused voluntary evictions via `W_PAUSED` + `992` active/waking evictions via `W_READY`).
  - `AtMostOneMajorityPerEpoch` (`PodMeshV04Hybrid.tla:1291–1295`) is a state invariant over single-valued `bootGrantHistory`, so its cross-trace force in non-reboot configs (`PinGrace`, `Split3`, `MAX_CRASHES=0`) comes from conjunction with `SingleGrantPerAnchorPerBootEpoch` (`1307–1315`).

### 6.2 Modeling Scope & Assumptions (Audit Notes)

1. **`GrantRevokeUnseen` (`PodMeshV04Hybrid.tla:1097–1103`) & `PeerHelloUnseen` (`1109–1113`)**: `GrantRevokeUnseen` blocks `Tick` until reachable anchor grant withdrawals reach live owners/active claimants (requiring `ribGrt[o][a][2] >= targetEp`, equivalent to folding `DETECT_LAG` into `StopDeadline`); `PeerHelloUnseen` delivers initial BGP hellos from unpartitioned reachable peers within 1 tick once a rebooted anchor reaches `AnchorVotingReady`, preserving the full 0-tick 1-peer EOR voting window without allowing unbounded blindness across ticks.
2. **`ClearUnreachableRib` (`PodMeshV04Hybrid.tla:944–947`)**: clears unreachable peers at `t=0` (detection delay is modeled explicitly via `DETECT_LAG`, set to `1` in `PinGrace` and `StatelessReboot`, and `0` in `Safety`/`Liveness`).
3. **`AnchorDoEor` (`460–492`) & `ALLOW_PARTIAL_EOR`**: gating `AnchorDoEor` on `bootCooldown[a] = 0` is sound partial-order reduction (`AnchorVotingReady` already requires `bootCooldown[a] = 0` and `BgpSyncObserver` delivers RIB updates during cooldown). The 5 exhaustive configs set `ALLOW_PARTIAL_EOR=FALSE` (covering 1-peer EOR on degraded/partitioned topologies plus isolated `AnchorDoEorFallback`), while unpartitioned partial EOR (`ALLOW_PARTIAL_EOR=TRUE`) is stress-tested across `75,000` traces / `7.39M` states in §7.2 (and >`7.8M` diagnostic states with 0 violations in `#88`).
4. **`EpochConstraint` (`1227–1228`) & `StatelessRebootConstraint` (`1235–1237`)**: `Safety` and `PinGrace` bound epochs via `EpochConstraint` (`memGrant[a][2] < MAX_EPOCH`); `StatelessReboot` adds `~(evictCount > 0 /\ TotalFaults > 1)` so exhaustive 2-crash + partition + Fix C verification completes in <3 min; `Liveness` runs with **no `CONSTRAINT`** (full epoch `3`).
5. **Node count, fault timing & minor sound over-approximations (`#88`)**: all 5 exhaustive configs use `Nodes={1,2,3}` and `FAULTS_AFTER_OWNED=TRUE` (4-node spoke + `FAULTS_AFTER_OWNED=FALSE` + `ALLOW_PARTIAL_EOR=TRUE` multi-fault chaos is covered in §7.2); `INIT_SPLIT3=TRUE` starts at a 3-way split verified reachable under `ASYNC_BOOT=TRUE`; Pass 2 uses `~AnchorSeesActiveOwner(a, gEpoch)`; `Tick:1122–1126`/`PartitionSettled:990–995` omit `MaxSplitVoidSeen(a) < ge` (`PinGrace` has `INIT_SPLIT3=FALSE`); `HostRecover` preserves `PartitionIsolate` (`isolated`) across reboots whereas `PartitionLink` heals on endpoint reboot (`PinGrace` has `MAX_CRASHES=0`).

---

## 7. Adversarial Stress-Test & Negative-Boundary Results

Verified by `@tla-stateless-adv` (`#87`) against finalized stateless `PodMeshV04Hybrid.tla` (**`7,392,173`** total simulation states across **`75,000`** multi-fault 4-node spoke traces with `CHECK_DEADLOCK TRUE`, `FAULTS_AFTER_OWNED=FALSE`, `ALLOW_LINK_PARTITION=TRUE`, `ALLOW_PARTIAL_EOR=TRUE`, **0 violations / 0 deadlocks / 0 exceptions**; all **3/3** negative-boundary configs exit `12` with sharp split-brain counterexamples):

### 7.1 Negative-Boundary Counterexamples (Expected `FAIL`, Exit `12`)

| Config (`adversarial/`) | Minimal Assumption Violated | Violated Property | Trace Length | States Gen / Distinct | Runtime | Verdict |
| --- | --- | --- | ---: | --- | ---: | --- |
| [`Neg_V04Hybrid_ShortHoldSplitBrain.cfg`](adversarial/Neg_V04Hybrid_ShortHoldSplitBrain.cfg) | `DETECT_LAG(0) + LEASE(1) + FENCE(1) == TAKEOVER_HOLD(2)` (`BOOT_COOLDOWN=2, MAX_CRASHES=0`) | `AtMostOneRunningOwner` (`<<"FENCING","STARTING","STOPPED">>`, epochs `<<1,2,0>>`) | 22 states | 9,023 / 2,252 | 5s | **EXPECTED FAIL** (exit 12) |
| [`Neg_V04Hybrid_LagBreaksHoldSplitBrain.cfg`](adversarial/Neg_V04Hybrid_LagBreaksHoldSplitBrain.cfg) | Naive `LEASE+FENCE(2) < HOLD(3)` holds, full `DETECT_LAG(1)+LEASE(1)+FENCE(1) == HOLD(3)` fails (`BOOT_COOLDOWN=3, MAX_CRASHES=0`) | `AtMostOneRunningOwner` (`<<"FENCING","STARTING","STOPPED">>`, epochs `<<1,2,0>>`) | 23 states | 9,658 / 2,452 | 5s | **EXPECTED FAIL** (exit 12) |
| [`Neg_V04Hybrid_ShortBootCooldownSplitBrain.cfg`](adversarial/Neg_V04Hybrid_ShortBootCooldownSplitBrain.cfg) | Normal fencing **VALID** (`DETECT_LAG(1)+LEASE(1)+FENCE(1)=3 < HOLD(4)`), exact stateless boundary `BOOT_COOLDOWN=3` (`MAX_PARTITIONS=1, MAX_CRASHES=1, MAX_TOTAL_FAULTS=2`) | **Same-epoch `e=1`** `AtMostOneRunningOwner` split-brain after single partition + single anchor reboot (`<<"FENCING","STARTING","STOPPED">>`, epochs `<<1,1,0>>`) | 26 states | 48,597 / 14,336 | 9s | **EXPECTED FAIL** (exit 12) |

*(**Sharpness positive control:** raising `BOOT_COOLDOWN` from `3` to `4` (`= TAKEOVER_HOLD`) on the exact same `Neg_V04Hybrid_ShortBootCooldownSplitBrain.cfg` parameters **PASSES exhaustively** — `EXIT=0`, `1,778,042` generated / `327,455` distinct states, depth `62`, `2m20s` — proving `BOOT_COOLDOWN > DETECT_LAG + LEASE_TIME + FENCE_TIME` is strictly necessary once disk vote persistence is removed.)*

### 7.2 Multi-Fault Adversarial Simulation Suites (`CHECK_DEADLOCK TRUE`, 4-Node Spoke Cluster)

All 8 suites run on 4-node spoke topologies (`Nodes={1,2,3,4}`, `FAULTS_AFTER_OWNED=FALSE`, `ALLOW_LINK_PARTITION=TRUE`, `ALLOW_PARTIAL_EOR=TRUE`, `MAX_EPOCH=12`, valid `BOOT_COOLDOWN = TAKEOVER_HOLD`) checking `TypeOK`, `AtMostOneRunningOwner`, `AtMostOneExclusiveOwner`, `DrainedHostAcquiresNoNewPods`, `NoRunningWithoutQuorumAfterLease`, `SingleGrantPerAnchorPerBootEpoch`, and `CausalAutoUnevictOnlyOnNewerReadyOrPausedEvict`:

| Stress Suite | Scenario & Parameters | Traces | States Generated | Runtime | Verdict |
| --- | --- | ---: | ---: | ---: | --- |
| `Sim1` | `Anchors={1,2,3}`, `InstalledOn={1,2,4}`, `sleep`, `DETECT_LAG=1, HOLD=BOOT_COOLDOWN=4, PIN=0`, `MAX_CRASHES=3, MAX_PARTITIONS=2, MAX_EVICTS=2, MAX_DRAINS=1, MAX_TOTAL_FAULTS=6`, depth 60 | 5,000 | 462,410 | 52s | **PASS** (0 errors) |
| `Sim2` | `Anchors={1,2,3}`, `InstalledOn={1,2,3,4}`, `sleep`, `DETECT_LAG=1, HOLD=BOOT_COOLDOWN=4, PIN=1`, multi-fault storm (`MAX_TOTAL_FAULTS=6`), depth 60 | 5,000 | 460,590 | 50s | **PASS** (0 errors) |
| `Sim3` | `Anchors={1,2,3}`, `InstalledOn={1,2,4}`, `active`, `DETECT_LAG=1, HOLD=BOOT_COOLDOWN=4, PIN=0`, multi-fault storm (`MAX_TOTAL_FAULTS=6`), depth 60 | 5,000 | 461,853 | 1m02s | **PASS** (0 errors) |
| `Sim4` | `Anchors={1,2,3}`, `InstalledOn={2,4}` (1 anchor + 1 spoke), `active`, `DETECT_LAG=1, HOLD=BOOT_COOLDOWN=4, PIN=1`, multi-fault storm, depth 60 | 5,000 | 461,834 | 1m01s | **PASS** (0 errors) |
| `Sim5` | `Anchors={1,2,3}`, `InstalledOn={1,2,3,4}`, `sleep`, `ASYNC_BOOT=TRUE`, `DETECT_LAG=1, HOLD=BOOT_COOLDOWN=4, PIN=1`, multi-fault storm, depth 60 | 5,000 | 469,776 | 49s | **PASS** (0 errors) |
| `Sim6` | `Anchors={1,2,3}`, `InstalledOn={1,2,3,4}`, `sleep`, `ASYNC_BOOT=TRUE`, larger timers (`DETECT_LAG=2, LEASE=2, FENCE=2, HOLD=BOOT_COOLDOWN=7, PIN=2`), depth 80 | 5,000 | 581,623 | 49s | **PASS** (0 errors) |
| `Sim7` | `Anchors={1,2,3}`, `active`, pure reboot+partition storm (`MAX_CRASHES=4, MAX_PARTITIONS=2, MAX_EVICTS=0, MAX_DRAINS=0`), `PIN=1`, depth 60 | 5,000 | 480,662 | 38s | **PASS** (0 errors) |
| `Sim8` (unconstrained spoke) | `Anchors={2,3,4}`, `InstalledOn={1,2}`, `MAX_CRASHES=3, MAX_PARTITIONS=1, MAX_EVICTS=1`, depth 65 | 40,000 | 4,013,425 | 6m49s | **PASS** (0 errors) |
| **Grand Total** | **8 multi-fault stateless 4-node spoke stress suites** | **75,000** | **7,392,173** | — | **PASS** (0 split-brains / 0 deadlocks) |

### 7.3 Empirical TLC Witnesses for Live `f65bdd1` Stateless Edge Cases

Dedicated TLC probes (`#87` §3) empirically confirmed all three protocol-level edge cases from §1.3 on `PodMeshV04Hybrid.tla`:

| Edge Case Probe (`#87` §3) | Observed Behavior | States Gen / Distinct | Depth | Runtime |
| --- | --- | --- | ---: | ---: |
| **#1 Cross-boot second majority in `e=1`** (`BOOT_COOLDOWN=HOLD=4`) | Host `1` finishes fencing to `PH_STOPPED` during `A3`'s `BOOT_COOLDOWN=4`, then `{A2, A3}` form `(2, 1)` and Host `2` promotes at `e=1` (`AtMostOneRunningOwner` & `SingleGrantPerAnchorPerBootEpoch` hold strictly) | 79,528 / 22,641 | 28 | 15s |
| **#2 Rolling-reboot grant-adoption gap** (`0` partitions/evicts/drains, Host `1` healthy) | Both 2-of-3 + 1 crash (`3,444 / 791`, depth 15) and 3-of-3 + sequential rolling reboot of `A2` then `A3` (`3,268 / 677`, depth 28) drop healthy Host `1` to 1-of-3 grants and force `ReconcileStartFence(1)` | 3,444 / 791 & 3,268 / 677 | 15 / 28 | 4s / 4s |
| **#3 Simultaneous 3-anchor amnesia + evicted spoke** (`Nodes={1,2,3,4}`, `Anchors={2,3,4}`) | Partitioned spoke `1` evicted at `e=1`; all 3 anchors reboot simultaneously, resetting epoch to `1` (`A2` `PH_READY` at `e=1`); after heal, `CausalAutoUnevict(1)` stays disabled (`1 > 1` false) and spoke `1` remains masked | 295,235 / 21,227 | 41 | 23s |

### 7.4 Real Bugs Caught & Fixed During v0.4 Adversarial & Stateless Audits

1. **Non-transitive `PartitionLink(1,2)` bridge split-brain (`#33`)**: early Option A let an isolated owner keep `RawQuorum=TRUE` via bridge anchor `3` while `2` and `3` promoted epoch `2` — fixed by grant-backed 2-of-3 `LeaseQuorum(n)`.
2. **Missing `NO_GRT` withdrawal propagation (`#51` #1)**: `BgpSyncGrant` failed to clear withdrawn grants (`advGrt = NO_GRT`), causing State-38/State-31 deadlocks and a `TwoWaySplitObserved` split-brain window — fixed in `BgpSyncObserver`.
3. **4-node spoke runtime exception (`#51` #2)**: early `ClaimPod` evaluated `eorSynced[4]` via `n \notin Anchors \/ eorSynced[n]` — fixed with `n \in Anchors => AnchorVotingReady(n)` (`PodMeshV04Hybrid.tla:623`).
4. **Stateless spec fidelity & timer-guard refinements (`#86`)**: guarded `AnchorReconcile` on `localPhase[a] # PH_FENCING` + `LeaseQuorum(a)` refresh (matching `pod-mesh-ctl:2980, 3077`), aligned `PinOverdue`/`Tick`/`PartitionSettled` pin guards to `~AnchorSeesActiveOwner /\ ~inHold`, and required `ribGrt[o][a][2] >= targetEp` in `GrantRevokeUnseen`.

*(Historical note, pre-`#54`: prior to being dropped, Option B survived 2,524,248 simulation states / 40,000 traces with `ENFORCE_EXTERNAL_FENCE=TRUE`, and failed `AtMostOneEffectiveOwner` in 22 states with `ENFORCE_EXTERNAL_FENCE=FALSE` — confirming external fencing was strictly necessary without timers.)*

---

## 8. Related Documentation & Source References

- Ground-truth `v0.3.9` extraction & bug catalog: [`../PROTOCOL_MODEL.md`](../PROTOCOL_MODEL.md)
- `v0.3.9` TLA+ suite & bug reproduction README: [`../README.md`](../README.md)
- Companion cluster documentation: [`../../docs/clustering-protocol.md`](../../docs/clustering-protocol.md) and [`../../docs/clustering.md`](../../docs/clustering.md)
- Primary production code (**live `v0.4.0` commit `f65bdd1`**; §1.1 and §3.3 `v0.3.9` root-cause citations refer to commit `31e2441`):
  - `host/usr/lib/systemd/pod-mesh-ctl` (**7,192 lines**) — `PodWireState` (`107–118`), `ReconcilerState` (`251–269`), `atomic_write_durable` (`367–391`), `mark_anchor_boot_ready` / `init_anchor_boot_cooldown` (`394–425`), `check_fencing_inequality` (`563–600`), `load_reconciler_state` / `save_reconciler_state` (`631–753`), `compute_spillover_topology` (`1218–1283`), `load_mesh_config` (`1311–1438`), `pack_pod_nlri_fields` / `unpack_safi133_fields` / `encode_safi133_nlri` (`1806–1866`), `build_bgp_open_and_keepalive` (`2046–2072`), `build_notify_packet` (`2115–2216`), `_fetch_bgpd_outputs` / `parse_frr_vtysh_stream` (`2359–2481`), `compute_reconcile_plan` (`2484–3604`), `_index_safi_rib_v04` (`3607–3748`), `_emit_spillover_route_maps` / `compose_frr_config` (`3987–4252`), `cmd_bootstrap` (`4766–4871`), `cmd_notify` (`4975–5310`), `cmd_evict` (`5336–5404`), `_build_initial_speak_snapshot` / `_build_initial_speak_updates` / `cmd_speak` (`5883–6353`), `consume_bmp_events_with_peers` (`6469–6492`), `reconcile_once` (`6636–6794`), `compute_bmp_wait_ms` (`6813–6823`), `compute_eor_sync_window_ms` (`6826–6831`), `cmd_bmp` (`6834–7034`).
  - `host/usr/lib/systemd/pod-runtime` (**3,735 lines**) — `-M bmp` injection (`1298–1299, 1458–1460`), `compose-frr` interception (`2614–2616`), and `mesh-*` dispatch (`3729–3730`).
