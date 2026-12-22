# Clustering protocol and reference

Technical specification for `pod-mesh-ctl` (v0.4.0 causal BGP protocol): topology scaling, BGP routing domains, BMP control loop, 31-bit bit-packed SAFI 133 NLRI encoding, fencing inequality, configuration variables, generated units, and wire states. For setup, migration, and day-2 commands, see [docs/clustering.md](clustering.md).

## Flat `POD_MESH_NODES` and triad spillover

Making every host a quorum anchor couples quorum to workload maintenance and drives quadratic BGP session growth ($\frac{N(N-1)}{2}$). Instead of manual role assignment, every host carries the same ordered `POD_MESH_NODES` list, and `pod-mesh-ctl` maps consecutive 3-slot triads ($T_g = \text{nodes}[3g : 3g+3]$) into a bounded tree of up to three levels with fan-out `K = POD_MESH_FANOUT_TRIADS` (default `32`):

- Level 0 (`T_0 = nodes[0..2]`, role `anchor`): fixed root triad providing strict majority quorum (`2 of 3`). Anchors persist causal votes in `POD_MESH_PERSIST_DIR/anchor-votes.json` (default `/var/lib/systemd-pod-mesh/anchor-votes.json`).
- Level 1 (`T_1 .. T_K`, up to `3K` hosts): direct spokes peering upward to `T_0` in 2-level hub-and-spoke mode up to `3(1 + K)` hosts (`99` by default). Above that threshold, Level 1 triads act as `relay` nodes for Level 2 children.
- Level 2 (`T_{K+1} .. T_{K+K^2}`, role `spoke`): spillover leaf hosts peering upward to their Level 1 parent triad `T_{1 + (g - (K+1)) // K}` (hard cap `3(1 + K + K^2)` slots, `3,171` hosts by default).
- Slot-stable removals: replacing a decommissioned host with `-`, `none`, `null`, or `tombstone` preserves all later slot indices during rolling reloads.

Because only the 3 root anchors in triad `T_0` hold 2-of-3 quorum authority, causal election state is $O(1)$ independent of cluster size up to `3,171` hosts.

```mermaid
flowchart TB
    Net["Network"]

    subgraph Mesh["Mesh Topology from POD_MESH_NODES"]
        direction TB
        subgraph L0["Level 0: Root Anchor Triad T0 (nodes[0..2], 2-of-3 Quorum)"]
            direction LR
            A1["Anchor 0"] <-.->|"mesh-lateral"| A2["Anchor 1"] <-.->|"mesh-lateral"| A3["Anchor 2"]
        end

        subgraph L1["Level 1: Spokes or Relays (T1..TK, up to 3K hosts)"]
            direction LR
            W1["T1 (nodes[3..5])"]
            W2["T2 (nodes[6..8])"]
        end

        subgraph L2["Level 2: Automatic Spillover (more than 3 + 3K hosts)"]
            direction LR
            S1["Child Triads of T1"]
            S2["Child Triads of T2"]
        end

        L0 -.->|"mesh-down / mesh-up"| L1
        L1 -.->|"3-level spillover: mesh-down / mesh-up"| L2
    end

    Net --- Mesh
```

### BGP distribution across tiers

In **both** 2-level and 3-level modes, `pod-mesh-ctl compose-frr` emits the same three peer groups (`mesh-lateral`, `mesh-up`, and `mesh-down`) with RFC 8092 large-community valley-free route-maps:

- Ingress tagging strips any prior tags in `lc-mesh-any` first, then tags `mesh-down` with `4294967295:133:1` (`from-down`), `mesh-lateral` with `4294967295:133:2` (`from-lateral`), and `mesh-up` with `4294967295:133:3` (`from-up`).
- Egress to `mesh-up` and `mesh-lateral` permits only locally originated routes (`as-mesh-local-only`) or `from-down` routes (`lc-mesh-from-down`), stripping `lc-mesh-any` on exit.
- Egress to `mesh-down` permits all routes, stripping `lc-mesh-any` on exit.
- In 2-level mode (`len(nodes) <= 3 * (1 + K)`), defaults are `POD_MESH_TAKEOVER_HOLD_MS=18000` and `POD_MESH_EBGP_MULTIHOP=4`.
- In 3-level spillover mode (`len(nodes) > 3 * (1 + K)`), defaults scale to `POD_MESH_TAKEOVER_HOLD_MS=26000` and `POD_MESH_EBGP_MULTIHOP=8` to cover the extra relay transit hop budget.

### BGP Graceful Restart policy on SAFI 133

Stale SAFI 133 records retained across Graceful Restart can refresh an isolated owner's lease past `POD_MESH_LEASE_MS` and violate single-runner safety. v0.4.0 disables BGP Graceful Restart on all SAFI 133 mesh sessions while preserving ToR unicast GR:

- `compose_frr_config` emits `neighbor mesh-{lateral,up,down} graceful-restart-disable` on inter-host mesh peer groups (overriding global `bgp graceful-restart` per peer; FRR cannot toggle the F-bit per AFI/SAFI on a shared session).
- `build_bgp_open_and_keepalive` omits `(AFI=2, SAFI=133)` from the local `mesh-local` BGP OPEN Graceful Restart capability tuple while keeping `(2, 1)` IPv6 unicast and `(1, 1)` IPv4 unicast intact.
- If a deployment requires unicast GR between cluster peers, isolate SAFI 133 on a dedicated session or keep GR disabled on the mesh peer groups.

