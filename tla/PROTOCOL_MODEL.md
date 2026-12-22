# `systemd-pod` v0.3.9 Leaderless Clustering Protocol — Ground-Truth Model for TLA+

**Source of truth:** `systemd-pod` commit `31e2441` (tag `v0.3.9`)  
**Primary implementation files:**
- `host/usr/lib/systemd/pod-mesh-ctl` (5,207 lines)
- `host/usr/lib/systemd/pod-runtime` (3,735 lines)

**Companion docs audited (discrepancies noted in §3):**
- `docs/clustering-protocol.md`
- `docs/clustering.md`

---

## 1. Protocol Evolution (`v0.3.1` → `v0.3.9`)

| Version | Commit | Key Protocol / State-Machine Changes |
| --- | --- | --- |
| `v0.3.1` | `4ca5758` | Atomic `_build_initial_speak_updates` snapshot before BGP OPEN; `Wants=%i.service` on `mesh-elect@.target`. |
| `v0.3.2` | `9a5a9b4` | Automatic unicast BGP wake-route advertisement (`4294967295:196:10`, next-hops `fd00::196` / `192.0.2.196`) from `cmd_speak`. |
| `v0.3.3` | `d933a04` | Clean idle-exit detection (`_is_clean_idle_shutdown`) in `cmd_health` so lazy pod idle exits pause instead of triggering eviction. |
| `v0.3.4` | `fe06129` | Run wake route / firewall sync in host netns (`nsenter --net=/proc/1/ns/net`) from `ExecStopPost`. |
| `v0.3.5` | `8aaecef` | `bgp graceful-restart` placed before neighbor lines in `compose_frr_config`. |
| `v0.3.7` | `490d11c` | Same-host lazy pod wake via `pod-wake0` dummy interface + `raw OUTPUT` `POD-MESH-WAKE` hook. |
| `v0.3.8` | `773eec5` | Local `waking` phase; `VOLUNTARY_HANDOVER_HOLD_MS = 1_000` (replacing 0 ms handover); `auto-unevict` after peer readiness/pause (`--sticky` opt-out); new-pod quorum gate before claiming never-owned bundles. |
| `v0.3.9` | `31e2441` | `cmd_evict` stops `mesh-elect@<unit>.target` *before* `systemctl mask --runtime` with dynamic stop timeout; dedicated `mesh-pre-withdraw` helper with masked-unit config fallback (`include_masked=True`). |

---

## 2. Exact Ground-Truth Specification (`v0.3.9`)

### 2.1 Cluster Topology, Slots, Roles & BGP Propagation

- **Slot-stable node list (`POD_MESH_NODES`)**: Every host carries an identical ordered list of IPv6 loopbacks plus tombstones (`-`, `none`, `null`, `tombstone` → `None`) parsed by `_normalize_node_slots` (`pod-mesh-ctl:787–811`).
- **Triads & tiers** (`_slot_tier_and_role`, `compute_spillover_topology`, `pod-mesh-ctl:814–896`):
  - Fan-out constant `K = POD_MESH_FANOUT_TRIADS` (default `32`, `pod-mesh-ctl:66`).
  - Hard cap: `3 * (1 + K + K^2)` slots (`838`).
  - `spillover_active = len(nodes_canon) > 3 * (1 + K)` (`855`).
  - **Tier 0 (`T_0 = nodes[0..2]`, role `anchor`)**: Up to 3 live root anchors (`anchors = [n for n in nodes_canon[:3] if n is not None]`, `851`). Must contain ≥ 1 live anchor (`852`). Full mesh laterally (`triad_peers = anchors \ {self_v6}`, `860`). Peers downward (`mesh_down`) to Tier 1 nodes (`nodes[3 : 3*(1+K)]` if spillover else `nodes[3:]`, `862–863`).
  - **Tier 1 (`T_1..T_K`, role `relay` if spillover else `spoke`)**: No lateral peering (`triad_peers = []`, `865`). Peers upward (`mesh_up`) to all live anchors in `T_0` (`866`). If `spillover_active`, peers downward (`mesh_down`) to its `K` child triads (`nodes[3*(K+1+(g-1)*K) : 3*(K+1+g*K)]`, `868–870`).
  - **Tier 2 (`T_{K+1}..T_{K+K^2}`, role `spoke`)**: No lateral or downward peering. Peers upward (`mesh_up`) to its 3-slot parent triad `T_{1 + (g - (K+1)) // K}` (`875–880`).
- **BGP Valley-Free Propagation Policy** (`_emit_spillover_route_maps`, `compose_frr_config`, `pod-mesh-ctl:2625–2896`):
  - **Important:** `v0.3.9` uses the *same* 3 peer groups (`mesh-lateral`, `mesh-up`, `mesh-down`) and RFC 8092 large communities in **both** 2-level and 3-level modes (`2723–2752`, `2814–2847`):
    - Ingress tagging: `mesh-down` → `4294967295:133:1` (`from-down`), `mesh-lateral` → `:2` (`from-lateral`), `mesh-up` → `:3` (`from-up`); prior tags stripped first (`2638–2646`).
    - Egress to `mesh-up` and `mesh-lateral`: permits *only* locally originated (`as-mesh-local-only`) or `from-down` routes (`2647–2659`).
    - Egress to `mesh-down`: permits *all* routes (`2660–2666`).
  - **Propagation hop counts**:
    - 2-level: up to 3 hops (`Spoke → Anchor → Anchor → Spoke`; note two spokes under `T_0` also see each other in 2 hops via any shared anchor).
    - 3-level: up to 5 hops (`L2 → L1 → L0 → L0 → L1 → L2`); sibling L2s sharing an L1 parent see each other in 2 hops while distant L2s take 4–5 hops (asymmetric visibility window).
  - **BGP session & GR timers** (`compose_frr_config`, `pod-mesh-ctl:969–1013`, `2705–2712`, `2776–2825`):
    - Inter-host eBGP: `keepalive = 2s`, `hold = 6s`, `advertisement-interval 0`, `ebgp-multihop = 4` (2-level) or `8` (3-level).
    - Global FRR Graceful Restart: `bgp graceful-restart`, `preserve-fw-state`, `restart-time 15` (`gr_restart_sec`), `stalepath-time 20` (`gr_stalepath_sec`).
    - Local speaker (`mesh-local` on `[fd00::2]:1791`): `timers 0 0`, `timers connect 1`, `advertisement-interval 0`, mirrors FRR's ASN (iBGP by default) and GR `restart-time`.
- **`pod-runtime` integration**:
  - Auto-injects `-M bmp` onto the Stage 2 `bgpd` `ExecStart` when `POD_MESH_NODES` is set (`pod-runtime:1396–1399`, `1456–1463`).
  - Intercepts the FRR `conf` bind mount (`/vol/conf`) and runs `pod-mesh-ctl compose-frr` into `/run/systemd-pod-mesh-frr` (`pod-runtime:2602–2619`).
  - Dispatches all `mesh-*` subcommands directly to `pod-mesh-ctl` (`pod-runtime:3729–3731`).

---

### 2.2 SAFI 133 Wire States, Unicast Underlay & Local State

#### SAFI 133 FlowSpec Wire Encoding (`encode_safi133_nlri`, `pod-mesh-ctl:80–97`, `1379–1402`)
Each record is a 6-component IPv6 FlowSpec NLRI:
`(dst = pod_v6 or host_v6, src = origin_host_v6, proto = PodWireState, dstp = ServiceKind, srcp = mem_16m or grant_slot, pktlen = cpu_pct or grant_epoch)`.

| `svc` (`dstp`) | `state` (`proto`) | Wire Name | `dst` | `srcp` (u16) | `pktlen` (u16) | Semantics & Emission |
| --- | --- | --- | --- | --- | --- | --- |
| `0` (`HOST_CAPACITY`) | `2` (`READY`) | Host Ready | `host_v6` | `alloc_mem_16m` (>0) | `alloc_cpu_pct` (>0) | Host is live and schedulable (`_index_safi_rib:2398–2412`). |
| `0` (`HOST_CAPACITY`) | `3` (`STOPPED`) | Host Drained | `host_v6` | `0` | `0` | Host is live for quorum/voting (`live_hosts`), excluded from placement (`drained_nodes`, `2392–2396`, `2414`). |
| `1` (`POD_RECORD`) | `1` (`ELIGIBLE`) | Eligible | `pod_v6` | `0` | `0` | Pod installed, unmasked, non-failed on `src`. |
| `1` (`POD_RECORD`) | `2` (`READY`) | Ready | `pod_v6` | `0` | `0` | Health probes passing on `src`. **Also adds `src` to `owned_srcs[dst]`** (`2439–2441`). |
| `1` (`POD_RECORD`) | `3` (`STOPPED`) | Cluster Stop | `pod_v6` | `0` | `0` | Admin cluster-wide stop; *any* live host advertising `STOPPED` halts bundle (`2442–2443`). |
| `1` (`POD_RECORD`) | `4` (`VETOED`) | Vetoed | `pod_v6` | `0` | `0` | Host masked, failed, or evicted this pod (`2430–2431`). |
| `1` (`POD_RECORD`) | `5` (`CLAIM_INTENT`) | Claim Intent | `pod_v6` | `0` | `0` | Host requesting ownership promotion (`2432–2433`). |
| `1` (`POD_RECORD`) | `6` (`OWNED_RUNNING`) | Owned Running | `pod_v6` | `0` | `0` | Active ownership lock (`owned_srcs`, `2434–2435`). |
| `1` (`POD_RECORD`) | `7` (`OWNED_PAUSED`) | Owned Paused | `pod_v6` | `0` | `0` | Lazy pod ownership lock with container stopped (`paused_srcs` and `owned_srcs`, `2436–2438`). |
| `1` (`POD_RECORD`) | `8` (`CLAIM_GRANT`) | Anchor Grant | `root_v6` | `granted_slot` | `epoch` | Root anchor vote for `granted_slot` at `epoch` (`2444–2448`). |

