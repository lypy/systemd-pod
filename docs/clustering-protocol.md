# Clustering protocol and reference

Technical reference for `systemd-pod` clustering (`pod-mesh-ctl`): how clusters scale, how traffic routing and cluster state stay separated, how placement, failover, and fencing work, plus the complete configuration, generated units, and SAFI 133 wire-format tables. For setup guides and day-2 commands, see [docs/clustering.md](clustering.md).

## How the cluster scales

Instead of building a full mesh of BGP sessions between every host or giving every host quorum authority, every host carries the same ordered `POD_MESH_NODES` list. `pod-mesh-ctl` groups entries into consecutive 3-slot triads (`T_0`, `T_1`, …) arranged in a tree of up to three tiers, with fan-out `K = POD_MESH_FANOUT_TRIADS` (default `32`):

- **Level 0 (`T_0`, slots `0..2`, role `anchor`)**: the fixed root triad providing strict 2-of-3 quorum authority. Because only these three hosts vote, quorum overhead stays constant regardless of cluster size.
- **Level 1 (`T_1 .. T_K`, up to `3K` hosts)**: peer upwards to `T_0`. Up to `3(1 + K)` hosts (`99` by default), the cluster runs in 2-level hub-and-spoke mode and Level 1 hosts act as `spoke` nodes. Above that threshold, Level 1 hosts automatically act as `relay` nodes for Level 2 children.
- **Level 2 (`T_{K+1} .. T_{K+K^2}`, role `spoke`)**: automatic spillover leaves peering upwards to their assigned Level 1 parent triad, scaling up to `3(1 + K + K^2)` slots (`3,171` hosts by default).
- **Slot-stable removals**: replace a permanently removed host with `-` (or `none`, `null`, `tombstone`) in `POD_MESH_NODES` so later hosts keep their slot indices and parent triads during rolling reloads.

```mermaid
flowchart TB
    subgraph L0["Level 0: Root Anchor Triad T0 (slots 0..2, 2-of-3 quorum)"]
        direction LR
        A0["Anchor 0"] <-->|"mesh-lateral"| A1["Anchor 1"] <-->|"mesh-lateral"| A2["Anchor 2"]
    end

    subgraph L1["Level 1: Spokes or Relays (T1..TK, up to 96 hosts by default)"]
        direction LR
        T1["T1 (slots 3..5)"]
        T2["T2 (slots 6..8)"]
    end

    subgraph L2["Level 2: Spillover Leaves (up to 3,171 total hosts by default)"]
        direction LR
        C1["Child triads of T1"]
        C2["Child triads of T2"]
    end

    L0 -.->|"mesh-down / mesh-up"| L1
    L1 -.->|"mesh-down / mesh-up"| L2
```

### BGP peer groups and Graceful Restart

- **Uniform peer groups**: every cluster uses the same three BGP peer groups: `mesh-lateral` (between `T_0` anchors), `mesh-up` (child to parent triad), and `mesh-down` (parent to child triad). Valley-free route filtering advertises only local and downward routes on `mesh-up` and `mesh-lateral`, while advertising the full cluster state on `mesh-down`, preventing routing loops across tiers.
- **Automatic tier scaling**: in 2-level mode (up to `99` hosts by default), `POD_MESH_EBGP_MULTIHOP` defaults to `4` and `POD_MESH_TAKEOVER_HOLD_MS` defaults to `18000` (`18 s`). In 3-level spillover mode, they automatically widen to `8` and `26000` (`26 s`) to cover the extra relay hop.
- **Why Graceful Restart is disabled on mesh sessions**: BGP Graceful Restart keeps stale routes alive while a peer restarts. For cluster state (SAFI 133), stale records could keep an isolated owner's lease alive after another host has taken over, risking split-brain. `pod-mesh-ctl` disables Graceful Restart on all inter-host mesh peer groups (`mesh-lateral`, `mesh-up`, `mesh-down`) and omits SAFI 133 from Graceful Restart on the local speaker session, while leaving Graceful Restart enabled for unicast traffic sessions to top-of-rack switches.

## Traffic routing versus cluster state