## Routing domains: unicast forwarding (SAFI 1) versus FlowSpec state (SAFI 133)

Each host `bgpd` process (`pod-bgp.service`) keeps packet forwarding (SAFI 1) and scheduler state replication (SAFI 133) in separate address families so scheduler records never enter the Linux kernel routing table.

| Property | Unicast domain (AFI 1/2, SAFI 1) | FlowSpec state domain (AFI 2, SAFI 133) |
| --- | --- | --- |
| Primary role | Route live network traffic to host loopbacks and pod VIPs | Replicate host capacity, pod eligibility, causal epochs, and anchor votes |
| BGP neighbours | Top-of-rack switches over VLAN subinterfaces plus local `pod-mesh-ctl` speaker (`mesh-local` on `[fd00::2]:1791`) for paused/waking lazy-pod VIPs | Cluster peers (`mesh-lateral`, `mesh-up`, `mesh-down`, with `graceful-restart-disable`) plus local `mesh-local` speaker on `[fd00::2]:1791` |
| Linux kernel FIB impact | Installed by `zebra` for packet forwarding | Held in `bgpd` memory; never installed into the kernel forwarding table or nftables |
| Role during failure | Withdraws a dead host's `/128` loopback when its physical link drops | Solver cross-checks SAFI 133 records against SAFI 1 (when `POD_MESH_UNDERLAY_CHECK=unicast`) and discards rules from unreachable hosts |

```mermaid
flowchart TB
    subgraph Fabric["Physical Switch Fabric (SAFI 1 Unicast Only)"]
        ToR["Spine / Leaf Switches"]
    end

    subgraph HostBGP["Host pod-bgp.service (FRR bgpd in Host Netns)"]
        SAFI1["SAFI 1: IPv6/IPv4 Unicast RIB (Host /128 loopbacks, wake VIPs)"]
        SAFI133["SAFI 133: IPv6 FlowSpec RIB (In-memory causal cluster state)"]
    end

    subgraph PeerHosts["Remote Cluster Hosts"]
        Peers["Peer bgpd Daemons (mesh-lateral, mesh-up, mesh-down, GR disabled)"]
    end

    subgraph HostMesh["Host pod-mesh-ctl and systemd"]
        Speaker["1. mesh-node@.service (iBGP speaker on [fd00::2]:1791)"]
        Reconciler["3. mesh-bmp.service (BMP trigger 127.0.0.1:1790, inotify, NFLOG 133)"]
        Persist["Durable Store (/var/lib/systemd-pod-mesh/anchor-votes.json)"]
        RunState["Runtime State (/run/systemd-pod-mesh/owned-epoch, paused, waking)"]
        Targets["4. systemd Targets (mesh-quorum, mesh-elect@, mesh-ready@)"]
        Health["5. mesh-health@.service (Stage 2 app and inner BGP probe)"]
    end

    subgraph MobilePod["Mobile Pod pod-mesh-redis.service (Private VLAN Netns)"]
        InnerBGP["Inner Stage 2 bgpd and Apps (Announces pod VIPs on SAFI 1)"]
    end

    ToR <-->|"Physical VLAN links (SAFI 1)"| SAFI1
    Speaker -->|"Local capacity (svc=0) and causal pod states (svc=1, codes 1..11)"| SAFI133
    SAFI133 <-->|"2. Multihop eBGP over loopbacks (no GR on mesh peers)"| Peers
    SAFI133 -.->|"BMP wakeup and EOR trigger"| Reconciler
    SAFI1 -.->|"BMP monitor + bgpd.vty snapshot"| Reconciler
    Reconciler -->|"fsync before advertise"| Persist
    Reconciler <-->|"Recover epoch and wake phase"| RunState
    Reconciler ==>|"Starts or stops"| Targets
    Targets ==>|"Wants="| MobilePod
    MobilePod -->|"Checks Stage 2 readiness"| Health
    Health -->|"Emits ready(slot, epoch)"| Speaker
    InnerBGP -->|"Dedicated pod VLAN (SAFI 1 VIPs)"| ToR
```

## Five-stage causal SAFI 133 control loop

`pod-mesh-ctl` encodes scheduler state into 6-component RFC 8956 IPv6 FlowSpec NLRIs (`53`-byte body, `54` bytes with 1-byte length prefix `0x35`): `Destination Prefix`, `Source Prefix`, `IP Protocol`, `Destination Port`, `Source Port`, and `Packet Length`.