#### Atomic Multi-NLRI Packets (`build_notify_packet`, `pod-mesh-ctl:1620–1735`)
- `drain-node`: announces `HOST_CAPACITY STOPPED` + withdraws `HOST_CAPACITY READY`.
- `undrain-node`: announces `HOST_CAPACITY READY` + withdraws `HOST_CAPACITY STOPPED`.
- `announce`: announces `OWNED_RUNNING` + withdraws `OWNED_PAUSED`.
- `pause`: announces `OWNED_PAUSED` + withdraws `OWNED_RUNNING` + withdraws `READY` (+ announces unicast wake VIPs at `4543–4549`).
- `withdraw`: withdraws `OWNED_RUNNING` + `OWNED_PAUSED` + `READY` (+ withdraws unicast wake VIPs at `4550–4556`).
- `grant`: announces `CLAIM_GRANT(slot, epoch)` + withdraws `CLAIM_GRANT(prev_slot, prev_epoch)` if different (`1689–1701`).
- `ungrant`: withdraws `CLAIM_GRANT(old_slot, old_epoch)` (`1702–1707`).
- `refresh-capacity`: announces new `HOST_CAPACITY READY` + withdraws old `HOST_CAPACITY READY` (`1718–1735`).

#### Underlay Reachability Filter (`_fetch_bgpd_outputs`, `parse_frr_vtysh_stream`, `pod-mesh-ctl:261–273`, `1858–1974`)
- When `POD_MESH_UNDERLAY_CHECK=unicast` (default), `parse_frr_vtysh_stream` parses IPv6 unicast routes (`pl-mesh-nodes-v6` or full unicast table) keeping prefixes with ≥ 1 `valid == True` path (`unicast_v6s`).
- Any FlowSpec rule with `r.src not in unicast_v6s` is discarded (`1956–1957`).
- In `_index_safi_rib` (`2424–2426`), any `POD_RECORD` whose `r.src not in live_hosts` (`nodes.keys() | drained_nodes`) is also ignored.

#### Local Persistent-in-`/run` State (`STATE_DIR = /run/systemd-pod-mesh`, `pod-mesh-ctl:30–40`, `216–223`, `294–366`)
- Subdirectories (`_STATE_SUBDIRS`): `stopped/`, `vetoed/`, `ready/`, `claiming/`, `paused/`, `waking/`, `grants/`, `auto-unevict/`, plus file `drained`.
- `reconciler-state.json` (`ReconcilerState`):
  - `last_confirmed_quorum_ms: int | None`
  - `quorum_active: bool`
  - `observed_owners: dict[bundle_id, IPv6Address]`
  - `ungraceful_lost_ms: dict[bundle_id, int]`
  - `claiming_since_ms: dict[bundle_id, int]` (used only in legacy `intent_ms > 0` mode)
  - `bundle_epochs: dict[bundle_id, int]` (persisted monotonic epoch counter per bundle)
- Note on `waking/` (v0.3.8): Exists *only locally* on the owning host (`cmd_notify("wake")` atomically `os.replace`s `paused/<u >` → `waking/<u>`, `3668`, `3689`). On the wire, a waking pod advertises `OWNED_RUNNING` (`state=6`) while still keeping `table 196` wake routes and unicast BGP wake VIPs until `ready` (`3576–3579`, `4381–4395`). `cmd_status` renders `"waking"` only on the owning observer (`2591–2592`).

---

### 2.3 Deterministic Solver (`compute_reconcile_plan`, `pod-mesh-ctl:1977–2375`)

Every host executes `compute_reconcile_plan` on every `reconcile_once()` using its local point-in-time `bgpd.vty` snapshot (`rules`), local discovered units (`pods`), local `STATE_DIR` flags, and `ReconcilerState`.

#### Step 0: Quorum Check & Lease Grace (`2014–2080`)
- `live_anchors = |{a in anchors : a in live_hosts}|`.
- `raw_quorum = (self_v6 in live_hosts) and (2 * live_anchors > len(anchors))` (`2015`).
  - For 3 anchors: requires ≥ 2 live anchors AND `self_v6` present in its own RIB.
- **Branch 1 (`raw_quorum == True`)**: `last_confirmed_quorum_ms := now_ms` (later anchored back to `probe_start_ms` at `4860–4861`), `quorum_active := True`; continue to Step 1.
- **Branch 2 (`raw_quorum == False` AND `not local_drained` AND `quorum_active` AND `0 <= now_ms - last_confirmed_quorum_ms < lease_ms`)**:
  - Lease still valid! Return early: keep `mesh-quorum.target` started, emit **no** notifications, do **not** modify `observed_owners` or grants, schedule wakeup at `max(50, rem_lease)` (`2020–2032`).
- **Branch 3 (Quorum lost & lease expired, OR `local_drained` without quorum)**:
  - `quorum_active := False`.
  - Emit `stop mesh-quorum.target`.
  - Emit `unclaim` for all claiming bundles, `withdraw` for all locally `paused` or `waking` pods, and `ungrant` for all local grants (`STATE_DIR/grants/*` and RIB `grant_votes`). Clear `claiming_since_ms` (`2034–2074`).
  - Return `fence_units = ["*"]` (triggers `fence_local_pods` in `reconcile_once`, `4892–4897`).

#### Step 1: Local `ELIGIBLE` / `VETOED` Drift Repair (`2094–2104`)
For each local pod `p`:
- If `p.masked or p.failed`: if `self_v6 in eligible_srcs[p]` emit `ineligible`; if `self_v6 not in veto_srcs[p]` emit `veto`.
- Else: if `self_v6 not in eligible_srcs[p]` and `self_v6 not in veto_srcs[p]` emit `eligible`.

#### Step 2: Bundle Construction (`build_pod_bundles`, `pod-mesh-ctl:1323–1376`)
- Follows `BindsTo=pod-mesh-<other>.service` chains to a root pod `bundle_id` (cycle-safe).
- Symmetrizes `Conflicts=pod-mesh-<other>.service` across bundles (`1349–1353`).
- Bundle attributes:
  - `members = (root_pod, *sorted(children, key=(-weight, name)))`
  - `total_mem_16m = sum(m.req_mem_16m)`
  - `total_cpu_pct = sum(m.req_cpu_pct)`
  - `weight = max(m.weight)`
  - `startup = "sleep" if any(m.startup == "sleep") else "active"` (`1363`)
- Deterministic bundle order: sorted by `(-b.weight, b.bundle_id)` (`1375`).

#### Step 3: Pass 1 & 1b — Active Owners, Auto-Unevict, and Hold-Down (`2112–2193`)
Capture `prev_owned_bundles = set(state.observed_owners.keys())` **before** Pass 1 mutates `observed_owners` (`2112`).