Each host's `pod-bgp.service` (`bgpd`) keeps live packet forwarding (SAFI 1 unicast) separate from scheduler state replication (SAFI 133 IPv6 FlowSpec). Cluster records stay in `bgpd` memory and never enter the Linux kernel routing table.

| Property | Unicast forwarding (AFI 1/2, SAFI 1) | Cluster state (AFI 2, SAFI 133) |
| --- | --- | --- |
| Purpose | Route live traffic to host loopbacks and pod VIPs | Replicate host capacity, pod eligibility, epochs, and anchor votes |
| BGP neighbours | Top-of-rack switches plus local `mesh-local` speaker (`[fd00::2]:1791`) for sleeping-pod wake VIPs | Cluster peers (`mesh-lateral`, `mesh-up`, `mesh-down`, Graceful Restart disabled) plus local `mesh-local` speaker |
| Kernel routing table | Installed by `zebra` for packet forwarding | Kept in `bgpd` memory; never installed in the kernel FIB or nftables |
| Behaviour on host failure | Withdraws a dead host's `/128` loopback when its link drops | Reconciler cross-checks peer records against SAFI 1 (when `POD_MESH_UNDERLAY_CHECK=unicast`) and discards unreachable hosts |

```mermaid
flowchart TB
    ToR["Top-of-Rack Switches (SAFI 1)"]

    subgraph HostBGP["Host pod-bgp.service (FRR bgpd)"]
        SAFI1["SAFI 1: Unicast RIB (host loopbacks, wake VIPs)"]
        SAFI133["SAFI 133: IPv6 FlowSpec RIB (in-memory cluster state)"]
    end

    Peers["Peer Cluster Hosts (SAFI 133, GR disabled)"]

    subgraph HostMesh["Host Mesh Services"]
        Speaker["mesh-node@.service (local BGP speaker)"]
        Reconciler["mesh-bmp.service (BMP, inotify, wake reconciler)"]
        Targets["systemd targets (mesh-quorum, mesh-elect@, mesh-ready@)"]
        Health["mesh-health@.service (readiness probes)"]
    end

    Pod["Mobile Pod (pod-mesh-*.service)"]

    ToR <-->|"Physical links (SAFI 1)"| SAFI1
    Speaker -->|"Capacity and pod state"| SAFI133
    SAFI133 <-->|"Multihop eBGP"| Peers
    SAFI1 -.->|"Underlay reachability"| Reconciler
    SAFI133 -.->|"BMP events"| Reconciler
    Reconciler ==>|"Start / stop"| Targets
    Targets ==>|"Activates"| Pod
    Pod -->|"Health probes"| Health
    Health -->|"READY"| Speaker
    Pod -->|"Pod VIPs (SAFI 1)"| ToR
```

## How placement, failover, and fencing work

### Normal placement and anchor voting

- Each host's local speaker (`mesh-node@.service`) advertises allocatable memory and CPU — subtracting static `pod-*.service` reserves plus a `1024 MiB` / `50%` OS floor — together with each installed `pod-mesh-*.service` unit (`ELIGIBLE`, or `VETOED` when masked or failed).
- `mesh-bmp.service` reconciles whenever BGP updates (via BMP), local unit changes, or sleeping-pod wake packets arrive, plus a periodic timer (`1 s` at the default `4 s` lease; `10 s` without quorum). When `POD_MESH_UNDERLAY_CHECK=unicast` (default), records from hosts whose `/128` loopback is absent from unicast BGP are ignored.
- Every host runs the same deterministic placement solver against its local BGP routing table. The winning candidate proposes a fresh monotonic epoch (`max_epoch_seen + 1`) with `CLAIM_INTENT`.
- Root anchors in `T_0` vote with `CLAIM_GRANT`. Once 2 of 3 anchors grant the same candidate and epoch, that host starts `mesh-elect@<pod>.target` (`OWNED_RUNNING`), or parks in `OWNED_PAUSED` if configured with `POD_MESH_STARTUP=sleep`. Single-host and two-host pods run normally whenever a 2-of-3 anchor quorum is live.
- Once Stage 2 probes pass (`mesh-health@<pod>.service`), the owner advertises `READY`, activating `mesh-ready@<pod>.target` across all hosts in quorum. Sleeping pods waking on traffic advertise `WAKING` and keep their wake routes active until `READY` (make-before-break).