1. Local state injection (`[fd00::2]:1791`): `bgpd` connects to `mesh-node.socket` (`pod-mesh-ctl speak`). The speaker computes free memory and CPU (after static `pod-*.service` reserves and the `1024 MiB` / `50%` Stage 0 floor) and scans `/usr/local/lib/systemd/system/pod-mesh-*.service` (and other standard systemd unit directories). It advertises host capacity (`svc=0`) and one rule per installed mobile pod (`svc=1, state=1` for `ELIGIBLE`, or `state=4` for `VETOED` when masked or failed). On reconnect, `_build_initial_speak_snapshot` (wrapped by `_build_initial_speak_updates`) rebuilds the full snapshot from `/run/systemd-pod-mesh/` (including `WAKING`, `RELEASED`, `SPLIT_VOID`, and 31-bit packed epochs) and seeds `last_pod_wire` so post-reconnect withdrawals and epoch transitions cleanly withdraw initially advertised NLRIs.
2. Inter-host BGP replication: host `bgpd` propagates SAFI 133 rules over multihop eBGP sessions (`mesh-lateral`, `mesh-up`, `mesh-down`) with `graceful-restart-disable`. Because `epoch` is encoded inside the NLRI itself (not as a path attribute), distinct epochs are distinct prefixes in FRR's RIB and cannot suppress one another during best-path selection.
3. Event-driven BMP triggers, `inotify`, and `NFLOG` wake (`127.0.0.1:1790`): FRR streams `bmp mirror`, `bmp monitor ipv6 unicast post-policy`, and `bmp stats interval 3000` frames to `mesh-bmp.service`. `mesh-bmp.service` does **not** maintain an incremental RIB cache: it uses BMP frames (`PEER_UP`, `PEER_DOWN`, `ROUTE_MONITORING`, `ROUTE_MIRRORING`) purely as wakeup and End-of-RIB (`EOR`) triggers (on `PEER_UP`, deferring reconcile up to `BMP_EOR_SYNC_CAP_MS = 2000 ms` until `EOR`). Every reconcile reads a fresh point-in-time snapshot over `AF_UNIX` from `/run/pods/<bgp_pod>/vol/<frr_run_vol>/bgpd.vty` (`show bgp ipv6 unicast prefix-list pl-mesh-nodes-v6 json`, falling back on `OSError` to `show bgp ipv6 unicast json`, plus `show bgp ipv6 flowspec detail json`). There is no `vtysh` subprocess fallback. `mesh-bmp.service` also watches `/run/systemd-pod-mesh/*` and unit directories with `inotify`, listens on netlink `NFLOG` group `133` for `POD-MESH-WAKE` traffic triggers, and runs periodic wakeups every `min(3000, max(500, lease_ms // 4))` (`1 s` at the default `4000 ms` lease; `10 s` without quorum). When `POD_MESH_UNDERLAY_CHECK=unicast`, rules whose originating host `/128` is absent from SAFI 1 unicast are discarded.
4. Deterministic solver, durable anchor votes, and grant-backed owner lease:
   - Anchors boot with `eor_synced=False` and `cmd_bmp` (`pod-mesh-ctl:6900–7080`) waits for BMP `EOR` from a **peer anchor** (`anchors - {self_v6}`, ignoring `mesh-local` EOR via `consume_bmp_events_with_peers`), arming the `max(2000, bgp_hold_sec * 1000)` ms fallback deadline **when the BMP client connects**.
   - `parse_frr_vtysh_stream` keys `rules_by_key` by the full NLRI tuple `(dst, src, svc, state, epoch_hi, srcp, pktlen)`, and `_index_safi_rib_v04` performs an order-independent monotonic max-epoch reduction per `(dst, src, state)` (filtering out `OWNED_*`, `READY`, `PAUSED`, and `WAKING` entries superseded by `RELEASED` with `rel_ep >= ep`).
   - Claimants request fresh causal ballots `claim_ep = max_epoch_seen + 1` (no broken new-pod quorum gate; 1-host and 2-host pods operate whenever a 2-of-3 anchor quorum is live).
   - Root anchors persist updated `grants` (`(slot, epoch)`) and `split_voids` (`epoch`) durably to `POD_MESH_PERSIST_DIR/anchor-votes.json` (`write -> flush -> fsync -> chmod -> os.replace -> dir fsync`) **before** advertising `CLAIM_GRANT` (`state=8`) or `SPLIT_VOID` (`state=11`) over BGP. Persisted votes reject epoch regression and same-epoch double-voting.
   - **Strict 3-way `SPLIT_VOID(e)`**: anchors emit `SPLIT_VOID(e)` for 0 ms advancement **only** when all 3 root anchors voted in `e` for 3 distinct slots (`|{s0, s1, s2}| = 3`). If only 2 anchors voted for distinct slots and the 3rd is offline or unseen, anchors withdraw their epoch-`e` grants and wait the full `POD_MESH_TAKEOVER_HOLD_MS` before advancing to `e + 1` (unless all conflicting slots emit `RELEASED(e)`).
   - **Grant-backed 2-of-3 owner lease**: active owners retain a bundle only while observing `2-of-3` live `CLAIM_GRANT(self_slot, e >= owned_epoch)` records in SAFI 133. Losing grant majority starts the per-bundle lease timer (`POD_MESH_LEASE_MS`, default `4000 ms`) and self-fences just that bundle on expiry while keeping `mesh-quorum.target` up if host-level anchor quorum holds. (This closes both pre-propagation partitions and non-transitive ISL splits.)
   - **Withdrawal-anchored `TAKEOVER_HOLD`**: when an un-released granted owner disappears, anchors start `POD_MESH_TAKEOVER_HOLD_MS` at the moment they **withdraw `CLAIM_GRANT(slot, e)`** (immediately under Option 3b `POD_MESH_GRANT_PIN_GRACE_MS=0`, or after the brief pin grace under Option 3a `POD_MESH_GRANT_PIN_GRACE_MS > 0`). Post-reboot un-released persisted grants start a fresh full `TAKEOVER_HOLD` on the monotonic clock before advancing to `e + 1`.
   - Promotion starts `mesh-elect@<pod>.target` (`OWNED_RUNNING`, `state=6`) or parks in `OWNED_PAUSED` (`state=7`) for `POD_MESH_STARTUP=sleep` pods (installing `table 196` routes to the `pod-wake0` dummy device with `blackhole` fallback, `raw PREROUTING`/`OUTPUT` `POD-MESH-WAKE` `NFLOG` group `133` rules, and BGP unicast wake routes with discard next-hops `fd00::196` / `192.0.2.196` and Large Community `4294967295:196:10`).
