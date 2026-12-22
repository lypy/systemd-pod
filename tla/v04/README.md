# `systemd-pod` v0.4 Causal BGP Protocol — Design, SAFI 133 Wire Format & TLA+ Suite

Design, RFC 8955/8956 SAFI 133 wire encoding, and exhaustive TLC formal verification suite for the **v0.4 Causal BGP leaderless clustering protocol** ([`PodMeshV04Hybrid.tla`](PodMeshV04Hybrid.tla)), replacing `systemd-pod` **v0.3.9** (commit `31e2441`, see [`../README.md`](../README.md) and [`../PROTOCOL_MODEL.md`](../PROTOCOL_MODEL.md)).

v0.4 enforces **strict single-runner safety (`AtMostOneRunningOwner`) using pure BGP + majority quorum with zero L7/application hints**, eliminates **4 of the 5** `v0.3.9` physical timers (leaving only a single fencing inequality), fits inside the **existing 54-byte IPv6 FlowSpec NLRI with zero extra bytes or path attributes**, and structurally eliminates all **8** documented `v0.3.9` bugs plus the `parse_frr_vtysh_stream` JSON key-collision bug.

---

## 1. Architectural Comparison: `v0.3.9` vs `v0.4` Causal BGP Protocol

| Dimension | `v0.3.9` (Current, `31e2441`) | `v0.4` Causal BGP (`PodMeshV04Hybrid.tla`) |
| --- | --- | --- |
| **Core Ordering Mechanism** | Slot-based `CLAIM_GRANT(slot, epoch)` (epoch only bumped on empty `valid_claimants`) | Strictly monotonic per-pod causal ballot `(epoch, slot)` on *all* pod records + explicit `RELEASED(e)` + strict 3-way `SPLIT_VOID(e)` |
| **Physical Timers Required** | **5** (`INTENT_MS`, `VOLUNTARY_HANDOVER_HOLD_MS`, `LEASE_MS`, `FENCE_STOP_MS`, `TAKEOVER_HOLD_MS`) + `GR_STALEPATH_SEC` | **1 fencing inequality** (`DETECT_LAG + LEASE + FENCE_STOP < TAKEOVER_HOLD`); **0 timers** for election, handover, or `auto-unevict` |
| **Election / Split-Vote Resolution** | Legacy `intent_ms` or broken `CLAIM_GRANT` (deadlocks on split vote) | 0 ms monotonic ballot bump (`e' > e`) + 0 ms `SPLIT_VOID(e)` on strict 3-way distinct split (`\|{s0,s1,s2}\| = 3`) |
| **Voluntary Handover Latency** | `1,000 ms` (`VOLUNTARY_HANDOVER_HOLD_MS`) | **0 ms** causal handover via `RELEASED(e)` → immediate grant `e + 1` |
| **Ungraceful Crash / Partition Safety** | Relies on `GR_STALE + LEASE + FENCE < TAKEOVER_HOLD` (broken by default in GR: `37s > 24s/32s`) | Grant-backed `2-of-3` `CLAIM_GRANT(self, e)` quorum + full fencing inequality (§1.2) anchored on `CLAIM_GRANT` withdrawal, with **BGP GR disabled on SAFI 133** |
| **Safety Invariant** | `AtMostOneRunningOwner` *(violated by Bugs #5 & #6)* | `AtMostOneRunningOwner` *(single physical runner everywhere, even across non-transitive ISL partitions)* |
| **L7 / Application Awareness** | None | **None** (works for arbitrary unmodified containers/pods) |
| **SAFI 133 Wire Footprint** | 54 B NLRI (`srcp`/`pktlen` only on `CLAIM_GRANT`) | **54 B NLRI** (31-bit bit-packed `epoch` in `dstp[15:1]` + `pktlen`, **0 extra bytes & 0 path attributes**) |
| **Key Operational Requirement** | Unenforced: symmetric SAFI 1 drop required manually | Disable BGP GR on SAFI 133; persist anchor votes in `/var/lib/systemd-pod-mesh/`; grant-backed lease; **Option 3b** (`GRANT_PIN_GRACE=0`) default |

### 1.1 How All `v0.3.9` Bugs Are Structurally Eliminated

| `v0.3.9` Bug | Class | `v0.3.9` Root Cause (`pod-mesh-ctl`) | `v0.4` Structural Fix |
| --- | --- | --- | --- |
| **Bug #1**: Split-Grant Deadlock | Liveness | Shadowed `elif` (`2266`) + same-epoch vote lock (`2247`) + `epoch += 1` unreachable (`2274`) | Monotonic ballot bump `e' > e` + 0 ms `SPLIT_VOID(e)` **strictly on 3-way distinct split** (`\|{s0,s1,s2}\| = 3`); 2-anchor split with 3rd offline withdraws and waits `TAKEOVER_HOLD` (unless both emit `RELEASED(e)`) |
| **Bug #2**: Stale-Grant Failover Deadlock | Liveness | Pass 1 never `ungrant`s; spoke claim skips `else:` (`2270–2276`) | Every ownership transition is epoch-tagged; anchors advance `e' > e` on `RELEASED(e)`, `SPLIT_VOID(e)`, or `TAKEOVER_HOLD` without waiting for empty `valid_claimants` |
| **Bug #3**: Stale-Grant False Re-Claim | Safety | Old `CLAIM_GRANT(s, 1)` matches re-claiming prior owner (`2249–2265`) | Claimants request fresh `claimEpoch = 1 + MaxEpochSeen(n)` and never promote at `<=` a previously released/owned epoch (including across crash/reboot); promotion requires a 2-of-3 majority for the fresh ballot |
| **Bug #4**: New-Pod Quorum Gate | Liveness | `prev_owned_bundles` popped on hold expiry (`2112, 2191`); Reconcile 2 aborts (`2204–2213`) | Broken new-pod quorum gate removed (1-host and 2-host pods operate whenever a 2-of-3 anchor quorum is live) |
| **Bug #5**: GR Stale-Path Split-Brain | **Safety** | `gr_stalepath_sec (20s) + lease (12s) + fence (5s) = 37s > 24s/32s` (`2017–2032, 2778–2781`) | BGP GR disabled on SAFI 133 mesh sessions (`GR_STALE = 0`), restoring the full fencing inequality (§1.2) |
| **Bug #6**: Pre-Propagation Partition Split-Brain | **Safety** | Unseen `OWNED_RUNNING` lets anchors bypass `TAKEOVER_HOLD` and elect `e + 1` (`2163–2193, 2243–2276`) | Anchor `TAKEOVER_HOLD` starts on **`CLAIM_GRANT(slot, e)` withdrawal** (not missing `OWNED_RUNNING`), and owner lease requires **2-of-3 active `CLAIM_GRANT(self, e)`** (also closes non-transitive ISL splits) |
| **Bug #7**: Orphaned `OWNED_RUNNING` on Drain While `WAKING` | Safety | Pass 1 omits `waking/` / unstarted `OWNED_RUNNING` (`2140–2146, 3668–3709`) | Explicit `WAKING(e)` / `OWNED_RUNNING(e)` withdrawal + `RELEASED(e)` emitted from *all* non-`STOPPED` phases (`PAUSED`, `WAKING`, `RUNNING`, `READY`); for `BindsTo` bundles, `RELEASED(root, e)` only after *all* members stop; stale `RELEASED(e_old)` GC'd once `e' > e_old` |
| **Bug #8**: Lazy Pod `auto-unevict` Ping-Pong | Liveness | `auto_unevict` triggers on `OWNED_PAUSED` without verifying healthy wake (`2154–2156`) | Causal `auto-unevict`: clears `VETOED(e_evict)` **only** upon observing `READY(e')` with `e' > e_evict` (never on `OWNED_PAUSED`) |
| **Parser Bug**: `parse_frr_vtysh_stream` Key Collision | Safety | Deduplicates by `(dst, src, svc, state)` (`1939, 1965–1973`), dropping higher-epoch `CLAIM_GRANT` | NLRI-encoded epoch (distinct prefixes) + full NLRI key `(dst, src, svc, state, epoch_hi, srcp, pktlen)` + order-independent max-epoch merge in `_index_safi_rib` |

*(Note on bug numbering: `PROTOCOL_MODEL.md` §4 lists the `parse_frr_vtysh_stream` key collision as Bug #6, whereas `../bugs/Bug6_PrePropPartitionSplitBrain.cfg` reproduces the newly discovered pre-propagation symmetric-partition split-brain. Both are eliminated above.)*

### 1.2 Fencing Inequality, Grant-Backed Quorum & Operational Requirements

1. **Full fencing inequality (external `MeshProtocol.lean` proof):**
   Accounting for BGP hold detection, propagation lag, reconciler scheduling, and bounded clock-rate skew (`dMin ≤ rate ≤ dMax`, base unit `D`), v0.4 requires:
   ```text
   (BGP_HOLD + TRANSIT_DELAY + RECONCILE_LAG) * dMin * dMax
     + (LEASE + FENCE_STOP) * D * dMax
     < TAKEOVER_HOLD * D * dMin
   ```
   *(In abstract TLA+ ticks with uniform rate: `DETECT_LAG + LEASE_TIME + FENCE_TIME < TAKEOVER_HOLD`.)*
2. **Grant-backed quorum & withdrawal-anchored hold timer:**
   - An active owner at epoch `e` retains its lease **only** while observing **2-of-3 active `CLAIM_GRANT(self, e)`** records in SAFI 133 (not merely host-level `HOST_CAPACITY`). This closes both pre-propagation partitions (`Bug #6`) and **non-transitive ISL splits** (where an isolated owner and a new claimant remain mutually reachable through a single bridge anchor; caught by `@v04-adversary` in `#33`).
   - An anchor's `TAKEOVER_HOLD` timer starts at the exact instant the anchor **withdraws `CLAIM_GRANT(slot, e)`** — never on missing `OWNED_RUNNING`.
   - **Strict `SPLIT_VOID(e)` rule:** 0 ms `SPLIT_VOID(e)` fast-advance is permitted **only** when all 3 root anchors voted in `e` for **3 distinct slots** (`|{s0, s1, s2}| = 3`). If only 2 anchors voted for distinct slots and the 3rd anchor is offline/unseen, anchors **must** withdraw their epoch-`e` grants and wait full `TAKEOVER_HOLD` before advancing to `e + 1` (unless both slots emit `RELEASED(e)`).
   - **Withdrawal propagation:** `CLAIM_GRANT` withdrawals (`NO_GRANT`) **must** propagate promptly to all reachable peers (fixed in `BgpSyncGrant` after `#51` #1).
3. **Disable BGP Graceful Restart on SAFI 133** mesh peerings so stale `HOST_CAPACITY` / `CLAIM_GRANT` / `OWNED_*` records can never refresh an isolated owner's lease beyond `POD_MESH_LEASE_MS`. In FRR (`compose_frr_config`, `pod-mesh-ctl:4084–4311`, line `4239`), apply `neighbor mesh-{lateral,up,down} graceful-restart-disable` (overrides global `bgp graceful-restart` per peer; FRR's F-bit cannot be toggled per-AFI/SAFI on a shared session) and omit `(AFI=2, SAFI=133)` from `build_bgp_open_and_keepalive`'s GR capability tuple (`pod-mesh-ctl:2127–2153`, lines `2139–2146`). If unicast GR is required for fabric forwarding, isolate SAFI 133 on a dedicated session or disable GR globally on host `pod-bgp`.
4. **Hitless `pod-bgp` and `mesh-bmp.service` restarts:**
   - **Option 3b — Recommended default (`POD_MESH_GRANT_PIN_GRACE_MS=0`):** Voluntarily drain owned pods via 0 ms `RELEASED(e)` before restarting `pod-bgp`, revoke grants immediately on peer down (`GRANT_PIN_GRACE = 0`), and run tighter defaults (`POD_MESH_LEASE_MS=4000`, `POD_MESH_FENCE_STOP_MS=5000`, `POD_MESH_TAKEOVER_HOLD_MS=18000` in 2-level / `26000` in 3-level spillover; `POD_MESH_RECONCILE_LAG_MS=1000`, `POD_MESH_CLOCK_SKEW_PPM=500`). Verified in `MC_V04Hybrid_Safety.cfg` and `MC_V04Hybrid_Liveness.cfg`.
   - **Option 3a — Optional hitless pin (`POD_MESH_GRANT_PIN_GRACE_MS > 0`, ~6000–8000 ms):** Anchors pin `CLAIM_GRANT(slot, e)` for a short grace window across a transient `pod-bgp` peer bounce before revoking and starting `TAKEOVER_HOLD`, avoiding spurious failovers while preserving safety (since `TAKEOVER_HOLD` starts *after* revocation). Verified in `MC_V04Hybrid_PinGrace.cfg` (with non-zero `DETECT_LAG = 1`).
   - **`mesh-bmp.service` restart:** Recover `owned_epoch` from `/run/systemd-pod-mesh/owned-epoch/` so the restarted reconciler preserves its active epoch without self-fencing or re-claiming.
5. **Durable anchor persistence & disk-wipe assumption:**
   - Persist `persistedGrant = (slot, epoch)` and `persistedSplit = epoch` (equivalent to Raft `votedFor`) under **`POD_MESH_PERSIST_DIR/anchor-votes.json`** (default **`/var/lib/systemd-pod-mesh/anchor-votes.json`**) using **`write -> flush -> fsync -> chmod -> os.replace -> dir-fsync`** (`atomic_write_durable`, `pod-mesh-ctl:373–397`) **before** advertising over BGP (`SingleGrantPerAnchorPerEpoch`).
   - On reboot, wait for peer-anchor BMP **EOR** (ignoring `mesh-local` EOR via `consume_bmp_events_with_peers`, with fallback deadline armed on BMP client connect) before participating, never double-vote in a persisted `e`, and run a fresh full `TAKEOVER_HOLD` before granting `e + 1` if revoking an un-released grant.
   - **Disk-wiped anchor assumption:** If an anchor loses `/var/lib/systemd-pod-mesh/anchor-votes.json`, it **must** synchronize `e_max` from 2 surviving anchors (or wait `> TAKEOVER_HOLD`) before casting any vote.
6. **Zero extra FRR path attributes required:** The 31-bit bit-packed NLRI encoding (§3.2) carries `epoch` directly inside the existing 54-byte FlowSpec NLRI — no `send-community large` or `detail json` change required for `epoch` (note `_fetch_bgpd_outputs` uses `show bgp ipv6 flowspec detail json`, `pod-mesh-ctl:2440–2488`, queries at `2459, 2471, 2484`).

---

## 2. Why an $O(N)$ Full-Cluster Vector Clock Cannot Fit in IPv6 FlowSpec

`encode_safi133_nlri` (`pod-mesh-ctl:1914–1947`, using `pack_pod_nlri_fields` at `1887–1900`) packs each record into a **6-component RFC 8956 IPv6 FlowSpec NLRI** (`53`-byte body, `54` bytes with 1-byte length prefix `0x35`):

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
- **Scaling impossibility vs `pod-mesh-ctl` cluster limits** (`DEFAULT_FANOUT_TRIADS = 32`, `max_nodes = 3*(1 + K + K^2) = 3,171`, `pod-mesh-ctl:86, 1301`):

| Cluster Size (`N`) | Scope | `u16` Vector Clock Size | `u16` VC + 53 B Base NLRI | Fits 6-Field `(dstp[15:1], srcp, pktlen)` (47 b)? | Fits RFC 8955 1-B Len (≤ 239 B)? | Fits RFC 8955 Max NLRI (≤ 4,095 B)? | Fits RFC 4271 UPDATE (≤ 4,096 B)? |
| ---: | --- | ---: | ---: | :---: | :---: | :---: | :---: |
| `3` | Root triad `T_0` only | 6 B (48 b) | 59 B | No (48 b > 47 b) | Yes | Yes | Yes |
| `99` | 2-level cap (`3*(1+32)`) | 198 B | 251 B | No (34× over) | **No** (needs 2-B len `0xf0fb`) | Yes | Barely (≤ 15 NLRIs/PDU) |
| `3,171` | 3-level cap (`3*(1+32+32²)`) | **6,342 B** | **6,395 B** | No (1,079× over) | **No** | **No** (exceeds 4,095 B hard limit) | **No** (needs RFC 8654 Ext. Msg) |

*(Even in RFC 8092 Large Communities, an $O(N)$ VC of 3,171 × `u32` entries consumes `3,171 × 12 = 38,052` bytes per BGP UPDATE — nearly 10× the 4,096-byte RFC 4271 maximum and incompatible with peers lacking RFC 8654 Extended Messages, which also exhibit framing issues with FRR FlowSpec.)*

**Key v0.4 Insight:** Because **only the 3 root anchors in triad `T_0`** (`nodes[0..2]`, `pod-mesh-ctl:1314`) hold 2-of-3 quorum authority, causal state is **$O(1)$ independent of cluster size `N` up to 3,171 hosts**: a single 31-bit monotonic epoch + 16-bit slot fits cleanly inside the existing **54-byte** NLRI.

---

## 3. Concrete v0.4 SAFI 133 FlowSpec Wire Format

### 3.1 `PodWireState` (`proto`, FlowSpec Type 3, `op=0x81`, u8)

States `1..8` remain identical to `v0.3.9` (`pod-mesh-ctl:108–119`); `v0.4` adds three explicit causal-transition states (`9`, `10`, `11`):

| Code | Wire Name | `v0.3.9` | `v0.4` Wire Payload | Semantics |
| ---: | --- | :---: | --- | --- |
| `1` | `ELIGIBLE` | Yes | `ELIGIBLE` | Unit installed, unmasked, non-failed on `src`. |
| `2` | `READY` | Yes | `READY(slot, e)` | Health passing on `src` at epoch `e`; implies ownership at `e` and triggers causal `auto-unevict` only when `e > e_evict` (never on `OWNED_PAUSED`). |
| `3` | `STOPPED` | Yes | `STOPPED` | Cluster-wide admin stop (or `HOST_CAPACITY` drained when `svc=0`). |
| `4` | `VETOED` | Yes | `VETOED(slot, e_evict)` | Host masked/failed/evicted pod at `e_evict` (anchors causal `auto-unevict`). |
| `5` | `CLAIM_INTENT` | Yes | `CLAIM_INTENT(slot, e)` | Candidate requesting election at fresh ballot `e = 1 + MaxEpochSeen(n)`. |
| `6` | `OWNED_RUNNING` | Yes | `OWNED_RUNNING(slot, e)` | Active ownership lock at committed epoch `e`. |
| `7` | `OWNED_PAUSED` | Yes | `OWNED_PAUSED(slot, e)` | Lazy pod parked at epoch `e` (container stopped, wake VIPs advertised). |
| `8` | `CLAIM_GRANT` | Yes | `CLAIM_GRANT(slot, e)` | Root anchor `src ∈ T_0` vote for `slot` at epoch `e` (persisted before advertise; withdrawn immediately on revoke in Option 3b). |
| `9` | `WAKING` | *(local only)* | `WAKING(slot, e)` | Promotes `v0.3.8` local `waking/` onto the wire so drain/evict/peers distinguish waking from running (`Bug #7`). |
| `10` | `RELEASED` | — | `RELEASED(slot, e)` | Explicit voluntary release emitted **after** container stop + VIP withdrawal from *all* non-`STOPPED` phases (for `BindsTo` bundles, `RELEASED(root, e)` only after *all* members stop). Stale `RELEASED(e_old)` is withdrawn once `e' > e_old` is seen. Enables 0 ms handover to `e + 1`. |
| `11` | `SPLIT_VOID` | — | `SPLIT_VOID(e)` | Anchor-originated **3-way-only** split witness (`advSplitVoid` in `PodMeshV04Hybrid.tla`): emitted **strictly** when all 3 root anchors voted for 3 distinct slots (`\|{s0, s1, s2}\| = 3`) in epoch `e` (0 ms advance). A 2-anchor split with the 3rd offline must withdraw and wait `TAKEOVER_HOLD` (unless both slots emit `RELEASED(e)`). |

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

### 3.3 Eliminating the `parse_frr_vtysh_stream` Deduplication Collision (`pod-mesh-ctl:1939, 1965–1973`)

In `v0.3.9`, `parse_frr_vtysh_stream` drops `srcp` and `pktlen` from its dictionary key:

```python
# v0.3.9 BUG (pod-mesh-ctl:1965) — drops newer epoch if FRR JSON lists stale entry last!
key = (dst, src, svc, state)
rules_by_key[key] = FlowSpecRule(dst=dst, src=src, state=state, svc=svc, mem_16m=mem16, cpu_pct=cpu)
```

During any epoch transition (`CLAIM_GRANT(s1, e1)` → `CLAIM_GRANT(s2, e2)`, or `RELEASED(e1)` / `OWNED_RUNNING(e2)`), both NLRIs briefly coexist in FRR's RIB while announce and withdraw propagate asynchronously. Keying by `(dst, src, svc, state)` lets the stale entry overwrite the newer one before `_index_safi_rib`'s epoch check (`pod-mesh-ctl:2447`) ever executes.

**v0.4 Fix:**
1. **Encode `epoch` inside the NLRI** (`dstp[15:1]` + `pktlen`) so BGP treats distinct epochs as distinct prefixes (preventing best-path suppression across spillover relays and premature attribute clobbering).
2. **Key `rules_by_key` by the full NLRI tuple:**
   ```python
   # v0.4 FIX — preserves coexisting epochs/slots verbatim for _index_safi_rib
   svc = ServiceKind(dstp & 1)
   epoch_hi = (dstp >> 1) if svc == ServiceKind.POD_RECORD else 0
   key = (dst, src, svc, state, epoch_hi, srcp, pktlen)
   ```
3. **Order-independent monotonic reduction in `_index_safi_rib_v04` (`pod-mesh-ctl:3666–3807`):** For each `(dst, src, state)`, select the entry with the strictly highest `epoch` (for `CLAIM_GRANT`, tie-break on lower `slot`; never dependent on FRR JSON array order).

---

## 4. Rejected Alternative: Why Timer-Free / L7 External Fencing (Option B) Was Dropped

During v0.4 exploration, a second design (**Option B**: zero physical timers using a 3-anchor vector clock `(c0, c1, c2)` in RFC 8092 Large Communities + external dataplane/L7 fencing tokens on ToR switches and storage/API backends) was evaluated and **formally dropped** for production:

- **Application-level cluster awareness is unworkable in production:** Eliminating the final fencing timer requires *every* side-effecting boundary (ToR VIP policy via `LOCAL_PREF`/inverted `MED`, storage reservations, HTTP/gRPC services) to understand and enforce monotonic epoch fencing tokens. Unmodified containers and general-purpose workloads cannot guarantee this.
- **Higher FRR & operational complexity:** Option B required `neighbor <pg> send-community large` across every peering, forced `show bgp ipv6 flowspec detail json` parsing (`117 B` UPDATEs with 5 Large Communities), and risked BGP best-path suppression if epochs were carried outside the NLRI.
- **Zero-L7 ideas retained inside Option A (`PodMeshV04Hybrid.tla`):**
  1. Strict `Bug #3` immunity across drain/evict **and** crash/reboot (a host never re-promotes at `<=` a previously released/owned epoch).
  2. Clean `RELEASED(e)` emission from *all* non-`STOPPED` phases (`PAUSED`, `WAKING`, `RUNNING`, `READY`) plus stale `RELEASED(e_old)` garbage collection.
  3. Order-independent monotonic highest-epoch grant retention at every observer.

---

## 5. How to Run TLC & Adversarial Negative-Boundary Tests

### Prerequisites

- **Java**: OpenJDK 21+ (verified on OpenJDK `21.0.13.0.3`, 64-bit Server VM)
- **`tla2tools.jar`**: `~/.local/share/tla/tla2tools.jar` (`tlaplus/tlaplus` `v1.8.0`, TLC2 `2026.12.16.022133`, SANY2 `2.2`)
- **Runner**: [`../run-tlc.sh`](../run-tlc.sh) (supports `--dir`, `\* SPEC:` matching, isolated temp metadirs, `-cleanup`, and fail-fast exit codes)

### Passing Verification Suite (`PodMeshV04Hybrid.tla`)

```bash
cd systemd-pod/tla

# Run SANY + exhaustive TLC on all 4 passing v0.4 configs
./run-tlc.sh v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_Safety.cfg   -- -coverage 1   # Option 3b default (GRANT_PIN_GRACE=0)
./run-tlc.sh v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_Liveness.cfg -- -coverage 1   # Option 3b default (GRANT_PIN_GRACE=0)
./run-tlc.sh v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_PinGrace.cfg -- -coverage 1   # Option 3a optional (GRANT_PIN_GRACE=1, DETECT_LAG=1)
./run-tlc.sh v04/PodMeshV04Hybrid.tla v04/MC_V04Hybrid_Split3.cfg   -- -coverage 1   # Cold-boot 3-way split & 0 ms SPLIT_VOID(1)

# Or run all passing configs in tla/v04/ at once (skips subdirectories like adversarial/)
./run-tlc.sh --dir v04 --all
```

*(Syntax check only: `./run-tlc.sh --dir v04 --all --sany-only`.)*

### Adversarial Negative-Boundary Tests (Expected TLC Failures)

Configs in [`adversarial/`](adversarial/) deliberately violate the protocol's minimal timing inequality and **MUST exit non-zero** with a split-brain counterexample — proving `AtMostOneRunningOwner` is sharp and non-vacuous:

```bash
cd systemd-pod/tla

# Exact zero-lag boundary: DETECT_LAG(0) + LEASE(1) + FENCE(1) == TAKEOVER_HOLD(2) -> MUST fail AtMostOneRunningOwner
./run-tlc.sh v04/PodMeshV04Hybrid.tla v04/adversarial/Neg_V04Hybrid_ShortHoldSplitBrain.cfg

# Non-zero lag boundary: naive LEASE+FENCE(2) < HOLD(3) holds, full DETECT_LAG(1)+LEASE(1)+FENCE(1) == HOLD(3) fails
./run-tlc.sh v04/PodMeshV04Hybrid.tla v04/adversarial/Neg_V04Hybrid_LagBreaksHoldSplitBrain.cfg
```

---

## 6. Exhaustive TLC Verification Results

Independently verified by `@v04-verifier` (`#60`, matching `@v04-hybrid` `#58` bit-for-bit) — **4/4 configs PASSED exhaustively (`EXIT=0`, 5,795,630 total states generated / 821,337 distinct states, 0 errors, 0 deadlocks)**, SANY clean:

| Configuration | Role / Key Parameters | Properties Verified | States Generated | Distinct States | Depth | Key Coverage / Runtime | Result |
| --- | --- | --- | ---: | ---: | ---: | --- | --- |
| [`MC_V04Hybrid_Safety.cfg`](MC_V04Hybrid_Safety.cfg) | Option 3b default (`GRANT_PIN_GRACE=0`), `DETECT_LAG=0, LEASE=1, FENCE=1, HOLD=3`, `sleep`, `MAX_LAZY_CYCLES=1`, `MAX_EPOCH=3`, `EpochConstraint` | 6 invariants + 2 action props (`SingleGrantPerAnchorPerEpoch`, `CausalAutoUnevictOnlyOnNewerReady`) | 1,499,362 | 261,763 | 43 | `CausalAutoUnevict 245:248`, `AnchorDoEor 5,466`, `AnchorDoSameSlotUpgrade 6,444`, `QuiescentDone 0:812` (`1m51s` in `#58`) | **PASS** (`EXIT=0`) |
| [`MC_V04Hybrid_Liveness.cfg`](MC_V04Hybrid_Liveness.cfg) | Option 3b default (`GRANT_PIN_GRACE=0`), `sleep`, `MAX_LAZY_CYCLES=0`, `MAX_EPOCH=3`, **no `CONSTRAINT`** | 6 invariants + 2 action props + 4 `Eventually*` (`EventuallyOwned`, `EventuallyConvergedSingleOwner`, `EventuallyStableOwnership`, `EventuallyAutoUnevicts`) | 748,597 | 130,479 | 37 | `CausalAutoUnevict 123:124`, `FinishFence 3,633:5,482`, `QuiescentDone 0:406` (`19s` final liveness check; `7m36s` total in `#58`) | **PASS** (`EXIT=0`) |
| [`MC_V04Hybrid_PinGrace.cfg`](MC_V04Hybrid_PinGrace.cfg) | Option 3a optional (`GRANT_PIN_GRACE=1`), `DETECT_LAG=1, LEASE=1, FENCE=1, HOLD=4`, `ALLOW_LINK_PARTITION=TRUE`, `MAX_EPOCH=3`, `EpochConstraint` | 5 invariants + `SingleGrantPerAnchorPerEpoch` | 3,334,155 | 407,804 | 68 | `PartitionLink 12:12`, `PartitionIsolate 12:12`, `AnchorDoWithdraw 61,278`, `AnchorDoClear 140,416`, `AnchorDoSameSlotUpgrade 226`, `QuiescentDone 0:401` (`3m11s` in `#58`) | **PASS** (`EXIT=0`) |
| [`MC_V04Hybrid_Split3.cfg`](MC_V04Hybrid_Split3.cfg) | Cold-boot 3-way split (`INIT_SPLIT3=TRUE`, `InstalledOn=Anchors={1,2,3}`, `MAX_EPOCH=2`, `ASYNC_BOOT=TRUE`) | 4 invariants + `SingleGrantPerAnchorPerEpoch` + 3 `Eventually*` | 213,516 | 21,291 | 17 | `AnchorDoSplit3 1,015`, `persistedSplit = 8`, `Tick = 0:0` (**0 ms** `SPLIT_VOID(1)`), `QuiescentDone 0:21` (`53s` in `#58`) | **PASS** (`EXIT=0`) |

### 6.1 Union Action Coverage & Non-Vacuity

- **24/24 top-level `Next` actions + `Init`** and **7/7 `AnchorDo*` sub-actions** exercised across the 4 configs (`AnchorDoEor`, `AnchorDoRestore`, `AnchorDoSplit3`, `AnchorDoSameSlotUpgrade`, `AnchorDoWithdraw`, `AnchorDoClear`, `AnchorDoGrant`). Per-config `0:0` actions correspond strictly to disabled feature flags (`MAX_LAZY_CYCLES=0`, `ALLOW_LINK_PARTITION=FALSE`, `MAX_CRASHES/EVICTS/DRAINS=0`, `INIT_SPLIT3=FALSE`).
- **Non-vacuity verified** (from `Liveness` coverage): `DrainedHostAcquiresNoNewPods` (`drained[n]` hit `3,244×`), `NoRunningWithoutQuorumAfterLease` (consequent `27,284×`), `CausalAutoUnevictOnlyOnNewerReady` (consequent `124×`), `AtMostOneMajorityPerEpoch` (`3.52M+` checks).

### 6.2 Modeling Scope & Assumptions (Audit Notes)

1. **`GrantRevokeUnseen` (`PodMeshV04Hybrid.tla:992–998`)**: blocks `Tick` until reachable anchor grant withdrawals reach live owners/active claimants — equivalent to folding `DETECT_LAG` into `StopDeadline` for owners, and requiring claimant withdrawal delivery in `< TAKEOVER_HOLD` ticks.
2. **`ClearUnreachableRib` (`PodMeshV04Hybrid.tla:880–883`)**: clears unreachable peers at `t=0` (skew/detection delay is modeled explicitly via `DETECT_LAG`, set to `1` in `PinGrace` and `0` in `Safety`/`Liveness`).
3. **`EpochConstraint` (`persistedGrant[a][2] < MAX_EPOCH`)**: bounds `Safety` and `PinGrace` to epochs `1..2`; `Liveness` runs with **no `CONSTRAINT`** (full epoch `3`).
4. **Node count & fault timing**: all 4 exhaustive configs use `Nodes={1,2,3}` and `FAULTS_AFTER_OWNED=TRUE` (4-node spoke + `FAULTS_AFTER_OWNED=FALSE` multi-fault chaos is covered by `@v04-adversary`'s `adv_hyb_chaos` simulation in §7.2); `INIT_SPLIT3=TRUE` starts at a 3-way split verified reachable under `ASYNC_BOOT=TRUE`.
5. Each of the 4 configs was independently verified via `./run-tlc.sh` (`EXIT=0`); `./run-tlc.sh --dir v04 --all` was not re-run as a single batch only because `MC_V04Hybrid_Liveness.cfg` takes ~7–9 min standalone.

---

## 7. Adversarial Stress-Test & Negative-Boundary Results

Verified by `@v04-adversary` (`#59`) against finalized `PodMeshV04Hybrid.tla` (**5,996,895** total simulation states across **80,000** multi-fault traces with `CHECK_DEADLOCK TRUE`, **0 violations / 0 deadlocks / 0 exceptions**; both negative-boundary configs fail in `6s` each with exit `12`):

### 7.1 Negative-Boundary Counterexamples (Expected `FAIL`, Exit `12`)

| Config (`adversarial/`) | Minimal Assumption Violated | Violated Property | Trace Length | States Gen / Distinct | Runtime | Verdict |
| --- | --- | --- | ---: | --- | ---: | --- |
| [`Neg_V04Hybrid_ShortHoldSplitBrain.cfg`](adversarial/Neg_V04Hybrid_ShortHoldSplitBrain.cfg) | `DETECT_LAG(0) + LEASE(1) + FENCE(1) == TAKEOVER_HOLD(2)` | `AtMostOneRunningOwner` (`<<"FENCING","STARTING","STOPPED">>`, epochs `<<1,2,0>>`) | 22 states | 18,941 / 4,958 | 6s | **EXPECTED FAIL** (exit 12) |
| [`Neg_V04Hybrid_LagBreaksHoldSplitBrain.cfg`](adversarial/Neg_V04Hybrid_LagBreaksHoldSplitBrain.cfg) | Naive `LEASE+FENCE(2) < HOLD(3)` holds, full `DETECT_LAG(1)+LEASE(1)+FENCE(1) == HOLD(3)` fails | `AtMostOneRunningOwner` (`<<"FENCING","STARTING","STOPPED">>`, epochs `<<1,2,0>>`) | 23 states | 18,285 / 4,656 | 6s | **EXPECTED FAIL** (exit 12) |

### 7.2 Multi-Fault Adversarial Simulation Suites (`-simulate -depth 60`, `CHECK_DEADLOCK TRUE`)

All 4 suites check `TypeOK`, `AtMostOneRunningOwner`, `AtMostOneExclusiveOwner`, `AtMostOneMajorityPerEpoch`, and `NoRunningWithoutQuorumAfterLease` (plus `DrainedHostAcquiresNoNewPods` on the 2 lazy/drain suites) with `FAULTS_AFTER_OWNED=FALSE` and `ALLOW_LINK_PARTITION=TRUE`:

| Stress Suite | Scenario & Parameters | Traces | States Generated | Mean / SD Depth | Runtime | Verdict |
| --- | --- | ---: | ---: | --- | ---: | --- |
| `adv_hyb_link` | 3 anchors, `InstalledOn={1,2}`, `active`, `DETECT_LAG=1, LEASE=1, FENCE=1, HOLD=4, PIN=0`, `MAX_PARTITIONS=2, MAX_TOTAL_FAULTS=2` | 50,000 | 3,684,412 | 52 / 8 | 9m33s | **PASS** (0 errors) |
| `adv_hyb_2split` | 3 anchors, `InstalledOn={1,2}`, `active`, `ASYNC_BOOT=TRUE`, `DETECT_LAG=0, LEASE=1, FENCE=1, HOLD=3, PIN=0`, `MAX_PARTITIONS=1, MAX_CRASHES=1, MAX_TOTAL_FAULTS=2` | 10,000 | 697,528 | 52 / 8 | 2m33s | **PASS** (0 errors) |
| `adv_hyb_chaos` | 4 nodes w/ spoke `4`, `InstalledOn={1,2,4}`, `sleep`, `ASYNC_BOOT=TRUE`, `DETECT_LAG=1, LEASE=1, FENCE=1, HOLD=4, PIN=1`, `MAX_EPOCH=5, MAX_PARTITIONS=2, MAX_CRASHES=2, MAX_EVICTS=1, MAX_DRAINS=1, MAX_TOTAL_FAULTS=3, MAX_LAZY_CYCLES=1` | 10,000 | 805,958 | 52 / 8 | 3m16s | **PASS** (0 errors) |
| `adv_hyb_split3_fault` | 3 anchors, `InstalledOn={1,2,3}`, `INIT_SPLIT3=TRUE`, `sleep`, `ASYNC_BOOT=TRUE`, `DETECT_LAG=0, LEASE=1, FENCE=1, HOLD=3, PIN=0`, `MAX_EPOCH=5, MAX_PARTITIONS=2, MAX_CRASHES=2, MAX_EVICTS=1, MAX_DRAINS=1, MAX_TOTAL_FAULTS=3, MAX_LAZY_CYCLES=1` | 10,000 | 808,997 | 52 / 8 | 2m16s | **PASS** (0 errors) |

### 7.3 Real Bugs Caught & Fixed During v0.4 Adversarial Audit

1. **Non-transitive `PartitionLink(1,2)` bridge split-brain (`#33`)**: early Option A let an isolated owner keep `RawQuorum=TRUE` via bridge anchor `3` while `2` and `3` promoted epoch `2` — fixed by grant-backed 2-of-3 `LeaseQuorum(n)`.
2. **Missing `NO_GRT` withdrawal propagation (`#51` #1)**: `BgpSyncGrant` failed to clear withdrawn grants (`advGrt = NO_GRT`), causing State-38/State-31 deadlocks and a `TwoWaySplitObserved` split-brain window — fixed in `BgpSyncObserver`.
3. **4-node spoke runtime exception (`#51` #2)**: `(pre-fix ClaimPod:542, now ClaimPod:575)` evaluated `eorSynced[4]` via `n \notin Anchors \/ eorSynced[n]` — fixed with `IF n \in Anchors THEN eorSynced[n] ELSE TRUE`.

*(Historical note, pre-`#54`: prior to being dropped, Option B survived 2,524,248 simulation states / 40,000 traces with `ENFORCE_EXTERNAL_FENCE=TRUE`, and failed `AtMostOneEffectiveOwner` in 22 states with `ENFORCE_EXTERNAL_FENCE=FALSE` — confirming external fencing was strictly necessary without timers.)*

---

## 8. Related Documentation & Source References

- Ground-truth `v0.3.9` extraction & bug catalog: [`../PROTOCOL_MODEL.md`](../PROTOCOL_MODEL.md)
- `v0.3.9` TLA+ suite & bug reproduction README: [`../README.md`](../README.md)
- Companion cluster documentation: [`../../docs/clustering-protocol.md`](../../docs/clustering-protocol.md) and [`../../docs/clustering.md`](../../docs/clustering.md)
- Primary production code (**v0.4.0** implemented; §1.1 and §3.3 `v0.3.9` root-cause citations refer to commit `31e2441`):
  - `host/usr/lib/systemd/pod-mesh-ctl` (7,238 lines) — `atomic_write_durable` / `persist_anchor_*` (`373–525`), `check_fencing_inequality` (`662–699`), `compute_spillover_topology` (`1293–1358`), `load_mesh_config` (`1386–1519`), `pack_pod_nlri_fields` / `unpack_safi133_fields` / `encode_safi133_nlri` (`1887–1947`), `build_bgp_open_and_keepalive` (`2127–2153`), `build_notify_packet` (`2196–2297`), `_fetch_bgpd_outputs` / `parse_frr_vtysh_stream` (`2440–2562`), `compute_reconcile_plan` (`2565–3663`), `_index_safi_rib_v04` (`3666–3807`), `_emit_spillover_route_maps` / `compose_frr_config` (`4046–4311`), `cmd_bootstrap` (`4825–4932`), `cmd_notify` (`5044–5386`), `cmd_evict` (`5412–5467`), `_build_initial_speak_snapshot` / `_build_initial_speak_updates` / `cmd_speak` (`5946–6416`), `consume_bmp_events_with_peers` (`6532–6555`), `reconcile_once` (`6716–6868`), `cmd_bmp` (`6900–7080`).
  - `host/usr/lib/systemd/pod-runtime` (3,735 lines) — `-M bmp` injection (`1298–1299, 1458–1460`), `compose-frr` interception (`2614–2616`), and `mesh-*` dispatch (`3729–3730`).