### Planned handover (0 ms)

- During `mesh-evict`, `drain-node`, or `stop-cluster`, the owner stops the pod container (and all co-located `BindsTo` members), tears down any wake routes, and then advertises `RELEASED` for the current epoch.
- Because the container is guaranteed stopped before `RELEASED` is sent, anchors allow the next epoch (`e + 1`) immediately with **0 ms** wait.
- By default, `mesh-evict` automatically unmasks the pod and clears `VETOED` once another live host reaches `READY` at a newer epoch (or `OWNED_PAUSED` for an evicted sleeping pod).

### Host crashes, partitions, and self-fencing

- **Grant-backed owner lease**: an owner keeps running a pod only while it continues to see 2-of-3 live `CLAIM_GRANT` votes for itself. If it loses grant majority (for example during a network partition), it starts its per-pod lease timer (`POD_MESH_LEASE_MS`, default `4000 ms`) and forcefully stops that pod within `POD_MESH_FENCE_STOP_MS` (default `5000 ms`) when the lease expires. Host-level `mesh-quorum.target` stays up if general anchor quorum still holds.
- **Withdrawal-anchored takeover hold-down**: when an owner vanishes without advertising `RELEASED`, anchors withdraw its `CLAIM_GRANT` and wait `POD_MESH_TAKEOVER_HOLD_MS` before voting for a new owner in epoch `e + 1`.
- **Safety timing budget**: single-runner safety requires the takeover hold-down to outlast worst-case BGP failure detection, reconciler lag, owner lease expiry, and container teardown (with a margin for clock skew `±POD_MESH_CLOCK_SKEW_PPM`, default `±500 ppm`):

  ```text
  (BGP hold + relay transit + reconcile lag) + owner lease + fence stop < takeover hold
  ```

  - **Default 2-level cluster (up to `99` hosts)**: `6 s` BGP hold + `0 s` relay transit + `1 s` reconcile lag + `4 s` lease + `5 s` fence stop = **`16 s`** (`16,012.5 ms` with `±500 ppm` skew), safely below the default `POD_MESH_TAKEOVER_HOLD_MS` of **`18 s`** (`18000 ms`).
  - **Default 3-level cluster (`100+` hosts)**: `6 s` BGP hold + `6 s` relay transit + `1 s` reconcile lag + `4 s` lease + `5 s` fence stop = **`22 s`** (`22,015.5 ms` with `±500 ppm` skew), safely below the default `POD_MESH_TAKEOVER_HOLD_MS` of **`26 s`** (`26000 ms`).
  - If custom overrides violate this budget, `pod-mesh-ctl` logs a warning to stderr and sets `fencing_safe: false` in `mesh-config` and `mesh-status`, while still honouring the configured values.
- **Restarting `pod-bgp.service` (`POD_MESH_GRANT_PIN_GRACE_MS`)**:
  - **Default (`0`)**: anchors revoke an owner's grant immediately when its BGP session drops and start the takeover hold-down. Drain the host first (`drain-node`) for a 0 ms planned handover.
  - **Configured grace (`> 0`, for example `6000`–`8000` ms)**: anchors hold the existing grant briefly across a transient `pod-bgp.service` restart before revoking it. Because the full takeover hold-down starts only *after* revocation, single-runner safety is preserved.

### Anchor reboots

- Root anchors are stateless and keep runtime state only in volatile memory under `/run/systemd-pod-mesh/`.
- After a host reboot, an anchor enforces a one-time cooldown equal to `POD_MESH_TAKEOVER_HOLD_MS` (`18 s` in 2-level / `26 s` in 3-level) and waits for BGP End-of-RIB (`EOR`) synchronisation from a peer anchor (with a bounded fallback deadline) before casting any vote. Any pre-reboot owner that relied on that anchor's grant will already have fenced before voting resumes.
- Once cooldown and `EOR` synchronisation finish, the anchor automatically rejoins grants for healthy pods already backed by the other two anchors, restoring full 3-of-3 redundancy.
- Restarting `mesh-bmp.service` alone within the same boot preserves volatile state under `/run/systemd-pod-mesh/` and skips the cooldown without disrupting running pods.