5. Dataplane convergence, 0 ms `RELEASED(e)` handover, and causal `auto-unevict`:
   - `ExecStartPost` notifies the speaker to advertise active ownership (`state=6`, `OWNED_RUNNING`), while waking lazy pods advertise `WAKING` (`state=9`) on the wire and retain `table 196` wake routes and BGP unicast wake advertisements until `READY` (make-before-break).
   - `mesh-health@<pod>.service` runs Stage 2 unit checks, inner BGP checks (`POD_MESH_HEALTH_BGP_BMP_LISTEN` or `pod-exec vtysh`), command probes, or OCI `user.pod.healthcheck` fallbacks. Passing probes advertise `READY(slot, e)` (`state=2`), activating `mesh-ready@<pod>.target` across all hosts in quorum and withdrawing any `table 196` wake routes and BGP unicast wake routes.
   - Voluntary teardown (`evict`, `drain-node`, `stop-cluster`, or self-fence completion) withdraws from all non-`STOPPED` phases (`PAUSED`, `WAKING`, `RUNNING`, `READY`) and emits `RELEASED(root, e)` (`state=10`) **after** containers stop (and for `BindsTo` bundles, only once all members stop), enabling **0 ms** handover to `e + 1` with no `VOLUNTARY_HANDOVER_HOLD_MS` delay. Stale `RELEASED(e_old)` records are withdrawn via `unrelease` once **all configured anchors are live** and have advanced past `e_old` (`pod-mesh-ctl:3054–3062`).
   - Non-sticky `mesh-evict` persists `evict_epoch` in `/run/systemd-pod-mesh/auto-unevict/<unit>` (`"<v6> <epoch>"`) and `/run/systemd-pod-mesh/vetoed/<unit>` (`"<v6> <slot> <epoch>"`). Causal `auto-unevict` clears `VETOED` and unmasks the unit **only** when another live owner reaches `READY(e')` with `e' > evict_epoch` (never on `OWNED_PAUSED`, preventing lazy-pod ping-pong).

## Fencing inequality (Option 3b vs Option 3a)

With BGP Graceful Restart disabled on SAFI 133, single-runner safety (`AtMostOneRunningOwner`) reduces to one fencing inequality validated by `check_fencing_inequality` (taking bounded clock skew `±POD_MESH_CLOCK_SKEW_PPM` around `D = 1,000,000`):

```text
(BGP_HOLD + TRANSIT_DELAY + RECONCILE_LAG) * dMin * dMax
  + (LEASE + FENCE_STOP) * D * dMax
  < TAKEOVER_HOLD * D * dMin
```

Where:

- `dMin = D - POD_MESH_CLOCK_SKEW_PPM`, `dMax = D + POD_MESH_CLOCK_SKEW_PPM` (default `±500 ppm`).
- `BGP_HOLD = POD_MESH_BGP_HOLD_SEC * 1000` (default `6000 ms`).
- `TRANSIT_DELAY = 0 ms` in 2-level mode, or `POD_MESH_BGP_HOLD_SEC * 1000` in 3-level spillover mode.
- Default 2-level budget: `(6000 + 0 + 1000) + 4000 + 5000 = 16000 ms` (`min_takeover_hold > 16012.5 ms` at `±500 ppm`) vs default `POD_MESH_TAKEOVER_HOLD_MS = 18000 ms`.
- Default 3-level spillover budget: `(6000 + 6000 + 1000) + 4000 + 5000 = 22000 ms` (`min_takeover_hold > 22015.5 ms` at `±500 ppm`) vs default `POD_MESH_TAKEOVER_HOLD_MS = 26000 ms`.
- If explicit overrides violate the inequality, `pod-mesh-ctl` prints a warning to stderr and marks `fencing_safe: false` in `mesh-config` and `mesh-status` (still honoring explicit overrides).

Restart behavior for `pod-bgp.service`:

- **Option 3b (default: `POD_MESH_GRANT_PIN_GRACE_MS=0`)**: anchors revoke `CLAIM_GRANT` immediately when an owner's BGP session drops and start `POD_MESH_TAKEOVER_HOLD_MS`. Voluntarily drain owned pods (`drain-node`) before restarting `pod-bgp.service` for 0 ms planned handover.
- **Option 3a (optional: `POD_MESH_GRANT_PIN_GRACE_MS > 0`)**: anchors pin `CLAIM_GRANT` for a brief grace window (for example `6000`–`8000 ms`) across transient `pod-bgp` restarts before revoking and starting the full `POD_MESH_TAKEOVER_HOLD_MS`. Safety is preserved because `TAKEOVER_HOLD` begins only *after* revocation.

## Configuration reference

### Host settings on `pod-bgp.service`