For each bundle `b` in sorted order:
- `is_stopped = any(m.v6 in stopped_pods for m in b.members)` (`2117`).
- `active_owners = sorted({h for m in b.members for h in owned_srcs[m.v6]}, key=int)` (`2118–2121`).
- **If `active_owners` is non-empty (`2122–2162`)**:
  - `winner = active_owners[0]` (lowest IPv6 integer wins any transient split-brain).
  - `bundle_owners[b.bundle_id] = winner`.
  - If `winner in nodes`: deduct `(b.total_mem_16m, b.total_cpu_pct)` from `nodes[winner]` (`2125–2126`).
  - `state.observed_owners[b.bundle_id] = winner`; clear `state.ungraceful_lost_ms[b.bundle_id]`.
  - `winner_vetoed` (`2129–2136`) is True iff `winner in drained_nodes` OR `any(winner in veto_srcs[m.v6])` OR (`winner == self_v6` and (`local_drained` or `any(m.masked or m.failed)`)).
  - If `not is_stopped and not winner_vetoed`: set `owners[m.name] = winner` for all `m` in `b`.
  - Else if `winner == self_v6`: for each `m` in `b`, if `self_v6 in paused_srcs[m.v6]` or `(STATE_DIR / "paused" / m.name).exists()`, emit `("withdraw", m.name)` (`2140–2146`). *(Note: does NOT withdraw `waking` or non-paused `OWNED_RUNNING`; see Edge Case #7.)*
  - **Auto-unevict check (v0.3.8, `2147–2161`)**: if `auto_unevict_units` intersects `b.members`, `not is_stopped`, `not local_drained`, and for *every* `m` in `b.members`, `self_v6 not in owned_srcs[m.v6]` and there exists `h != self_v6` in `owned_srcs[m.v6]` that is also in `ready_srcs[m.v6]` or `paused_srcs[m.v6]`: queue `b_auto` for `auto_unevict_ready`.
  - Call `_cancel_claim(b)` (`2162`).
- **Else (`active_owners` is empty, `2163–2193`)**:
  - Let `prev = state.observed_owners.get(b.bundle_id)`.
  - If `prev is not None`:
    - If `is_stopped` or `prev in fenced_hosts` *(note: `fenced_hosts` is never populated in production `reconcile_once`)*: pop `observed_owners[b]` and `ungraceful_lost_ms[b]` immediately (`2166–2168`).
    - Else compute:
      ```python
      prev_voluntary = prev in live_hosts and (
          prev in drained_nodes
          or any(prev in veto_srcs[m.v6] for m in b.members)
          or any(prev not in eligible_srcs[m.v6] for m in b.members)
      )
      hold_ms = min(timing.takeover_hold_ms, 1_000) if prev_voluntary else timing.takeover_hold_ms
      ```
    - Record `lost_at = state.ungraceful_lost_ms.setdefault(b.bundle_id, now_ms)`.
    - If `now_ms - lost_at < hold_ms`: add `b.bundle_id` to `held_bundles`, tighten `next_wakeup_ms`, call `_cancel_claim(b)`.
    - Else (hold-down expired): pop `observed_owners[b]` and `ungraceful_lost_ms[b]`.

#### Step 4: Pass 2 — Placement, New-Pod Gate, and `CLAIM_INTENT` / `CLAIM_GRANT` (`2194–2345`)
For each bundle `b` in sorted order (skipping if `b.bundle_id in bundle_owners`; cancelling claim and skipping if `is_stopped` or `b.bundle_id in held_bundles`):

1. **New-Pod Quorum Gate (v0.3.8, `2204–2213`)**:
   - `is_paused_anywhere = any(paused_srcs[m.v6] for m in b.members)`.
   - If `b.bundle_id not in prev_owned_bundles and not is_paused_anywhere`:
     - `quorum_needed = min(len(live_hosts), (len(anchors) // 2) + 1)`.
     - `known_hosts = INTERSECTION_{m in b.members} ((eligible_srcs[m.v6] | veto_srcs[m.v6]) & live_hosts)`.
     - If `len(known_hosts) < quorum_needed`: call `_cancel_claim(b)` and `continue` (block scheduling).
2. **Allowed Hosts (`2215–2225`)**:
   - `eligible_hosts = set(nodes.keys())` minus `self_v6` if `local_drained`.
   - For each `m` in `b.members`: intersect with `(eligible_srcs[m.v6] - veto_srcs[m.v6])`; discard `self_v6` if `m.masked or m.failed`.
   - `forbidden_hosts = {bundle_owners[cid] for cid in b.conflicts if cid in bundle_owners}`.
   - `allowed_hosts = eligible_hosts - forbidden_hosts`.
3. **Valid Claimants (`2226–2232`)**:
   - `valid_claimants = [h for h in intent_srcs[root.v6] if h in allowed_hosts and nodes[h].rem_mem >= b.total_mem_16m and nodes[h].rem_cpu >= b.total_cpu_pct]`.
4. **Mode A — Event-Sourced Anchor Grants (DEFAULT in v0.3.9: `use_anchor_grants == True and intent_ms <= 0`, `2233–2293`)**:
   - `epoch = max(state.bundle_epochs.get(b.bundle_id, 1), max((ep for _, ep in grant_votes[root.v6].values()), default=1))`.
   - `state.bundle_epochs[b.bundle_id] = epoch`.
   - **Subcase A1 (`valid_claimants` non-empty, `2239–2267`)**:
     - `claim_winner = min(valid_claimants, key=int)` (lowest IPv6 integer).
     - Deduct `b`'s capacity from `nodes[claim_winner]`; set `bundle_owners[b.bundle_id] = claim_winner`.
     - **Anchor voting (`2243–2248`)**: If `self_v6 in anchor_set` and `claim_winner in slot_of`:
       - Let `existing = grant_votes[root.v6].get(self_v6)`.
       - If `existing is None or existing[1] < epoch`: emit `("grant", f"{root.name}:{slot_of[claim_winner]}:{epoch}")`. *(Monotonic: never changes vote within same epoch!)*
     - **Claimant promotion (`2249–2267`)**:
       - `if self_v6 in valid_claimants and self_v6 in slot_of:`
         - `grant_count = |{a in anchors : grant_votes[root.v6].get(a) == (slot_of[self_v6], epoch)}|`.
         - If `2 * grant_count > len(anchors)`:
           - `act = "pause" if b.startup == "sleep" else "announce"`.
           - For every `m` in `b.members`: set `owners[m.name] = self_v6`, emit `(act, m.name)` and `("unclaim", m.name)` (and add to `newly_paused` if `act == "pause"`).
           - Clear `claiming_since_ms[b]`; set `state.observed_owners[b.bundle_id] = self_v6`.
       - `elif claim_winner != self_v6:` call `_cancel_claim(b)`. *(BUG/Edge Case #1: unreachable when `self_v6 in valid_claimants and self_v6 in slot_of`!)*
   - **Subcase A2 (`valid_claimants` empty, `2268–2293`)**:
     - Call `_cancel_claim(b)`.
     - **Anchor ungrant & epoch bump (`2270–2276`)**: If `self_v6 in anchor_set` and (`self_v6 in grant_votes[root.v6]` or `(STATE_DIR / "grants" / root.name).exists()`):
       - `epoch += 1`; `state.bundle_epochs[b.bundle_id] = epoch`; emit `("ungrant", root.name)`.
     - **Deterministic candidate selection (`2278–2293`)**:
       - `candidates = [nodes[h] for h in allowed_hosts if nodes[h].rem_mem >= b.total_mem_16m and nodes[h].rem_cpu >= b.total_cpu_pct]`.
       - `winner_st = min(candidates)` using `HostState.__lt__` (`199–212`):
         1. Higher exact fractional headroom $\frac{\text{rem\_mem}}{\text{max\_mem}} + \frac{\text{rem\_cpu}}{\text{max\_cpu}}$ (cross-multiplied exact integers).
         2. Tie-break 1: higher absolute `rem_mem`.
         3. Tie-break 2: higher absolute `rem_cpu`.
         4. Tie-break 3: lower `host_id` (IPv6 integer).
       - If `winner_st` exists: deduct capacity from `winner_st`, set `bundle_owners[b.bundle_id] = winner_st.addr`.
       - If `winner_st.addr == self_v6`:
         - Emit `("claim", m.name)` for all `m` in `b.members`.
         - If `self_v6 in anchor_set and self_v6 in slot_of`: also immediately emit `("grant", f"{root.name}:{slot_of[self_v6]}:{epoch}")`!
5. **Mode B — Legacy Timer (`intent_ms > 0`, `2294–2345`)**:
   - If `valid_claimants`: `claim_winner = min(valid_claimants, key=int)`. If `claim_winner == self_v6`, track `claiming_since_ms[b]`; promote once `now_ms - since >= intent_ms`. Losing claimants call `_cancel_claim(b)` (here the `else:` branch *is* reachable because `if claim_winner == self_v6:` checks equality!).
   - Else: pick `winner_st = min(candidates)`; if `self_v6`, record `claiming_since_ms[b] = now_ms` and emit `claim`.
6. **Mode C — Immediate Zero-Barrier (`use_anchor_grants == False and intent_ms <= 0`, `2332–2339`)**:
   - Skips `CLAIM_INTENT` and promotes immediately on `winner_st.addr == self_v6`.

#### Step 5: Pass 3 — Systemd Target Actions (`2346–2375`)
- Always `start mesh-quorum.target`.
- For each local pod `p`:
  - `p_ready = bool(ready_srcs[p.v6]) and (p.v6 not in stopped_pods)` → `start`/`stop mesh-ready@<p>.target`.
  - `is_local_paused = (p.name in newly_paused) or exists(paused/<p>) or (self_v6 in paused_srcs[p.v6] and not exists(waking/<p>))`.
  - `p_elect = (p.v6 not in stopped_pods) and not p.masked and not p.failed and (owners.get(p.name) == self_v6) and not is_local_paused` → `start`/`stop mesh-elect@<p>.target`.

#### Execution Order in `reconcile_once()` (`pod-mesh-ctl:4860–4898`)
1. Anchor `last_confirmed_quorum_ms = probe_start_ms` if quorum confirmed; `save_reconciler_state(state)`.
2. Execute all `plan.notify_actions` synchronously via `cmd_notify`.
3. If `plan.auto_unevict_units`: `systemctl unmask --runtime`, `systemctl reset-failed`, unlink `auto-unevict/<u >`, `systemctl daemon-reload`, `cmd_notify("unveto", u)`, tighten `next_wake_ms <= 500`.
4. Run `systemctl --no-block start <starts...>` then `systemctl --no-block stop <stops...>`.
5. If `plan.fence_units`: compute `overrun_ms = max(0, (mono_ms() - prev_last_quorum_ms) - lease_ms)`, `fence_budget_ms = max(500, fence_stop_ms - overrun_ms)`, run `fence_local_pods(plan.fence_units, fence_budget_ms)`.

---

### 2.4 Lifecycle, Fencing, Handover, Health & Lazy Pods

#### Systemd Dependency Graph (`cmd_bootstrap`, `pod-mesh-ctl:3435–3488`)
- `mesh-elect@<p>.target`: `BindsTo=mesh-quorum.target`, `After=mesh-quorum.target`, `Wants=<p>.service`.
- `mesh-ready@<p>.target`: `BindsTo=mesh-quorum.target`, `After=mesh-quorum.target`.
- `pod-mesh-.service.d/10-mesh.conf` (drop-in on every `pod-mesh-*.service`):
  - `BindsTo=mesh-elect@%N.target`, `After=mesh-elect@%N.target`, `Wants=mesh-health@%N.service`, `OnFailure=mesh-stepdown@%N.service`.
  - `ExecStartPost=/usr/lib/systemd/pod-runtime mesh-notify announce %N`
  - `ExecStopPost=/usr/lib/systemd/pod-runtime mesh-notify unready %N`
  - `ExecStopPost=-/usr/lib/systemd/pod-runtime mesh-pre-withdraw %N` (v0.3.9)
  - `ExecStopPost=/usr/lib/systemd/pod-runtime mesh-notify withdraw %N`
- `mesh-health@<p>.service`: `BindsTo=<p>.service`, `PartOf=<p>.service`.
- `mesh-stepdown@<p>.service`: runs `pod-runtime mesh-evict %i`.

#### Self-Fencing (`fence_local_pods`, `pod-mesh-ctl:4693–4792`)
- Triggered when quorum is lost and `lease_ms` (`12s`) expires (or immediately if `local_drained`).
- Runs `systemctl stop mesh-quorum.target mesh-elect@*.target pod-mesh-*.service` for `stop_budget = fence_budget_ms - kill_reserve_ms` (`kill_reserve = 1s` when `fence_stop_ms >= 1.5s`), then unconditionally sends `systemctl kill --signal=SIGKILL --kill-who=all pod-mesh-*.service`.
- Unlinks all `STATE_DIR/paused/*` and `STATE_DIR/waking/*`, flushes `table 196` routes (IPv4 & IPv6), and syncs `POD-MESH-WAKE` firewall.

#### Voluntary Eviction (`cmd_evict`, `pod-mesh-ctl:3766–3809`, v0.3.9)
1. Compute `stop_timeout = min(300, max(45, (TimeoutStopSec or 30) + 30))`.
2. Unless `--sticky`, write `STATE_DIR/auto-unevict/<unit>`.
3. Send `veto`, `unready`, `unclaim`, `ineligible` (note: `OWNED_RUNNING` remains advertised while container stops!).
4. Synchronously run `systemctl stop mesh-elect@<unit>.target` (timeout `stop_timeout`; on timeout, `SIGKILL` + retry stop). Because `<unit>.service` is not yet masked, `ExecStopPost` runs `unready` → `mesh-pre-withdraw` → `withdraw`.
5. Run `systemctl mask --runtime <unit>.service`.
6. Send `withdraw` (ensures `OWNED_RUNNING`/`OWNED_PAUSED`/`READY` withdrawn even if unit was paused or never started).

#### Health Probing (`cmd_health`, `pod-mesh-ctl:4088–4285`)
- No probes configured → immediately sends `ready` and exits `0` (`RemainAfterExit=yes`).
- Probes configured (`POD_MESH_HEALTH_APPS`, `POD_MESH_HEALTH_BGP_AFI`, `POD_MESH_HEALTH_CMD`, or OCI `user.pod.healthcheck`):
  - On first passing probe: sends `ready` (`has_ever_been_ready = True`, `consec_failures = 0`).
  - On failing probe:
    - First checks `_is_clean_idle_shutdown(unit, meta)` (`4022–4086`): if outer unit is `deactivating`/`inactive` or lazy pod Stage 2 is stopping / exited `0`, waits 0.5s and exits cleanly without evicting!
    - Otherwise, if previously `is_ready`, sends `unready`.
    - If `has_ever_been_ready`: increments `consec_failures`; if `>= fail_threshold` (default `3`), calls `cmd_evict(unit)` and returns.
    - Else (never ready): if `mono_ms() - started_ms >= startup_grace_ms` (default `45s`), calls `cmd_evict(unit)` and returns.

#### Lazy Pod Lifecycle (`POD_MESH_STARTUP=sleep`, `pod-mesh-ctl:3110–3274`, `3624–3730`, `4542–4556`)
1. **Claim → `OWNED_PAUSED`**: Winner emits `pause` (`cmd_notify("pause")` resolves whole bundle!). Writes `STATE_DIR/paused/<m>`, installs `table 196` routes via `pod-wake0` dummy dev (fallback `blackhole`), stops `mesh-elect@<m>.target`, installs `raw PREROUTING/OUTPUT POD-MESH-WAKE` `NFLOG` group 133 rules, advertises `OWNED_PAUSED` (`state=7`) + unicast BGP wake VIPs (`4294967295:196:10`).
2. **Wake (`NFLOG` packet or `mesh-notify wake`)**:
   - Guards: not `drained`, `mesh-quorum.target` active without stop job, no member `vetoed` or `stopped` (`3659–3688`).
   - Atomically renames `paused/<m>` → `waking/<m>` (rolls back on partial bundle failure, `3668`, `3680–3698`).
   - Clears `POD-MESH-WAKE` NFLOG rule (`sync_wake_firewall`), keeps `table 196` routes and unicast BGP wake routes active (**make-before-break**).
   - Starts `mesh-elect@<m>.target` and advertises `announce` (`OWNED_RUNNING` + withdraws `OWNED_PAUSED`).
3. **`READY` convergence**: `cmd_notify("ready")` unlinks `waking/<u >`, removes `table 196` wake routes, advertises `READY`, and `cmd_speak` withdraws unicast BGP wake VIPs (`3573–3579`, `4550–4556`).
4. **Clean idle exit (`IdleExitPod=yes`)**: `<unit>.service` exits cleanly (`SERVICE_RESULT=success`, `EXIT_CODE=exited`). `ExecStopPost` runs `unready` → `mesh-pre-withdraw` → `withdraw`. `cmd_notify("withdraw")` intercepts clean idle exit (`3712–3723`) when `meta.startup == "sleep"`, not vetoed/stopped/drained, and `mesh-quorum.target` & `mesh-elect@<unit>.target` active without stop job → calls `cmd_notify("pause")`, atomically returning to `OWNED_PAUSED`.
5. **Failure/Eviction while waking or running**: `cmd_evict` or `withdraw` removes `paused/` & `waking/`, deletes `table 196` wake routes, withdraws BGP wake VIPs and ownership.

---

### 2.5 Asynchronous Network, BGP, BMP & Systemd Delivery Model

- **BMP consumer (`cmd_bmp`, `pod-mesh-ctl:4930–5065`)**: Does **not** maintain an incremental RIB cache. Uses BMP frames (`PEER_UP`, `PEER_DOWN`, `ROUTE_MONITORING`, `ROUTE_MIRRORING`) solely as wakeup/EOR triggers (on `PEER_UP`, defers reconcile up to `BMP_EOR_SYNC_CAP_MS = 2_000 ms` until `EOR`). Each reconcile reads a fresh full snapshot from `bgpd.vty`. Also watches `STATE_DIR/*` and systemd unit dirs via `inotify`, `NFLOG` group 133 for wakes, and wakes periodically every `min(3_000, max(500, lease_ms // 4))` (`3s` with quorum, `10s` without quorum).
- **Observational properties the TLA+ environment must allow**:
  1. **Per-NLRI propagation delay & reordering**: Two distinct FlowSpec NLRIs (even sent consecutively by the same host, e.g., `VETOED` and `OWNED_RUNNING` withdrawal, or `CLAIM_INTENT` from two hosts, or `CLAIM_GRANT` across epochs) may arrive at different peers at different times and in different orders.
  2. **Stale BGP views & Graceful Restart**: After a partition, a peer's `bgpd` holds stale SAFI 133 routes until either (a) the originator's `/128` disappears from SAFI 1 (when `underlay_check=unicast`), or (b) BGP hold timer (`6s`) + GR `stalepath-time` (`20s`) expires.
  3. **Fire-and-forget local `NOTIFY_SOCK`**: `_send_notify_dgram` (`3536–3544`) silently drops datagrams if `mesh-node@.service` is restarting; on reconnect, `cmd_speak` rebuilds state from `STATE_DIR/*` and `systemctl list-units --state=active`.
  4. **Async `systemd` execution**: `reconcile_once` emits `cmd_notify` *synchronously before* `systemctl --no-block start/stop`, and container start/stop + `ExecStartPost`/`ExecStopPost` run asynchronously.

---

## 3. Discrepancies Between Docs and `v0.3.9` Code

| # | Topic | `docs/clustering*.md` Claim | Ground Truth in `pod-mesh-ctl` `v0.3.9` | Code Citation |
| --- | --- | --- | --- | --- |
| 1 | Voluntary handover delay | `VETOED` gives `0 ms` handover (`clustering-protocol.md:193`). | `v0.3.8` introduced `VOLUNTARY_HANDOVER_HOLD_MS = 1_000` (1 s hold-down on `drained`, `vetoed`, or `ineligible` live owner). Only `is_stopped` (or test-only `fenced_hosts`) is 0 ms. | `pod-mesh-ctl:55, 2166–2193` |
| 2 | 2-level BGP policy | Claims 2-level uses `mesh-hubs`/`mesh-spokes` with `AS_PATH` regexes (`clustering-protocol.md:48–49`). | Always uses `mesh-lateral`/`mesh-up`/`mesh-down` + RFC 8092 large-community valley-free route-maps in *both* 2-level and 3-level modes. | `pod-mesh-ctl:2632–2668, 2723–2847` |
| 3 | BMP RIB cache & resync | Claims `BmpRibCache` + `30 s` anti-entropy + `vtysh` fallback (`clustering-protocol.md:79, 106`). | No `BmpRibCache`; every reconcile queries `bgpd.vty` directly (no `vtysh` fallback in `_fetch_bgpd_outputs`); periodic wakeup is `3 s` (`lease_ms // 4`), `10 s` without quorum. | `pod-mesh-ctl:1858–1906, 2079, 2083, 4794–5041` |
| 4 | Lazy pod wake routes | Claims `table 196` uses `blackhole` routes (`clustering.md:170`). | `v0.3.7` routes `POD_MESH_WAKE_VIPS` to dummy dev `pod-wake0` (enabling same-host `raw OUTPUT` wake); `blackhole` is fallback only. | `pod-mesh-ctl:3110–3186, 3260` |
| 5 | Single-host eligible pods | Claims installing unit on only eligible hosts works (`clustering.md:146`). | `v0.3.8` new-pod quorum gate requires `>= min(live_hosts, len(anchors)//2 + 1)` hosts advertising `ELIGIBLE|VETOED`, blocking 1-host pods in clusters with ≥ 2 live hosts. | `pod-mesh-ctl:2204–2213` |
| 6 | Auto-unevict & `--sticky` | Docs still describe manual `mesh-unevict` only (`clustering.md:195–200`). | `v0.3.8` auto-unevicts evicted pods once a peer reaches `READY` or `OWNED_PAUSED`; `--sticky` disables auto-unevict. | `pod-mesh-ctl:2147–2161, 3766–3775, 4867–4882` |

---

## 4. Subtle Bugs, Race Conditions & Edge Cases in `v0.3.9` (Target TLC Tests!)

The TLA+ suite should explicitly model the faithful `v0.3.9` behavior to test (and reproduce counterexamples for!) these subtle edge cases discovered during code analysis:

### Bug/Edge Case 1 — **Split-Grant Permanent Election Deadlock** (`pod-mesh-ctl:2243–2267`)
- **Code defect:**
  ```python
  if self_v6 in valid_claimants and self_v6 in slot_of:   # line 2249
      ... # checks 2 * grant_count > len(anchors)
  elif claim_winner != self_v6:                           # line 2266 — UNREACHABLE for valid claimants!
      _cancel_claim(b)
  ```
- **Failure trace (reproducible with 3 anchors, 1 pod):**
  1. Due to async BGP propagation, `A1` and `A2` both emit `CLAIM_INTENT` (and self-grant: `A1` emits `grant(slot=1, ep=1)`, `A2` emits `grant(slot=2, ep=1)`).
  2. Either `A0` is down (2-of-3 quorum) OR `A0` also claimed and self-granted `grant(slot=0, ep=1)`.
  3. BGP converges: every node now sees `valid_claimants = {A1, A2}` (or `{A0, A1, A2}`), `epoch = 1`.
  4. Every claimant enters `if self_v6 in valid_claimants and self_v6 in slot_of:` (`2249`) and **never** hits `elif claim_winner != self_v6:` (`2266`), so losing claimants **never withdraw `CLAIM_INTENT`**.
  5. Every anchor already has `existing = (slot_i, 1)`, so `existing[1] < epoch` (`1 < 1`) is `False`; no anchor changes its vote.
  6. Because `valid_claimants` never becomes empty, `epoch += 1` (`2274`) never runs.
  7. **Result:** Permanent livelock/deadlock (`EventuallyOwned` violated) even after full network healing!

### Bug/Edge Case 2 — **Stale-Grant Failover Deadlock** (`pod-mesh-ctl:2122–2162`, `2233–2277`)
- **Code defect:** Anchors **never** `ungrant` their `CLAIM_GRANT` after a claimant promotes to `OWNED_RUNNING` (Pass 1 does not emit `ungrant`, and Pass 2 skips `b.bundle_id in bundle_owners` at `2198`). `ungrant` + `epoch += 1` only runs in Pass 2's `else:` branch (`2270–2276`) when `valid_claimants` is empty.
- **Failure trace (3 anchors + 1 spoke `S`, or 2 live anchors):**
  1. `H1` wins election in `epoch = 1`; all anchors retain `CLAIM_GRANT(slot(H1), 1)`.
  2. `H1` fails or is evicted. Spoke `S` exits hold-down slightly before the anchors (e.g., saw `H1` disappear earlier or woke first), enters Pass 2 `else:`, and emits `CLAIM_INTENT`.
  3. `S`'s `CLAIM_INTENT` reaches the anchors before their hold-downs expire (or before they run Pass 2 with empty `valid_claimants`).
  4. When the anchors exit hold-down, they immediately see `valid_claimants = [S]` (non-empty), **skip** `else:` (`2270–2276`), compute `epoch = 1`, see `existing = (slot(H1), 1)` with `existing[1] < epoch` (`1 < 1`) = `False`, and **refuse to grant `S`**.
  5. **Result:** `S` sits in `CLAIM_INTENT` with 0 grants forever (`EventuallyOwned` violated on failover!).

### Bug/Edge Case 3 — **Stale-Grant False Promotion on Re-Claim** (`pod-mesh-ctl:2249–2265`)
- Because anchors retain `CLAIM_GRANT(slot(H1), 1)` across `H1`'s ownership lifetime, if `H1` withdraws/restarts and re-claims before a majority of anchors run the `else:` branch and `ungrant`, `H1` immediately observes `2/3` stale grants `(slot(H1), 1)` and promotes without fresh anchor confirmation (potentially racing with a single anchor that already bumped to `epoch = 2`!).

### Bug/Edge Case 4 — **New-Pod Quorum Gate Breaks 2-Host Failover & 1-Host Pods** (`pod-mesh-ctl:2112`, `2204–2213`)
- `prev_owned_bundles = set(state.observed_owners.keys())` is captured before Pass 1 pops expired `observed_owners` (`2191`).
- On a 3-node cluster where pod `P` is installed on only 2 hosts (`H1`, `H2`), if `H1` dies:
  1. Reconcile 1 after hold-down expires: `P \in prev_owned_bundles` is `True`, so `H2` bypasses the gate and emits `CLAIM_INTENT`; `observed_owners.pop(P)` persists to `reconciler-state.json`.
  2. Reconcile 2 (waiting for `CLAIM_GRANT` majority): `P \notin prev_owned_bundles` is now `True`! Only `H2` advertises `ELIGIBLE` (`len(known_hosts) == 1 < quorum_needed == 2`).
  3. Line `2212` calls `_cancel_claim(P)` and `continue`!
  4. **Result:** Failover of a 2-of-3 pod permanently aborts on the second reconcile; and any 1-of-3 pod can never start at all.

### Bug/Edge Case 5 — **GR Stale-Path + Quorum Lease Exceeds Takeover Hold-Down (Split-Brain!)** (`pod-mesh-ctl:2017–2032`, `2778–2781`, `4892–4897`)
- Timing safety invariant for ungraceful partition:
  $$\text{stale\_quorum\_lag} + \text{lease\_ms} + \text{fence\_stop\_ms} < \text{peer\_detect\_lag} + \text{takeover\_hold\_ms}$$
- Default values: `lease_ms = 12s`, `fence_stop_ms = 5s`, `takeover_hold_ms = 24s` (2-level) / `32s` (3-level), `gr_stalepath_sec = 20s`.
- When `POD_MESH_UNDERLAY_CHECK=unicast` AND symmetric physical link drop withdraws `/128` loopbacks immediately on both sides: `stale_quorum_lag ≈ 0`, so `12 + 5 = 17s < 24s` (SAFE, 7 s margin).
- **HOWEVER**, if `POD_MESH_UNDERLAY_CHECK=none`, OR if SAFI 133 eBGP sessions drop while SAFI 1 `/128` routes remain valid on the partitioned owner (asymmetric failure / firewall drop / bgpd peer flap): FRR GR retains stale anchor `HOST_CAPACITY` records for up to `gr_stalepath_sec = 20s`, refreshing `last_confirmed_quorum_ms` during the entire stale window! Total fence time becomes `20 + 12 + 5 = 37s > 24s` (and `> 32s`) → **SPLIT-BRAIN (`AtMostOneRunningOwner` violated!)**.

### Bug/Edge Case 6 — **`parse_frr_vtysh_stream` Key Collision Drops Higher-Epoch `CLAIM_GRANT`** (`pod-mesh-ctl:1939`, `1965–1973` vs `2444–2448`)
- `parse_frr_vtysh_stream` deduplicates FlowSpec rules by `key = (dst, src, svc, state)` (`1965`), overwriting earlier entries in FRR JSON order.
- When an anchor transitions `CLAIM_GRANT(slot1, ep1)` → `CLAIM_GRANT(slot2, ep2)` and both NLRIs briefly coexist in FRR's RIB, `parse_frr_vtysh_stream` can drop `(slot2, ep2)` and pass stale `(slot1, ep1)` to `_index_safi_rib`, defeating `_index_safi_rib`'s `prev_g[1] <= r.cpu_pct` guard (`2447`).

### Bug/Edge Case 7 — **Orphaned `OWNED_RUNNING` on `drain-node` / `stop-cluster` Before Container Start** (`pod-mesh-ctl:2140–2146`, `4864–4891`)
- `reconcile_once` advertises `announce` (`OWNED_RUNNING`) synchronously *before* running `systemctl --no-block start mesh-elect@<p>.target`, and `cmd_notify("wake")` advertises `announce` with `STATE_DIR/waking/<p>`.
- If `drain-node`, `stop-cluster`, or local mask occurs before `<p>.service` starts (cancelling the start job so `ExecStopPost` never runs), Pass 1 (`2140–2146`) only emits `withdraw` for `paused` pods—**not** `waking` or unstarted `OWNED_RUNNING` pods—leaving `OWNED_RUNNING` stuck in BGP and blocking failover indefinitely.

### Bug/Edge Case 8 — **Lazy Pod Auto-Unevict Ping-Pong** (`pod-mesh-ctl:2154–2156`)
- `auto_unevict` triggers when another owner holds `READY` **or `OWNED_PAUSED`**. If a lazy pod fails on wake on Host A (`cmd_health` → `cmd_evict`), Host B takes over in `OWNED_PAUSED` (without running the container), causing Host A to immediately auto-unevict. When woken on Host B, if it fails again, Host B evicts back to Host A → unbounded ping-pong on broken lazy pods.

---

## 5. Recommended TLA+ Formal Specification Architecture

### 5.1 Tractable Modularity Strategy
To keep TLC exhaustive checking fast (seconds to a few minutes) while verifying *all* critical properties:
1. **Core Unified Spec (`PodMeshProtocol.tla`)** parameterized by constants (`USE_ANCHOR_GRANTS`, `ENABLE_NEW_POD_GATE`, `UNDERLAY_CHECK_SYMMETRIC`, `ENABLE_FAULTS`, `ENABLE_LAZY`, `ENABLE_EVICT_DRAIN`, `FIX_SPLIT_GRANT_BUG`, etc.) so a single faithful spec can run multiple `.cfg` profiles:
   - `MC_CoreElection.cfg` (3 anchors + 1 spoke, 1 pod, async BGP, `CLAIM_INTENT`/`CLAIM_GRANT`, tests split-grant & stale-grant liveness/safety).
   - `MC_TimingFencing.cfg` (3 anchors, 1 pod, partitions + scaled lease/fence/hold-down/GR timers, verifies split-brain safety under symmetric underlay AND reproduces split-brain under asymmetric GR stale paths).
   - `MC_HandoverLazy.cfg` (3 anchors, 1 lazy pod, wake/ready/idle-pause/evict/auto-unevict/drain).
   - `MC_Placement.cfg` (3 anchors + 1 spoke, 2–3 pods with capacity, `BindsTo`, `Conflicts`, new-pod quorum gate).
   - Optional `MC_Fixed.cfg` variants toggling proposed protocol fixes (`FIX_* = TRUE`) to verify that fixing Bugs #1, #2, #4 restores both safety and liveness!

### 5.2 Constants & Tractable Time / Timer Abstraction

**Never store an unbounded monotonic clock `now_ms` in state variables!** Instead, use **bounded saturating relative timers** (counting up to their threshold or down to `0`, capped at threshold) and **GCD-scaled abstract time units** preserving every real inequality:

| Real `v0.3.9` Constant | Real Value | Abstract Ticks (Recommended) | Preserved Ordering |
| --- | --- | --- | --- |
| `VOLUNTARY_HANDOVER_HOLD_MS` | `1,000 ms` | `VOL_HOLD = 1` | `0 < VOL_HOLD` |
| `POD_MESH_FENCE_STOP_MS` | `5,000 ms` | `FENCE_TIME = 1` | `FENCE_TIME < LEASE_TIME` |
| `POD_MESH_LEASE_MS` | `12,000 ms` | `LEASE_TIME = 2` (or `3`) | `LEASE_TIME + FENCE_TIME < TAKEOVER_HOLD` |
| `POD_MESH_TAKEOVER_HOLD_MS` | `24,000 ms` (2L) / `32,000 ms` (3L) | `TAKEOVER_HOLD = 4` (or `5`) | `2 + 1 = 3 < 4` (7 s safety margin modeled as 1 tick) |
| `POD_MESH_GR_STALEPATH_SEC` | `20,000 ms` | `GR_STALE_TIME = 3` (or `4`) | `GR_STALE_TIME + LEASE_TIME + FENCE_TIME = 6 > 4 = TAKEOVER_HOLD`! |
| `POD_MESH_INTENT_MS` (legacy) | `0` (default) / `> 0` | `INTENT_TIME = 0` or `2` | `0` selects `CLAIM_GRANT` |

**Recommended TLA+ `CONSTANTS`:**
```tla
CONSTANTS
    Nodes,              \* Ordered set or 1..N (slot index = node id; tie-break by id)
    Anchors,            \* Subset of Nodes, e.g., {1, 2, 3} (slots 0..2)
    Pods,               \* Set of bundles/pods, e.g., {p1} or {p1, p2}
    PodMem,             \* [Pods -> Nat]
    PodCpu,             \* [Pods -> Nat]
    PodWeight,          \* [Pods -> Nat]
    PodStartup,         \* [Pods -> {"active", "sleep"}]
    PodConflicts,       \* [Pods -> SUBSET Pods] (symmetric)
    InstalledOn,        \* [Pods -> SUBSET Nodes] (eligible hosts where unit exists)
    HostMaxMem,         \* [Nodes -> Nat]
    HostMaxCpu,         \* [Nodes -> Nat]
    LEASE_TIME,         \* e.g. 2
    FENCE_TIME,         \* e.g. 1
    VOL_HOLD,           \* e.g. 1
    TAKEOVER_HOLD,      \* e.g. 4
    GR_STALE_TIME,      \* e.g. 3 (0 if underlay_check=unicast symmetric drop)
    MAX_EPOCH,          \* e.g. 3 (state-space bound on monotonic epochs)
    USE_ANCHOR_GRANTS,  \* TRUE (v0.3.9 default)
    ENABLE_NEW_POD_GATE \* TRUE (v0.3.8/v0.3.9 default)
```
*(Note: Keep `Nodes = 1..3` or `1..4` with `Anchors = {1, 2, 3}` rather than `SYMMETRY` when testing tie-breaking `min(..., key=int)`, since `HostState.__lt__` and `claim_winner` break ties by node ID!)*

### 5.3 Recommended State Variables (`VARIABLES`)

To keep state space lean while accurately modeling asynchronous BGP visibility, model each node's **originated advertisements** (`advHost`, `advPod`, `advGrant`) plus each observer's **local BGP RIB view** (`ribHost`, `ribPod`, `ribGrant`) that asynchronously pulls/drops entries from originators subject to network reachability (`reachable`) and GR stalepath timers (`staleTimer`):

```tla
VARIABLES
    \* --- 1. Physical / Network / Fault State ---
    alive,          \* [Nodes -> BOOLEAN]  (host up vs crashed)
    reachable,      \* [Nodes -> SUBSET Nodes]  (symmetric or asymmetric link reachability; n \in reachable[n] when alive[n])
    underlayUp,     \* [Nodes -> SUBSET Nodes]  (SAFI 1 /128 unicast visibility; equals reachable when symmetric unicast check)

    \* --- 2. Originated Local Wire State (what host n's mesh-speak currently advertises to its local bgpd) ---
    advHost,        \* [Nodes -> {"NONE", "READY", "STOPPED"}]  (HOST_CAPACITY)
    advPod,         \* [Nodes -> [Pods -> SUBSET {"ELIGIBLE", "READY", "STOPPED", "VETOED", "CLAIM_INTENT", "OWNED_RUNNING", "OWNED_PAUSED"}]]
    advGrant,       \* [Nodes -> [Pods -> {"NONE"} \cup (Nodes \X (1..MAX_EPOCH))]]  (anchor CLAIM_GRANT)

    \* --- 3. Asynchronous BGP RIB Views (what observer o's bgpd.vty snapshot currently shows for origin n) ---
    ribHost,        \* [Nodes -> [Nodes -> {"NONE", "READY", "STOPPED"}]]
    ribPod,         \* [Nodes -> [Nodes -> [Pods -> SUBSET {"ELIGIBLE", "READY", "STOPPED", "VETOED", "CLAIM_INTENT", "OWNED_RUNNING", "OWNED_PAUSED"}]]]
    ribGrant,       \* [Nodes -> [Nodes -> [Pods -> {"NONE"} \cup (Nodes \X (1..MAX_EPOCH))]]]
    staleTimer,     \* [Nodes -> [Nodes -> 0..GR_STALE_TIME]]  (time since peer o lost underlay/BGP session to n while retaining GR stale routes)

    \* --- 4. Local Host / Systemd / Pod Execution State ---
    drained,        \* [Nodes -> BOOLEAN]  (STATE_DIR/drained)
    masked,         \* [Nodes -> [Pods -> BOOLEAN]]  (runtime mask or failed)
    autoUnevict,    \* [Nodes -> [Pods -> BOOLEAN]]  (STATE_DIR/auto-unevict/<p>)
    localPhase,     \* [Nodes -> [Pods -> {"STOPPED", "STARTING", "RUNNING", "READY", "STOPPING", "PAUSED", "WAKING", "FENCING"}]]
    fenceTimer,     \* [Nodes -> 0..FENCE_TIME]  (remaining ticks until SIGKILL completes during self-fencing; 0 when not fencing)

    \* --- 5. Reconciler Persistent State (ReconcilerState in reconciler-state.json) ---
    quorumActive,   \* [Nodes -> BOOLEAN]
    leaseElapsed,   \* [Nodes -> 0..LEASE_TIME]  (ticks since last_confirmed_quorum_ms; 0 while raw_quorum holds)
    obsOwner,       \* [Nodes -> [Pods -> Nodes \cup {"NONE"}]]  (observed_owners)
    holdElapsed,    \* [Nodes -> [Pods -> 0..TAKEOVER_HOLD]]  (ticks since ungraceful_lost_ms; 0 if not in hold-down)
    inHold,         \* [Nodes -> [Pods -> BOOLEAN]]  (whether hold-down timer is active for bundle)
    bundleEpoch     \* [Nodes -> [Pods -> 1..MAX_EPOCH]]  (bundle_epochs)
```

**State-space optimization tips:**
- `ribHost[n][n]`, `ribPod[n][n]`, `ribGrant[n][n]` can either be updated immediately on `cmd_notify` (modeling local loopback `mesh-local` zero-hop delivery) or with 1 async step; updating self-RIB synchronously on `cmd_notify` dramatically shrinks state space while preserving all inter-host BGP races!
- For `MC_CoreElection.cfg` (pure election/grant testing), drop `fenceTimer`, `leaseElapsed`, `staleTimer`, `localPhase="WAKING"` and collapse container execution to `{"STOPPED", "RUNNING"}` to explore millions of async interleavings rapidly.
- For `MC_TimingFencing.cfg` (split-brain safety), keep `leaseElapsed`, `fenceTimer`, `holdElapsed`, `staleTimer`, and `localPhase \in {"STOPPED", "RUNNING", "FENCING"}` with 1 pod and 3 anchors.

---

### 5.4 Concrete Action Table

Every transition in the TLA+ `Next` relation maps directly to `pod-mesh-ctl` functions:

| Action | Actors / Params | Exact Preconditions | State Effects | Code Citation |
| --- | --- | --- | --- | --- |
| **`ReconcileQuorum(n)`** | `n \in Nodes` | `alive[n]`, `RawQuorum(n)` holds (`ribHost[n][n] # "NONE"` and `2 * LiveAnchors(n) > Cardinality(Anchors)`). | `quorumActive'[n] = TRUE`; `leaseElapsed'[n] = 0`; executes Step 1 (`ELIGIBLE`/`VETOED` drift), Pass 1 (`obsOwner`, `inHold`, `holdElapsed`, `autoUnevict` check), Pass 2 (new-pod gate, `CLAIM_INTENT`/`CLAIM_GRANT`, promotion to `OWNED_RUNNING` or `OWNED_PAUSED`), Pass 3 (starts/stops `localPhase` toward `STARTING`/`STOPPING`). Updates `advPod[n]`, `advGrant[n]`, `bundleEpoch[n]`. | `compute_reconcile_plan:1977–2375`, `reconcile_once:4848–4898` |
| **`ReconcileLeaseGrace(n)`** | `n \in Nodes` | `alive[n]`, `~RawQuorum(n)`, `~drained[n]`, `quorumActive[n]`, `leaseElapsed[n] < LEASE_TIME`. | No-op on ownership, grants, and running pods (lease holds). | `2020–2032` |
| **`ReconcileStartFence(n)`** | `n \in Nodes` | `alive[n]`, `~RawQuorum(n)`, `(~quorumActive[n] \/ drained[n] \/ leaseElapsed[n] >= LEASE_TIME)`. | `quorumActive'[n] = FALSE`; withdraws `CLAIM_INTENT` & `CLAIM_GRANT` & `OWNED_PAUSED`/`WAKING` from `advPod[n]`/`advGrant[n]`; for every pod with `localPhase[n][p] \in {"STARTING", "RUNNING", "READY", "WAKING"}`, sets `localPhase'[n][p] = "FENCING"` and `fenceTimer'[n] = FENCE_TIME` (and clears `PAUSED` to `STOPPED`). | `2033–2080`, `4693–4792`, `4892–4897` |
| **`FinishFence(n)`** | `n \in Nodes` | `alive[n]`, `fenceTimer[n] = 0` and `\E p: localPhase[n][p] = "FENCING"`. | All `"FENCING"` pods transition to `"STOPPED"` (`SIGKILL` completed); withdraws `OWNED_RUNNING`/`READY` from `advPod[n]`. | `fence_local_pods:4758–4791` |
| **`PodStartComplete(n, p)`** | `n, p` | `alive[n]`, `localPhase[n][p] \in {"STARTING", "WAKING"}`. | `localPhase'[n][p] = "RUNNING"`; ensures `"OWNED_RUNNING" \in advPod'[n][p]` (`ExecStartPost announce`). | `3463`, `3677` |
| **`PodBecomeReady(n, p)`** | `n, p` | `alive[n]`, `localPhase[n][p] = "RUNNING"`. | `localPhase'[n][p] = "READY"`; adds `"READY"` to `advPod'[n][p]` (and clears wake routes/BGP). | `cmd_health:4231–4234`, `cmd_notify:3573–3579` |
| **`PodStopComplete(n, p)`** | `n, p` | `alive[n]`, `localPhase[n][p] = "STOPPING"`. | `localPhase'[n][p] = "STOPPED"`; withdraws `{"OWNED_RUNNING", "OWNED_PAUSED", "READY"}` from `advPod'[n][p]` (`ExecStopPost unready -> pre-withdraw -> withdraw`). | `3464–3466`, `3710–3730` |
| **`LazyPodWake(n, p)`** | `n, p` | `alive[n]`, `PodStartup[p] = "sleep"`, `localPhase[n][p] = "PAUSED"`, `quorumActive[n]`, `~drained[n]`, `"VETOED" \notin advPod[n][p]`, `"STOPPED" \notin advPod[n][p]`. | `localPhase'[n][p] = "WAKING"`; atomically swaps `"OWNED_PAUSED"` → `"OWNED_RUNNING"` in `advPod'[n][p]` (keeps wake routes until `READY`). | `cmd_notify("wake"):3658–3709` |
| **`LazyPodIdleSleep(n, p)`** | `n, p` | `alive[n]`, `PodStartup[p] = "sleep"`, `localPhase[n][p] \in {"RUNNING", "READY"}`, `quorumActive[n]`, `~drained[n]`, `"VETOED" \notin advPod[n][p]`. | `localPhase'[n][p] = "PAUSED"`; atomically swaps `{"OWNED_RUNNING", "READY"}` → `{"OWNED_PAUSED"}` in `advPod'[n][p]` (`withdraw` → `pause` intercept). | `cmd_notify("withdraw"):3710–3723`, `3624–3657` |
| **`EvictPod(n, p, sticky)`** | `n, p, sticky` | `alive[n]`, `p \in InstalledOn[p]`, `~masked[n][p]`, `localPhase[n][p] \in {"RUNNING", "READY", "PAUSED", "WAKING"}`. | Sets `autoUnevict'[n][p] = ~sticky`; adds `"VETOED"`, removes `{"ELIGIBLE", "READY", "CLAIM_INTENT"}` from `advPod'[n][p]`; transitions `localPhase` to `"STOPPING"` (with runtime mask applied *after* stop completes in v0.3.9; if `"PAUSED"`, immediately `"STOPPED"` + `withdraw`). | `cmd_evict:3766–3809` |
| **`AutoUnevict(n, p)`** | `n, p` | `alive[n]`, `autoUnevict[n][p]`, `~drained[n]`, `~IsStopped(n, p)`, `n \notin RibOwned(n, p)`, `\E h # n: h \in RibOwned(n, p) /\ (h \in RibReady(n, p) \/ h \in RibPaused(n, p))`. | `masked'[n][p] = FALSE`; `autoUnevict'[n][p] = FALSE`; removes `"VETOED"` from `advPod'[n][p]` (next reconcile restores `"ELIGIBLE"`). | `2147–2161`, `4867–4882` |
| **`DrainNode(n)` / `UndrainNode(n)`** | `n` | `alive[n]`, `~drained[n]` (or `drained[n]`). | Flips `drained'[n]`, sets `advHost'[n] = "STOPPED"` (or `"READY"`). | `1633–1648`, `3731–3734` |
| **`BgpPropagate(o, src)`** | `o, src \in Nodes` | `alive[o]`, `src \in reachable[o]` (or transitive path via live relays in 3-level), `src \in underlayUp[o]`. | Copies one subset/delta of `(advHost[src], advPod[src], advGrant[src])` into `(ribHost[o][src], ribPod[o][src], ribGrant[o][src])`; resets `staleTimer'[o][src] = 0`. *(To model partial/reordered NLRI delivery, allow updating `ribHost`, individual `ribPod` state flags, or `ribGrant` independently!)* | `compose_frr_config:2632–2847`, `parse_frr_vtysh_stream:1909–1974` |
| **`BgpWithdrawOnUnderlayLoss(o, src)`** | `o, src` | `alive[o]`, `src \notin underlayUp[o]`, `ribHost[o][src] # "NONE"`. | Immediately clears `ribHost'[o][src] = "NONE"`, `ribPod'[o][src] = empty`, `ribGrant'[o][src] = "NONE"` (`POD_MESH_UNDERLAY_CHECK=unicast`). | `1956–1957` |
| **`BgpStaleExpire(o, src)`** | `o, src` | `alive[o]`, `src \notin reachable[o]`, `staleTimer[o][src] >= GR_STALE_TIME`, `ribHost[o][src] # "NONE"`. | Clears `ribHost'[o][src]`, `ribPod'[o][src]`, `ribGrant'[o][src]` after GR stalepath timeout (models `underlay_check=none` or SAFI 133-only partition). | `2778–2781` |
| **`HostCrash(n)` / `Partition(S)` / `Heal`** | fault actions | Bounded fault budget (for liveness) or unconstrained (for safety). | Crash: `alive'[n] = FALSE`, stops all local pods, wipes `/run` state, removes `n` from `reachable`/`underlayUp`. Partition: disconnects `S` from `Nodes \ S` in `reachable` (and `underlayUp` if symmetric). | — |
| **`Tick`** | global time | No mandatory zero-time local fence completion overdue (or bounded relative progress). | Increments (saturating at max): `leaseElapsed[n]` when `alive[n] /\ quorumActive[n] /\ ~RawQuorum(n)`; `holdElapsed[n][p]` when `inHold[n][p]`; `staleTimer[o][src]` when `src \notin reachable[o] /\ ribHost[o][src] # "NONE"`; decrements `fenceTimer[n]` when `> 0`. | `mono_ms:225`, `2024`, `2184`, `4699` |

---

### 5.5 Safety Invariants & Liveness Properties

#### Safety Invariants (must hold in EVERY reachable state)

1. **`TypeOK`**: All variables stay within their declared domains.
2. **`AtMostOneRunningOwner` (Core Split-Brain Safety)**:
   $$\forall p \in \text{Pods}, \forall n_1, n_2 \in \text{Nodes}:\; (\text{IsActiveContainer}(n_1, p) \land \text{IsActiveContainer}(n_2, p)) \implies n_1 = n_2$$
   where $\text{IsActiveContainer}(n, p) \triangleq \text{localPhase}[n][p] \in \{\text{"STARTING"}, \text{"RUNNING"}, \text{"READY"}, \text{"STOPPING"}, \text{"WAKING"}, \text{"FENCING"}\}$.
   - *Expected TLC result:* **HOLDS** under symmetric underlay drop (`LEASE_TIME + FENCE_TIME < TAKEOVER_HOLD`) and `USE_ANCHOR_GRANTS = TRUE`; **VIOLATED** if `GR_STALE_TIME + LEASE_TIME + FENCE_TIME >= TAKEOVER_HOLD` with asymmetric SAFI 133-only partition (`Bug #5`) or if `USE_ANCHOR_GRANTS = FALSE /\ INTENT_TIME = 0`.
3. **`AtMostOneExclusiveOwner` (Including `PAUSED`)**:
   $$\forall p \in \text{Pods}, \forall n_1, n_2 \in \text{Nodes}:\; (\text{localPhase}[n_1][p] \neq \text{"STOPPED"} \land \text{localPhase}[n_2][p] \neq \text{"STOPPED"}) \implies n_1 = n_2$$
4. **`SingleGrantPerAnchorPerEpoch` (Vote Monotonicity / Uniqueness)**:
   An anchor never advertises two different `(slot1, e)` and `(slot2, e)` grants for the same bundle in the same epoch `e`, and `bundleEpoch[n][p]` is monotonically non-decreasing while `alive[n]`.
5. **`AtMostOneMajorityPerEpoch` (Quorum Intersection)**:
   $$\forall p \in \text{Pods}, \forall e \in 1..\text{MAX\_EPOCH}, \forall s_1, s_2 \in \text{Nodes}:\; (\text{HasGrantMajority}(p, s_1, e) \land \text{HasGrantMajority}(p, s_2, e)) \implies s_1 = s_2$$
6. **`CapacityRespected` (Post-Convergence / Per-Node Budget)**:
   For every alive host `n`, the sum of `PodMem`/`PodCpu` of pods with `localPhase[n][p] # "STOPPED"` (and not `FENCING`) never exceeds `(HostMaxMem[n], HostMaxCpu[n])`.
7. **`AntiAffinityRespected` (`Conflicts`)**:
   No alive host simultaneously runs two conflicting pods `p1 \in PodConflicts[p2]`.
8. **`NoRunningWithoutQuorumAfterLease` (Self-Fencing Bound)**:
   If `~quorumActive[n]` and `fenceTimer[n] = 0`, then `\A p: localPhase[n][p] = "STOPPED"`.
9. **`DrainedHostAcquiresNoNewPods`**:
   If `drained[n]`, `n` never emits `CLAIM_INTENT` or transitions a pod from `"STOPPED"` to `"STARTING"`/`"PAUSED"`.
10. **`ClusterStoppedRespected`**:
    If a live host advertises `STOPPED` and it has propagated to all hosts, no host promotes or keeps the pod running.

#### Liveness / Temporal Properties (under weak fairness `WF_vars(Reconcile / BgpPropagate / PodLifecycle / Tick)` + eventual fault stabilization)

1. **`EventuallyOwned` (Election & Failover Liveness)**:
   If a majority of anchors are alive, mutually reachable, and ≥ 1 eligible non-drained, non-vetoed host with sufficient capacity is connected to the anchor majority (and the pod is not cluster-stopped), then eventually `<>(\E n \in Nodes: localPhase[n][p] \in {"READY", "PAUSED"})`.
   - *Expected TLC result on faithful `v0.3.9` spec:* **VIOLATED** by **Bug #1** (split-grant deadlock), **Bug #2** (stale-grant failover deadlock), and **Bug #4** (new-pod quorum gate blocking 1-host pods and 2-host failover)!
   - *Expected TLC result with fixes enabled:* **HOLDS**!
2. **`EventuallyConvergesSingleOwner` (Split-Brain Self-Healing)**:
   Even if initialized in a transient dual-owner state (e.g., after an extreme clock stall), once BGP converges, the higher-IP owner yields (`owners[m] = active_owners[0]`) and eventually at most one owner remains.
3. **`EventuallyFencesOnQuorumLoss`**:
   `[](\A n: (alive[n] /\ PersistentNoQuorum(n)) ~> (\A p: localPhase[n][p] = "STOPPED"))`.
4. **`EvictionHandsOverAndAutoUnevicts`**:
   When a non-sticky `EvictPod(n, p, FALSE)` occurs with another eligible host `m` available, eventually `m` owns and reaches `READY` (or `PAUSED`), and subsequently `n` automatically clears `masked[n][p]` and `"VETOED"`.
5. **`LazyPodWakeAndSleepCycle`**:
   A woken lazy pod (`localPhase[n][p] = "WAKING"`) eventually reaches `"READY"` (removing wake routes) or is evicted on health failure; on clean idle exit it returns to `"PAUSED"` without dropping ownership (`inHold` never triggered on peers).

---

## 6. Suggested Protocol Fixes to Validate Alongside Faithful `v0.3.9`

If the TLA+ spec includes toggleable fix flags (`FIX_CLAIM_GRANT`, `FIX_NEW_POD_GATE`, `FIX_DRAIN_WAKING_WITHDRAW`), TLC can simultaneously prove the bugs exist in `v0.3.9` **and** prove the candidate fixes eliminate them:

1. **`FIX_CLAIM_GRANT` (Fixes Bugs #1, #2, #3)**:
   - In Pass 2 (`2249–2267`), change losing-claimant withdrawal so a claimant with `self_v6 != claim_winner` withdraws its `CLAIM_INTENT` (instead of being shadowed by `if self_v6 in valid_claimants`).
   - In Pass 1 (`2122–2162`), once `b.bundle_id` has an active owner, anchors should `ungrant` and increment `bundle_epochs[b.bundle_id] += 1` (or encode the candidate's requested epoch in `CLAIM_INTENT` so stale grants from prior elections can never block or falsely satisfy a new election).
   - For split-vote recovery when `valid_claimants` is non-empty and no claimant can reach majority in `epoch` (e.g., 2 anchors voted for different claimants in `epoch`), allow anchors to advance `epoch += 1` and re-vote for `claim_winner = min(valid_claimants, key=int)` (safe because no claimant has majority in `epoch`, or gated by a short split-vote timeout / epoch bump).
2. **`FIX_NEW_POD_GATE` (Fixes Bug #4)**:
   - Keep `b.bundle_id` marked as previously known/owned across failover (or only apply the gate on cold boot before `EOR` / `BMP_EOR_SYNC_CAP_MS`), instead of gating on `len(known_hosts) >= quorum_needed` which permanently blocks 1-host pods and 2-host failover.
3. **`FIX_PARSE_GRANT_KEY` (Fixes Bug #6)**:
   - Key `CLAIM_GRANT` in `parse_frr_vtysh_stream` by `(dst, src, svc, state, mem16, cpu)` (or keep the rule with highest `cpu`/epoch) so transient multi-epoch grants in FRR JSON cannot overwrite a newer grant with an older one.
4. **`FIX_DRAIN_WAKING_WITHDRAW` (Fixes Bug #7)**:
   - In Pass 1 (`2142–2146`), also emit `("withdraw", m.name)` when `(STATE_DIR / "waking" / m.name).exists()` or when the local systemd unit is not active/activating.