### Split-vote recovery

- **3-way split**: if all 3 root anchors vote for 3 distinct candidates in the same epoch, anchors emit `SPLIT_VOID` and advance immediately (**0 ms**) to `e + 1`.
- **2-way split with an offline anchor**: if only 2 anchors voted for distinct candidates while the third anchor is offline or unreachable, anchors withdraw their grants and wait one full `POD_MESH_TAKEOVER_HOLD_MS` before advancing to `e + 1` (unless all conflicting candidates advertise `RELEASED`).

## Configuration reference

### Host settings on `pod-bgp.service`

| Environment variable | Default | Description |
| --- | --- | --- |
| `POD_MESH_SELF_V6` | required | Local host IPv6 loopback address |
| `POD_MESH_NODES` | required | Identical ordered list of cluster IPv6 loopbacks (`-`, `none`, `null`, or `tombstone` for removed slots); slots `0..2` form root anchor triad `T_0` |
| `POD_MESH_FANOUT_TRIADS` | `32` | Child triads per parent triad (`3(1 + K)` two-level limit; `3(1 + K + K^2)` three-level limit) |
| `POD_MESH_EBGP_MULTIHOP` | `4` (2-level) / `8` (3-level) | eBGP multihop TTL on inter-host mesh peer groups |
| `POD_MESH_LOCAL_ASN` | auto-mirrored from host `bgpd` | Local speaker ASN (defaults to the host `bgpd` ASN as 4-byte iBGP) |
| `POD_MESH_LOCAL_SPEAKER_V6` | `fd00::2` | Loopback address for the local SAFI 133 BGP speaker socket |
| `POD_MESH_LOCAL_SPEAKER_PORT` | `1791` | TCP port for the local SAFI 133 BGP speaker socket |
| `POD_MESH_BMP_LISTEN` | `127.0.0.1:1790` | Local address and port for the FRR BMP event stream |
| `POD_MESH_HEALTH_BGP_BMP_LISTEN` | empty | Optional local BMP listen address and port (for example `127.0.0.1:1792`) for event-driven inner BGP health probing |
| `POD_MESH_BGP_POD` | `pod-bgp` | Name of the host BGP container unit |
| `POD_MESH_BGP_APP` | `bgpd` | Stage 2 app name inside the host BGP pod running FRR `bgpd` |
| `POD_MESH_FRR_BASE_DIR` | `conf` volume `source`/`src` in unit, else `/etc/frr` | Directory containing the base underlay `frr.conf` |
| `POD_MESH_FRR_CONF_VOL` | `conf` | Volume name inspected to locate the base FRR configuration directory |
| `POD_MESH_FRR_CONF_TARGET` | `/vol/conf` | Container mount target intercepted by `pod-runtime` for the generated `frr.conf` |
| `POD_MESH_FRR_RUN_VOL` | `run` | Volume subdirectory under `/run/pods/<pod>/vol/` holding `bgpd.vty` |
| `POD_MESH_SELF_ANNOUNCE_UNICAST` | `false` | Advertise `POD_MESH_SELF_V6/128` over IPv6 unicast across mesh peers (`true`/`1`/`yes`/`on`) |
| `POD_MESH_UNDERLAY_CHECK` | `unicast` | Require a peer's `/128` loopback in the IPv6 unicast RIB before accepting its FlowSpec rules (`none` disables the check) |
| `POD_MESH_RESERVE_MEM_MB` | derived from static `pod-*.service` | Override the static host memory reserve in MiB |
| `POD_MESH_RESERVE_CPU_PCT` | derived from static `pod-*.service` | Override the static host CPU reserve in `%` |
| `POD_MESH_PRE_WITHDRAW_HOOK` | empty | Global fallback executable run as `<hook> "<unit>" --on-stop` before withdrawing pod ownership |
| `POD_MESH_BGP_KEEPALIVE_SEC` | `2` | Keepalive interval in seconds on inter-host mesh BGP sessions |
| `POD_MESH_BGP_HOLD_SEC` | `6` | Hold time in seconds on inter-host mesh BGP sessions |
| `POD_MESH_GR_RESTART_SEC` | `15` | Global BGP Graceful Restart time in seconds (applies to switch/non-mesh unicast sessions only) |
| `POD_MESH_GR_STALEPATH_SEC` | `20` | Global BGP Graceful Restart stale-path retention time in seconds (non-mesh unicast only) |
| `POD_MESH_LEASE_MS` | `4000` | Owner and quorum lease duration in milliseconds before self-fencing |
| `POD_MESH_FENCE_STOP_MS` | `5000` | Maximum teardown budget in milliseconds before `SIGKILL` during self-fencing |
| `POD_MESH_INTENT_MS` | `0` | Pre-start claim window in milliseconds (`0` uses anchor-grant voting; values `> 0` switch to timer-based intent mode) |
| `POD_MESH_ANCHOR_GRANTS` | `true` when `POD_MESH_INTENT_MS <= 0` | Enable 2-of-3 anchor voting (`CLAIM_GRANT`, `RELEASED`, `SPLIT_VOID`) |
| `POD_MESH_TAKEOVER_HOLD_MS` | `18000` (2-level) / `26000` (3-level) | Wait duration in milliseconds after revoking a missing owner's grant before advancing to `e + 1`, and the one-time per-boot anchor cooldown |
| `POD_MESH_GRANT_PIN_GRACE_MS` | `0` | Grace window in milliseconds to hold an owner's grant across a brief `pod-bgp` restart before revoking it (`0` revokes immediately; for example `6000`–`8000` rides out restarts) |
| `POD_MESH_RECONCILE_LAG_MS` | `1000` | Worst-case reconciler scheduling lag budget in milliseconds used in the fencing safety check |
| `POD_MESH_CLOCK_SKEW_PPM` | `500` | Assumed monotonic clock skew (`±ppm`) used in the fencing safety check |
| `POD_MESH_HEALTH_INTERVAL_MS` | `5000` | Default interval in milliseconds between Stage 2 health probes |
| `POD_MESH_HEALTH_STARTUP_GRACE_MS` | `45000` | Default startup grace window in milliseconds before a failing probe triggers eviction |
| `POD_MESH_HEALTH_FAIL_THRESHOLD` | `3` | Default consecutive failed health probes after readiness before eviction |