| Environment variable | Default | Description |
| --- | --- | --- |
| `POD_MESH_SELF_V6` | required | Local host IPv6 loopback address |
| `POD_MESH_NODES` | required | Identical ordered slot-stable list of cluster IPv6 loopbacks (`-`/`none`/`null`/`tombstone` for tombstoned slots); slots `0..2` form root anchor triad `T_0` |
| `POD_MESH_FANOUT_TRIADS` | `32` | Child triads per parent triad (`3(1 + K)` 2-level threshold; `3(1 + K + K^2)` 3-level cap) |
| `POD_MESH_EBGP_MULTIHOP` | `4` (2-level) / `8` (3-level spillover) | eBGP multihop TTL on inter-host mesh peer groups |
| `POD_MESH_LOCAL_ASN` | auto-mirrored from FRR `OPEN` | Local speaker ASN (defaults to 4-byte iBGP matching host `bgpd`) |
| `POD_MESH_LOCAL_SPEAKER_V6` | `fd00::2` | Loopback address for the local SAFI 133 speaker socket |
| `POD_MESH_LOCAL_SPEAKER_PORT` | `1791` | TCP port for the local SAFI 133 speaker socket |
| `POD_MESH_BMP_LISTEN` | `127.0.0.1:1790` | Local address and port for the FRR BMP event stream |
| `POD_MESH_HEALTH_BGP_BMP_LISTEN` | empty | Optional local BMP listen address and port (for example `127.0.0.1:1792`) for event-driven inner BGP health probing |
| `POD_MESH_BGP_POD` | `pod-bgp` | Name of the host BGP container unit |
| `POD_MESH_BGP_APP` | `bgpd` | Stage 2 app identifier inside the host BGP pod running FRR `bgpd` |
| `POD_MESH_FRR_BASE_DIR` | `conf` volume `source`/`src` in unit, else `/etc/frr` | Directory containing the base underlay `frr.conf` |
| `POD_MESH_FRR_CONF_VOL` | `conf` | Volume name inspected to locate the base FRR configuration directory |
| `POD_MESH_FRR_CONF_TARGET` | `/vol/conf` | Container mount target intercepted by `pod-runtime` for composed `frr.conf` |
| `POD_MESH_FRR_RUN_VOL` | `run` | Volume subdirectory under `/run/pods/<pod>/vol/` holding `bgpd.vty` |
| `POD_MESH_PERSIST_DIR` | `/var/lib/systemd-pod-mesh` | Durable directory (`0700`) holding `anchor-votes.json` (can also be set in the caller environment) |
| `POD_MESH_SELF_ANNOUNCE_UNICAST` | `false` | Advertise `POD_MESH_SELF_V6/128` over `ipv6 unicast` across mesh peers with prefix-list `pl-mesh-nodes-v6` and valley-free route-maps (`true`/`1`/`yes`/`on`) |
| `POD_MESH_UNDERLAY_CHECK` | `unicast` | Underlay reachability check for received FlowSpec rules (`unicast` requires originator `/128` in IPv6 unicast RIB; `none` disables the check) |
| `POD_MESH_RESERVE_MEM_MB` | derived from static `pod-*.service` | Override static memory reserve in MiB |
| `POD_MESH_RESERVE_CPU_PCT` | derived from static `pod-*.service` | Override static CPU reserve in percent |
| `POD_MESH_PRE_WITHDRAW_HOOK` | empty | Global fallback executable run by `mesh-pre-withdraw` as `<hook> "<unit>" --on-stop` before claim withdrawal |
| `POD_MESH_BGP_KEEPALIVE_SEC` | `2` | Keepalive interval in seconds on inter-host mesh BGP sessions |
| `POD_MESH_BGP_HOLD_SEC` | `6` | Hold time in seconds on inter-host mesh BGP sessions |
| `POD_MESH_GR_RESTART_SEC` | `15` | Global BGP Graceful Restart time in seconds (applies to non-mesh ToR unicast sessions; disabled on mesh peer groups and omitted for SAFI 133 on `mesh-local`) |
| `POD_MESH_GR_STALEPATH_SEC` | `20` | Global BGP Graceful Restart stale-path retention time in seconds (non-mesh unicast only) |
| `POD_MESH_LEASE_MS` | `4000` | Monotonic quorum / grant-backed owner lease duration in milliseconds before self-fencing |
| `POD_MESH_FENCE_STOP_MS` | `5000` | Maximum teardown budget in milliseconds before `SIGKILL` during self-fencing |
| `POD_MESH_INTENT_MS` | `0` | Pre-start claim window in milliseconds (`0` selects v0.4 causal anchor-grant mode; set `> 0` for legacy timer fallback) |
| `POD_MESH_ANCHOR_GRANTS` | `true` when `POD_MESH_INTENT_MS <= 0` | Enable v0.4 causal `CLAIM_GRANT` / `RELEASED` / `SPLIT_VOID` anchor-quorum protocol |
| `POD_MESH_TAKEOVER_HOLD_MS` | `18000` (2-level) / `26000` (3-level spillover) | Withdrawal-anchored wait duration in milliseconds after revoking an un-released grant before advancing to `e + 1` |
| `POD_MESH_GRANT_PIN_GRACE_MS` | `0` | Option 3b (`0`) revokes grants immediately on peer loss; Option 3a (`> 0`) pins grants for this grace period before revoking and starting `TAKEOVER_HOLD` |
| `POD_MESH_RECONCILE_LAG_MS` | `1000` | Worst-case reconciler scheduling lag budget in milliseconds used by `check_fencing_inequality` |
| `POD_MESH_CLOCK_SKEW_PPM` | `500` | Bounded monotonic clock skew (±ppm) used by `check_fencing_inequality` |
| `POD_MESH_HEALTH_INTERVAL_MS` | `5000` | Default interval in milliseconds between Stage 2 health probes |
| `POD_MESH_HEALTH_STARTUP_GRACE_MS` | `45000` | Default startup grace window in milliseconds before health probe eviction |
| `POD_MESH_HEALTH_FAIL_THRESHOLD` | `3` | Consecutive failed health probes after readiness before eviction |

### Mobile pod settings on `pod-mesh-<name>.service`

| Directive or environment variable | Default | Description |
| --- | --- | --- |
| `Environment=POD_MESH_V6=<ipv6>` | required | Unique IPv6 `/128` identifier for the pod in SAFI 133 FlowSpec records |
| `MemoryMax=` | `256M` | Host-level memory budget deducted by the placement solver (falls back to `MemoryHigh=` if unset) |
| `CPUQuota=` | `50%` | Host-level CPU budget deducted by the placement solver |
| `CPUWeight=` | `100` | Placement priority (higher-weight bundles are placed first) |
| `BindsTo=pod-mesh-<other>.service` | none | Co-locate this pod on the same host as `<other>` as an atomic bundle (`RELEASED(root, e)` emitted only after all members stop) |
| `Conflicts=pod-mesh-<other>.service` | none | Prevent placing this pod on the same host as `<other>` |
| `Environment=POD_MESH_HEALTH_APPS=<csv>` | empty | Stage 2 units verified via `systemctl -M <pod> is-active --quiet` |
| `Environment=POD_MESH_HEALTH_BGP_AFI=ipv4\|ipv6` | empty | Verify inner `bgpd` has at least one `Established` peer in this address family |
| `Environment=POD_MESH_HEALTH_BGP_PEERS=<csv>` | all peers | Restrict the inner BGP health check to specific peer interfaces or addresses |
| `Environment=POD_MESH_HEALTH_BGP_APP=<app>` | `bgpd` | Stage 2 app identifier passed to `pod-exec` for the inner BGP health check |
| `Environment=POD_MESH_HEALTH_CMD=<cmd>` | empty | Custom shell health check run on the host; when unset, `pod-mesh-ctl` falls back to `user.pod.healthcheck` on the Stage 2 image (with its `Interval`, `StartPeriod`, `Retries`, and `Timeout` as fallback defaults) |
| `Environment=POD_MESH_STARTUP=active\|sleep` | `active` | Startup mode (`sleep`, `paused`, or `on-demand` claims ownership in `OWNED_PAUSED`, `state=7`, until woken) |
| `Environment=POD_MESH_WAKE_VIPS=<csv>` | `<POD_MESH_V6>/128` when `POD_MESH_STARTUP=sleep`, else empty | Comma- or space-separated VIP CIDRs routed into `table 196` via `pod-wake0` (fallback `blackhole`), `POD-MESH-WAKE` `NFLOG` triggers, and BGP unicast wake advertisements (`4294967295:196:10`, next-hops `fd00::196` / `192.0.2.196`) while paused or waking |
| `Environment=POD_MESH_WAKE_PORTS=<csv>` | empty | Optional comma- or space-separated `<proto>/<port>` or `<proto>:<port>` or `<port>` filter list (`tcp`/`udp`, default `tcp`) narrowing `POD-MESH-WAKE` `NFLOG` triggers |
| `Environment=POD_MESH_PRE_WITHDRAW_HOOK=<path>` | global default | Per-pod hook run by `mesh-pre-withdraw` as `<path> "<unit>" --on-stop` before withdrawing ownership |

## Persistence paths and runtime state layout

| Path | Lifetime | Contents and purpose |
| --- | --- | --- |
| `/var/lib/systemd-pod-mesh/anchor-votes.json` | Durable (`0700` dir, `0600` file, `POD_MESH_PERSIST_DIR`) | Atomic `write -> flush -> fsync -> os.replace -> dir fsync` store of `{"version": 1, "grants": {<root>: {"slot": <s>, "epoch": <e>}}, "split_voids": {<root>: <e>}}` persisted **before** advertising `CLAIM_GRANT` or `SPLIT_VOID`. Prevents double-voting across anchor reboots. |
| `/run/systemd-pod-mesh/reconciler-state.json` | Volatile (`/run`) | Reconciler snapshot including `quorum_active`, `observed_owners`, `ungraceful_lost_ms`, `claiming_since_ms`, `bundle_epochs`, and `evict_epochs`. |
| `/run/systemd-pod-mesh/owned-epoch/` | Volatile (`/run`) | Per-bundle `"<epoch> <slot>"` files preserving active ownership epochs across `mesh-bmp.service` restarts so the reconciler does not self-fence or re-claim. |
| `/run/systemd-pod-mesh/released/` and `released-epoch/` | Volatile (`/run`) | Active `RELEASED(slot, epoch)` records and monotonic released-epoch watermarks blocking stale-grant re-claim. |
| `/run/systemd-pod-mesh/grants/` and `split-voids/` | Volatile (`/run`) | Currently advertised anchor `CLAIM_GRANT` and `SPLIT_VOID` triples (distinguishing live advertised votes from persisted-only votes after reboot). |
| `/run/systemd-pod-mesh/paused/` and `waking/` | Volatile (`/run`) | Lazy-pod ownership phase markers; wake atomically renames `paused/<unit>` to `waking/<unit>`. |
| `/run/systemd-pod-mesh/vetoed/`, `auto-unevict/`, `stopped/`, `ready/`, `claiming/`, `drained` | Volatile (`/run`) | Local eviction epochs (`"<v6> <slot> <epoch>"` in `vetoed/`, `"<v6> <epoch>"` in `auto-unevict/`), cluster-stop flags, readiness markers, claim states, and node drain flag. |
| `/run/systemd-pod-mesh-frr/` | Volatile (`/run`) | Composed `frr.conf` directory bind-mounted into `pod-bgp` in place of the base `conf` volume. |