### Mobile pod settings on `pod-mesh-<name>.service`

| Directive or environment variable | Default | Description |
| --- | --- | --- |
| `Environment=POD_MESH_V6=<ipv6>` | required | Unique IPv6 `/128` identifier for the pod in SAFI 133 FlowSpec records |
| `MemoryMax=` | `256M` | Host-level memory budget deducted by the placement solver (falls back to `MemoryHigh=` if unset) |
| `CPUQuota=` | `50%` | Host-level CPU budget deducted by the placement solver |
| `CPUWeight=` | `100` | Placement priority (higher-weight bundles are placed first) |
| `BindsTo=pod-mesh-<other>.service` | none | Co-locate this pod on the same host as `<other>` as one atomic bundle (`RELEASED` is emitted only once all members stop) |
| `Conflicts=pod-mesh-<other>.service` | none | Prevent placing this pod on the same host as `<other>` |
| `Environment=POD_MESH_HEALTH_APPS=<csv>` | empty | Stage 2 units verified with `systemctl -M <pod> is-active --quiet` |
| `Environment=POD_MESH_HEALTH_BGP_AFI=ipv4\|ipv6` | empty | Verify inner `bgpd` has at least one `Established` peer in this address family |
| `Environment=POD_MESH_HEALTH_BGP_PEERS=<csv>` | all peers | Restrict the inner BGP health check to specific peer interfaces or addresses |
| `Environment=POD_MESH_HEALTH_BGP_APP=<app>` | `bgpd` | Stage 2 app name passed to `pod-exec` for the inner BGP health check |
| `Environment=POD_MESH_HEALTH_CMD=<cmd>` | empty | Custom shell health check run on the host; when unset, falls back to `user.pod.healthcheck` on the Stage 2 image |
| `Environment=POD_MESH_HEALTH_INTERVAL_MS=<ms>` | OCI `Interval`, else host default (`5000`) | Per-pod override for the interval between health probes |
| `Environment=POD_MESH_HEALTH_STARTUP_GRACE_MS=<ms>` | OCI `StartPeriod`, else host default (`45000`) | Per-pod override for the startup grace window before eviction |
| `Environment=POD_MESH_HEALTH_FAIL_THRESHOLD=<n>` | OCI `Retries`, else host default (`3`) | Per-pod override for consecutive probe failures before eviction |
| `Environment=POD_MESH_STARTUP=active\|sleep` | `active` | Startup mode (`sleep`, `paused`, or `on-demand` claims ownership in `OWNED_PAUSED` until woken by traffic) |
| `Environment=POD_MESH_WAKE_VIPS=<csv>` | `<POD_MESH_V6>/128` when `POD_MESH_STARTUP=sleep`, else empty | Comma- or space-separated VIP CIDRs routed into `table 196` (`pod-wake0`, fallback `blackhole`), matched by `POD-MESH-WAKE` `NFLOG` triggers, and advertised over BGP unicast (`4294967295:196:10`, next-hops `fd00::196` / `192.0.2.196`) while paused or waking |
| `Environment=POD_MESH_WAKE_PORTS=<csv>` | empty | Optional comma- or space-separated `<proto>/<port>`, `<proto>:<port>`, or `<port>` filter list (`tcp`/`udp`, default `tcp`) narrowing wake triggers |
| `Environment=POD_MESH_PRE_WITHDRAW_HOOK=<path>` | global default | Per-pod hook run as `<path> "<unit>" --on-stop` before withdrawing ownership |