## Generated runtime units

`pod-runtime mesh-bootstrap` creates `POD_MESH_PERSIST_DIR` (`0700`) and `/run/systemd-pod-mesh/*`, installs `pod-mesh-ctl` runtime units under `/run/systemd/system/`, replaces the `local <speaker_v6>/128 dev lo` route, syncs `POD-MESH-BGP` firewall rules, ensures `table 196` wake `ip rule` entries and `POD-MESH-WAKE` chains, and starts the socket/service units:

| Generated unit | Role |
| --- | --- |
| `mesh-quorum.target` | Active while majority anchor quorum holds (`2 * live_anchors > total_anchors`) and during the `POD_MESH_LEASE_MS` quorum lease |
| `mesh-elect@<pod>.target` | Active on the single winning host for `<pod>`; binds to `mesh-quorum.target` and `Wants=<pod>.service` |
| `mesh-ready@<pod>.target` | Active on all hosts in quorum while `<pod>` passes its health probes |
| `mesh-health@<pod>.service` | Runs `pod-runtime mesh-health <pod>` while `<pod>.service` is active |
| `mesh-stepdown@<pod>.service` | Triggered via `OnFailure=` to run `pod-runtime mesh-evict <pod>` if `<pod>` hits `StartLimitBurst` |
| `pod-mesh-.service.d/10-mesh.conf` | Drop-in binding every `pod-mesh-*.service` unit to `mesh-elect@%N.target` and running `ExecStartPost=mesh-notify announce %N`, `ExecStopPost=mesh-notify unready %N`, `ExecStopPost=-mesh-pre-withdraw %N`, and `ExecStopPost=mesh-notify withdraw %N` |
| `mesh-bmp.socket` and `mesh-bmp.service` | Persistent BMP trigger consumer (`127.0.0.1:1790`), `inotify` watcher, and `NFLOG` group `133` wake listener with `ReadWritePaths=<persist_dir> /run/systemd-pod-mesh` |
| `mesh-node.socket` and `mesh-node@.service` | Local BGP speaker on `[fd00::2]:1791` negotiating `(2, 133)` FlowSpec (no GR), `(2, 1)` IPv6 unicast (with GR), and `(1, 1)` IPv4 unicast (with GR) |

## SAFI 133 31-bit bit-packed NLRI layout and wire states

v0.4.0 packs a **31-bit monotonic epoch** (`0..2,147,483,647`, ~68 years at 1 failover/second) and **16-bit slot** (`0..65,535`; cluster slots `0..3,170`) inside the existing **54-byte** IPv6 FlowSpec NLRI with zero extra bytes or BGP path attributes:

```text
+------+-----+-----+----------+------+-----+-----+----------+------+------+------+------+------+------+------+------+------+------+
| Len  | T=1 | 80  | 00 + dst | T=2  | 80  | 00 + src       | T=3  | 0x81 | u8   | T=5  | 0x91 | u16  | T=6  | 0x91 | u16  | T=10 | 0x91 | u16  |
| 1 B  | 1 B | 1 B | 1+16 B   | 1 B  | 1 B | 1+16 B         | 1 B  | 1 B  | 1 B  | 1 B  | 1 B  | 2 B  | 1 B  | 1 B  | 2 B  | 1 B  | 1 B  | 2 B  |
+------+-----+-----+----------+------+-----+-----+----------+------+------+------+------+------+------+------+------+------+------+
  0x35                                                        proto (state)        dstp (svc+ep_hi)     srcp (slot/mem)      pktlen (ep_lo/cpu)
```

Field encoding (`pack_pod_nlri_fields` / `unpack_safi133_fields`):

```text
HOST_CAPACITY (svc=0): dstp = 0 (bit 0 = 0),              srcp = alloc_mem_16m, pktlen = alloc_cpu_pct
POD_RECORD    (svc=1): dstp = ((epoch >> 16) << 1) | 1,   srcp = slot,          pktlen = epoch & 0xFFFF
```

For `epoch < 65536`, `epoch_hi = 0` yields `dstp = 1`, matching v0.3.9. Encoding `epoch` inside the NLRI avoids two FRR traps with Large Communities: `show bgp ipv6 flowspec json` omits Large Communities, and path-attribute-only epochs allow BGP best-path selection across spillover relays to suppress newer epochs behind older ones.

### `PodWireState` codes (`proto`, FlowSpec Type 3, `1..11`)

| `svc` (`dstp & 1`) | `state` (`proto`) | Name | `dst` | `srcp` | `pktlen` | Meaning |
| --- | --- | --- | --- | --- | --- | --- |
| `0` | `2` | `HOST_CAPACITY READY` | `host_v6` | `alloc_mem_16m` | `alloc_cpu_pct` | Host is active and advertising allocatable memory (`16 MiB` blocks) and CPU (`%`) |
| `0` | `3` | `HOST_CAPACITY STOPPED` | `host_v6` | `0` | `0` | Host is drained (`drain-node`); retains quorum visibility while shedding mobile pods |
| `1` | `1` | `ELIGIBLE` | `pod_v6` | `0` | `0` | Pod unit is installed, unmasked, and non-failed on `src` |
| `1` | `2` | `READY` | `pod_v6` | `owner_slot` | `e & 0xFFFF` | Pod is running and passing probes at epoch `e`; triggers causal `auto-unevict` only when `e > evict_epoch` |
| `1` | `3` | `STOPPED` | `pod_v6` | `0` | `0` | Administrative cluster-wide stop (`stop-cluster`) |
| `1` | `4` | `VETOED` | `pod_v6` | `owner_slot` | `e & 0xFFFF` | Host has evicted, masked, or failed this pod (anchors `evict_epoch` when evicted while owned) |
| `1` | `5` | `CLAIM_INTENT` | `pod_v6` | `owner_slot` | `e & 0xFFFF` | Candidate requesting election at fresh causal ballot `e = max_epoch_seen + 1` |
| `1` | `6` | `OWNED_RUNNING` | `pod_v6` | `owner_slot` | `e & 0xFFFF` | Active pod ownership lock at epoch `e` (backed by 2-of-3 active `CLAIM_GRANT` votes) |
| `1` | `7` | `OWNED_PAUSED` | `pod_v6` | `owner_slot` | `e & 0xFFFF` | Lazy pod parked at epoch `e` with `table 196` `pod-wake0` (fallback `blackhole`), `POD-MESH-WAKE`, and BGP unicast wake routes armed |
| `1` | `8` | `CLAIM_GRANT` | `pod_v6` (bundle root) | `granted_slot` | `e & 0xFFFF` | Root anchor vote persisted in `anchor-votes.json` before advertise; withdrawn immediately on revoke under Option 3b |
| `1` | `9` | `WAKING` | `pod_v6` | `owner_slot` | `e & 0xFFFF` | Lazy pod waking from `OWNED_PAUSED` at epoch `e`; wake routes remain active until `READY` (make-before-break) |
| `1` | `10` | `RELEASED` | `pod_v6` (bundle root) | `owner_slot` | `e & 0xFFFF` | Explicit voluntary release emitted **after** stop and wake-VIP teardown (all members stopped for `BindsTo`); enables **0 ms** handover to `e + 1` |
| `1` | `11` | `SPLIT_VOID` | `pod_v6` (bundle root) | `0` | `e & 0xFFFF` | Anchor-originated **strict 3-way-only** split witness emitted when all 3 root anchors voted for 3 distinct slots in epoch `e` (0 ms advance) |

*(Existing RFC 8092 Large Community namespaces `4294967295:133:{1,2,3}` for valley-free spillover and `4294967295:196:10` for lazy wake VIPs are unchanged.)*

## Upgrading from v0.3.9 to v0.4.0

1. **Rolling restart requirement**: v0.4.0 changes the SAFI 133 wire layout (`dstp[15:1]` + `pktlen` epoch packing, new codes `9..11`), disables GR on mesh peer groups (`graceful-restart-disable`), and omits `(2, 133)` from `mesh-local` GR capabilities. Upgrade `pod-mesh-ctl` across all nodes together during a maintenance window, then run `mesh-bootstrap` / restart `pod-bgp.service` and `mesh-bmp.service` on each host so all peers agree on the v0.4.0 wire format and timers.
2. **Timer defaults changed**: `POD_MESH_LEASE_MS` decreased from `12000` to `4000`, `POD_MESH_TAKEOVER_HOLD_MS` decreased from `24000` to `18000` (2-level) and `32000` to `26000` (3-level spillover), and `VOLUNTARY_HANDOVER_HOLD_MS` (`1000 ms`) was removed (replaced by 0 ms causal `RELEASED(e)`). Remove any obsolete overrides that violate `check_fencing_inequality`, and check `pod-runtime mesh-status` for `(OK)`.
3. **New durable directory**: ensure `/var/lib/systemd-pod-mesh` (or your `POD_MESH_PERSIST_DIR`) resides on persistent storage, not tmpfs. If an anchor loses `/var/lib/systemd-pod-mesh/anchor-votes.json`, do not let it vote immediately: wait for 2 surviving anchors to synchronize `e_max` (or wait longer than `POD_MESH_TAKEOVER_HOLD_MS`) before casting a vote.
4. **Planned `pod-bgp` restarts**: under the default Option 3b (`POD_MESH_GRANT_PIN_GRACE_MS=0`), run `pod-runtime mesh-notify drain-node local` before restarting `pod-bgp.service` so owned pods hand over cleanly via `RELEASED(e)` at 0 ms. Alternatively, set `POD_MESH_GRANT_PIN_GRACE_MS` (Option 3a, e.g. `6000`–`8000`) to ride out brief `pod-bgp` restarts without failover.

For formal verification details and exhaustive TLC model-checking results for this protocol, see [tla/v04/README.md](../tla/v04/README.md). Return to [docs/clustering.md](clustering.md) or [README.md](../README.md).