## Generated systemd units

`pod-runtime mesh-bootstrap` generates ephemeral runtime units under `/run/systemd/system/`, configures the local speaker route and mesh/wake firewall rules, and starts the mesh sockets and reconciler.

| Generated unit | Role |
| --- | --- |
| `mesh-quorum.target` | Active while majority anchor quorum holds and during the quorum lease window |
| `mesh-elect@<pod>.target` | Active on the winning host for `<pod>`; binds to `mesh-quorum.target` and pulls in `<pod>.service` |
| `mesh-ready@<pod>.target` | Active across all hosts in quorum while `<pod>` passes its health probes |
| `mesh-health@<pod>.service` | Runs readiness and liveness probes for `<pod>` while it is active |
| `mesh-stepdown@<pod>.service` | Automatically evicts `<pod>` (`mesh-evict`) if the unit hits its failure restart limit |
| `pod-mesh-.service.d/10-mesh.conf` | Shared drop-in binding every `pod-mesh-*.service` unit to `mesh-elect@%N.target`, wiring health and failure stepdown, and notifying the mesh on start and stop |
| `mesh-bmp.socket` and `mesh-bmp.service` | Persistent BMP event consumer (`127.0.0.1:1790`), unit/state watcher, and `NFLOG` wake listener |
| `mesh-node.socket` and `mesh-node@.service` | Local BGP speaker (`[fd00::2]:1791`) advertising SAFI 133 cluster state (no GR) and sleeping-pod unicast wake VIPs (with GR) |

## Wire format (SAFI 133)

`pod-mesh-ctl` encodes cluster records as 6-component RFC 8956 IPv6 FlowSpec NLRIs (`54` bytes total: 1-byte length `0x35` plus a 53-byte body). Each pod record packs a **31-bit monotonic epoch** (`0..2,147,483,647`) and a **16-bit slot index** (`0..65,535`; cluster slots `0..3,170`).

```text
+------+-----+------+----------+-----+------+----------+-----+------+-----+-----+------+-----+-----+------+-----+------+------+-----+
| Len  | T=1 | 0x80 | 00 + dst | T=2 | 0x80 | 00 + src | T=3 | 0x81 | u8  | T=5 | 0x91 | u16 | T=6 | 0x91 | u16 | T=10 | 0x91 | u16 |
| 1 B  | 1 B | 1 B  | 1+16 B   | 1 B | 1 B  | 1+16 B   | 1 B | 1 B  | 1 B | 1 B | 1 B  | 2 B | 1 B | 1 B  | 2 B | 1 B  | 1 B  | 2 B |
+------+-----+------+----------+-----+------+----------+-----+------+-----+-----+------+-----+-----+------+-----+------+------+-----+
  0x35                                                  <---- proto -----> <----- dstp -----> <----- srcp -----> <---- pktlen ----->
                                                             (state)         (svc + ep_hi)       (slot / mem)       (ep_lo / cpu)
```

Field bit layout:

```text
HOST_CAPACITY (svc=0): dstp = 0 (bit 0 = 0),              srcp = alloc_mem_16m, pktlen = alloc_cpu_pct
POD_RECORD    (svc=1): dstp = ((epoch >> 16) << 1) | 1,   srcp = slot,          pktlen = epoch & 0xFFFF
```

Packing `epoch` directly into the NLRI ensures that newer epochs are distinct BGP prefixes and cannot be suppressed behind older epochs during best-path selection across relays. Alongside the NLRI, BGP sessions use RFC 8092 Large Communities `4294967295:133:{1,2,3}` (`from-down`, `from-lateral`, `from-up`) for valley-free tier propagation and `4294967295:196:10` to tag sleeping-pod wake VIPs.

### `PodWireState` codes (`proto`, FlowSpec Type 3, `1..11`)

| `svc` (`dstp & 1`) | `state` (`proto`) | Name | `dst` | `srcp` | `pktlen` | Meaning |
| --- | --- | --- | --- | --- | --- | --- |
| `0` | `2` | `HOST_CAPACITY READY` | `host_v6` | `alloc_mem_16m` | `alloc_cpu_pct` | Host is active and advertising allocatable memory (`16 MiB` blocks) and CPU (`%`) |
| `0` | `3` | `HOST_CAPACITY STOPPED` | `host_v6` | `0` | `0` | Host is drained (`drain-node`); retains quorum visibility while shedding mobile pods |
| `1` | `1` | `ELIGIBLE` | `pod_v6` | `0` | `0` | Pod unit is installed, unmasked, and non-failed on `src` |
| `1` | `2` | `READY` | `pod_v6` | `owner_slot` | `e & 0xFFFF` | Pod is running and passing health probes at epoch `e` |
| `1` | `3` | `STOPPED` | `pod_v6` | `0` | `0` | Administrative cluster-wide stop (`stop-cluster`) |
| `1` | `4` | `VETOED` | `pod_v6` | `owner_slot` (or `0`) | `e & 0xFFFF` (or `0`) | Host has evicted (at epoch `e`), masked, or failed this pod (`0` when masked or failed without an eviction epoch) |
| `1` | `5` | `CLAIM_INTENT` | `pod_v6` | `owner_slot` | `e & 0xFFFF` | Candidate requesting election at fresh monotonic epoch `e = max_epoch_seen + 1` |
| `1` | `6` | `OWNED_RUNNING` | `pod_v6` | `owner_slot` | `e & 0xFFFF` | Active pod ownership lock at epoch `e` (backed by 2-of-3 `CLAIM_GRANT` votes) |
| `1` | `7` | `OWNED_PAUSED` | `pod_v6` | `owner_slot` | `e & 0xFFFF` | Sleeping pod parked at epoch `e` with wake routes and `POD-MESH-WAKE` triggers armed |
| `1` | `8` | `CLAIM_GRANT` | `pod_v6` (bundle root) | `granted_slot` | `e & 0xFFFF` | Ephemeral root anchor vote for `granted_slot` at epoch `e` |
| `1` | `9` | `WAKING` | `pod_v6` | `owner_slot` | `e & 0xFFFF` | Sleeping pod waking from `OWNED_PAUSED` at epoch `e`; wake routes remain active until `READY` |
| `1` | `10` | `RELEASED` | `pod_v6` (bundle root) | `owner_slot` | `e & 0xFFFF` | Voluntary release emitted after container and wake-route teardown (all members stopped for `BindsTo`); enables **0 ms** handover to `e + 1` |
| `1` | `11` | `SPLIT_VOID` | `pod_v6` (bundle root) | `0` | `e & 0xFFFF` | Anchor-originated split witness emitted when all 3 root anchors voted for 3 distinct slots in epoch `e` (**0 ms** advance to `e + 1`) |

Return to [docs/clustering.md](clustering.md) or [README.md](../README.md).
