# Clustering protocol and reference

Technical specification for `pod-mesh-ctl`: topology scaling, BGP routing domains, BMP control loop, configuration variables, generated units, and SAFI 133 wire states. For setup and day-2 commands, see [docs/clustering.md](clustering.md).

## Flat `POD_MESH_NODES` and triad spillover

Making every host a quorum anchor couples quorum to workload maintenance and drives quadratic BGP session growth ($\frac{N(N-1)}{2}$). Instead of manual role assignment, every host carries the same ordered `POD_MESH_NODES` list, and `pod-mesh-ctl` maps consecutive 3-slot triads ($T_g = \text{nodes}[3g : 3g+3]$) into a bounded tree of up to three levels with fan-out `K = POD_MESH_FANOUT_TRIADS` (default `32`):

- Level 0 (`T_0 = nodes[0..2]`, role `anchor`): fixed root triad providing strict majority quorum (`2 of 3`).
- Level 1 (`T_1 .. T_K`, up to `3K` hosts): direct spokes peering upward to `T_0` in 2-level hub-and-spoke mode up to `3(1 + K)` hosts (`99` by default). Above that threshold, Level 1 triads act as `relay` nodes for Level 2 children.
- Level 2 (`T_{K+1} .. T_{K+K^2}`, role `spoke`): spillover leaf hosts peering upward to their Level 1 parent triad `T_{(g-1)//K}` (hard cap `3(1 + K + K^2)` slots).
- Slot-stable removals: replacing a decommissioned host with `-`, `none`, or `null` preserves all later slot indices during rolling reloads.

```mermaid
flowchart TB
    Net[Network]

    subgraph Mesh[Mesh Topology from POD_MESH_NODES]
        direction TB
        subgraph L0["Level 0: Root Anchor Triad T0 (nodes[0..2], 2-of-3 Quorum)"]
            direction LR
            A1[Anchor 0] <-.-> A2[Anchor 1] <-.-> A3[Anchor 2]
        end

        subgraph L1["Level 1: Spokes / Relays (T1..TK, up to 3K hosts)"]
            direction LR
            W1["T1 (nodes[3..5])"]
            W2["T2 (nodes[6..8])"]
        end

        subgraph L2["Level 2: Automatic Spillover (> 3 + 3K hosts)"]
            direction LR
            S1["Child Triads of T1"]
            S2["Child Triads of T2"]
        end

        L0 -.->|"2-level: mesh-spokes / 3-level: mesh-down"| L1
        L1 -.->|"3-level spillover only: mesh-down"| L2
    end

    Net --- Mesh
```

### BGP distribution across tiers

`pod-mesh-ctl compose-frr` selects outbound policy from cluster size:

- 2-level mode (`len(nodes) <= 3 * (1 + K)`): uses `AS_PATH` filters. Spokes and anchors advertise locally originated records (`^$`) on `mesh-hubs`; anchors relay local and 1-hop records (`^([0-9]+)?$`) downward on `mesh-spokes` with no hub-to-hub bounce.
- 3-level spillover mode (`len(nodes) > 3 * (1 + K)`): switches to peer groups `mesh-lateral`, `mesh-up`, and `mesh-down` with RFC 8092 large-community valley-free route-maps (`lc-mesh-any` stripped on ingress; `from-down` tagged `4294967295:133:1`, `from-lateral` `4294967295:133:2`, `from-up` `4294967295:133:3`). Local and `from-down` routes propagate uphill and laterally; `from-lateral` and `from-up` routes propagate downhill (`mesh-down` only). Default timers and TTL scale to `intent_ms = 3000`, `takeover_hold_ms = 32000`, and `ebgp_multihop = 8` unless overridden.

## Routing domains: unicast forwarding (SAFI 1) versus FlowSpec state (SAFI 133)

Each host `bgpd` process (`pod-bgp.service`) keeps packet forwarding (SAFI 1) and scheduler state replication (SAFI 133) in separate address families so scheduler records never enter the Linux kernel routing table.

| Property | Unicast domain (AFI 1/2, SAFI 1) | FlowSpec state domain (AFI 2, SAFI 133) |
| --- | --- | --- |
| Primary role | Route live network traffic to host loopbacks and pod VIPs | Replicate host capacity, pod eligibility, and ownership claims across cluster nodes |
| BGP neighbours | Top-of-rack switches over VLAN subinterfaces | Cluster peers (`mesh-hubs`/`mesh-spokes` or `mesh-lateral`/`mesh-up`/`mesh-down`) plus the local `pod-mesh-ctl` speaker on `[fd00::2]:1791` |
| Linux kernel FIB impact | Installed by `zebra` for packet forwarding | Held in `bgpd` memory; never installed into the kernel forwarding table or nftables |
| Role during failure | Withdraws a dead host's `/128` loopback when its physical link drops | Solver cross-checks SAFI 133 records against SAFI 1 and discards claims from unreachable hosts |

```mermaid
flowchart TB
    subgraph Fabric["Physical Switch Fabric (SAFI 1 Unicast Only)"]
        ToR["Spine / Leaf Switches"]
    end

    subgraph HostBGP["Host pod-bgp.service (FRR bgpd in Host Netns)"]
        SAFI1["SAFI 1: IPv6 Unicast RIB<br/>(Host /128 loopbacks)"]
        SAFI133["SAFI 133: IPv6 FlowSpec RIB<br/>(In-memory cluster state table)"]
    end

    subgraph PeerHosts["Remote Cluster Hosts"]
        Peers["Peer bgpd Daemons<br/>(2-level hubs/spokes or 3-level tree)"]
    end

    subgraph HostMesh["Host pod-mesh-ctl and systemd"]
        Speaker["1. mesh-node@.service<br/>(iBGP speaker on [fd00::2]:1791)"]
        Reconciler["3. mesh-bmp.service<br/>(BMP 127.0.0.1:1790 + BmpRibCache + Solver)"]
        Targets["4. systemd Targets<br/>(mesh-quorum / mesh-elect@ / mesh-ready@)"]
        Health["5. mesh-health@.service<br/>(Stage 2 app and inner BGP probe)"]
    end

    subgraph MobilePod["Mobile Pod pod-mesh-redis.service (Private VLAN Netns)"]
        InnerBGP["Inner Stage 2 bgpd + Apps<br/>(Announces pod VIPs on SAFI 1)"]
    end

    ToR <-->|"Physical VLAN links<br/>(SAFI 1 host loopbacks)"| SAFI1
    Speaker -->|"Injects local capacity (svc=0)<br/>and pod states (svc=1)"| SAFI133
    SAFI133 <-->|"2. Multihop eBGP over loopbacks<br/>(replicates SAFI 133 NLRIs)"| Peers
    SAFI133 -->|"BMP mirror + stats<br/>(incremental updates)"| Reconciler
    SAFI1 -.->|"BMP unicast monitor +<br/>direct bgpd.vty baseline"| Reconciler
    Reconciler ==>|"Starts or stops"| Targets
    Targets ==>|"Upholds="| MobilePod
    MobilePod -->|"Checks Stage 2 readiness"| Health
    Health -->|"Emits announce (state=6)<br/>and ready (state=2)"| Speaker
    InnerBGP -->|"Dedicated pod VLAN<br/>(SAFI 1 service VIPs)"| ToR
```

## Five-stage SAFI 133 control loop

`pod-mesh-ctl` encodes scheduler facts into 6-field IPv6 FlowSpec rules (`Destination Prefix`, `Source Prefix`, `IP Protocol`, `Destination Port`, `Source Port`, and `Packet Length`):

1. Local state injection (`[fd00::2]:1791`): `bgpd` connects to `mesh-node.socket` (`pod-mesh-ctl speak`). The speaker computes free memory and CPU (after static `pod-*.service` reserves) and scans `/usr/local/lib/systemd/system/pod-mesh-*.service`. It advertises host capacity (`svc=0`) and one rule per installed mobile pod (`svc=1, state=1` for `ELIGIBLE`, or `state=4` for `VETOED` when masked or failed).
2. Inter-host BGP replication: host `bgpd` propagates SAFI 133 rules over multihop eBGP sessions bound to host `/128` loopbacks using the 2-level or 3-level policy above.
3. Incremental BMP RIB cache and SAFI 1 cross-checking (`127.0.0.1:1790`): FRR streams `bmp mirror`, `bmp monitor ipv6 unicast post-policy`, and `bmp stats interval 3000` heartbeats to `mesh-bmp.service`. `mesh-bmp.service` decodes BGP `UPDATE` PDUs into an in-memory `BmpRibCache` with `350 ms` burst coalescing. Baseline snapshots and `30 s` anti-entropy resyncs query `/run/pods/pod-bgp/vol/run/bgpd.vty` over `AF_UNIX` (falling back to `systemd-run ... vtysh` if absent). Rules whose originating host `/128` loopback is absent from SAFI 1 unicast are discarded.
4. Deterministic solver and `systemd` activation: the solver verifies anchor quorum (`mesh-quorum.target`), deducts owned bundles (`state=6`), and scores remaining headroom for unowned bundles. The winning host advertises a pre-start claim (`state=5`) for `1.5 s` (`3 s` in 3-level spillover) to break concurrent races, then starts `mesh-elect@<pod>.target`, which activates `<pod>.service` via `Upholds=`.
5. Dataplane convergence and feedback: `ExecStartPost` notifies the speaker to advertise active ownership (`state=6`, `OWNED_RUNNING`). Concurrently, `mesh-health@<pod>.service` runs configured Stage 2, BGP, command, or OCI `user.pod.healthcheck` probes. Passing probes advertise `state=2` (`READY`), activating `mesh-ready@<pod>.target` across all hosts in quorum.

## Configuration reference

### Host settings on `pod-bgp.service`

| Environment variable | Default | Description |
| --- | --- | --- |
| `POD_MESH_SELF_V6` | required | Local host IPv6 loopback address |
| `POD_MESH_NODES` | required | Identical ordered slot-stable list of cluster IPv6 loopbacks (`-`/`none`/`null` for tombstoned slots); slots `0..2` form root anchor triad `T_0` |
| `POD_MESH_FANOUT_TRIADS` | `32` | Child triads per parent triad (`3(1 + K)` 2-level threshold; `3(1 + K + K^2)` 3-level cap) |
| `POD_MESH_EBGP_MULTIHOP` | `4` (2-level) / `8` (3-level spillover) | eBGP multihop TTL on inter-host mesh peer groups |
| `POD_MESH_LOCAL_ASN` | auto-mirrored from FRR `OPEN` | Local speaker ASN (defaults to 4-byte iBGP matching host `bgpd`) |
| `POD_MESH_LOCAL_SPEAKER_V6` | `fd00::2` | Loopback address for the local SAFI 133 speaker socket |
| `POD_MESH_LOCAL_SPEAKER_PORT` | `1791` | TCP port for the local SAFI 133 speaker socket |
| `POD_MESH_BMP_LISTEN` | `127.0.0.1:1790` | Local address and port for the FRR BMP event stream |
| `POD_MESH_BGP_POD` | `pod-bgp` | Name of the host BGP container unit |
| `POD_MESH_BGP_APP` | `bgpd` | Stage 2 app identifier inside the host BGP pod running FRR `bgpd` |
| `POD_MESH_FRR_BASE_DIR` | `conf` volume `source`/`src` in unit, else `/etc/frr` | Directory containing the base underlay `frr.conf` |
| `POD_MESH_FRR_CONF_VOL` | `conf` | Volume name inspected to locate the base FRR configuration directory |
| `POD_MESH_FRR_CONF_TARGET` | `/vol/conf` | Container mount target intercepted by `pod-runtime` for composed `frr.conf` |
| `POD_MESH_FRR_RUN_VOL` | `run` | Volume subdirectory under `/run/pods/<pod>/vol/` holding `bgpd.vty` |
| `POD_MESH_SELF_ANNOUNCE_UNICAST` | `false` | Advertise `POD_MESH_SELF_V6/128` over `ipv6 unicast` across mesh peers with RFC 8212 prefix-lists and route-maps (`true`/`1`/`yes`/`on`) |
| `POD_MESH_UNDERLAY_CHECK` | `unicast` | Underlay reachability check for received FlowSpec rules (`unicast` requires originator `/128` in IPv6 unicast RIB; `none` disables the check) |
| `POD_MESH_RESERVE_MEM_MB` | derived from static `pod-*.service` | Override static memory reserve in MiB |
| `POD_MESH_RESERVE_CPU_PCT` | derived from static `pod-*.service` | Override static CPU reserve in percent |
| `POD_MESH_PRE_WITHDRAW_HOOK` | empty | Global fallback executable run as `<hook> "<unit>" --on-stop` before claim withdrawal |
| `POD_MESH_BGP_KEEPALIVE_SEC` | `2` | Keepalive interval in seconds on inter-host mesh BGP sessions |
| `POD_MESH_BGP_HOLD_SEC` | `6` | Hold time in seconds on inter-host mesh BGP sessions |
| `POD_MESH_GR_RESTART_SEC` | `15` | BGP Graceful Restart time in seconds |
| `POD_MESH_GR_STALEPATH_SEC` | `20` | BGP Graceful Restart stale-path retention time in seconds |
| `POD_MESH_LEASE_MS` | `12000` | Monotonic quorum lease duration in milliseconds before self-fencing |
| `POD_MESH_FENCE_STOP_MS` | `5000` | Maximum teardown budget in milliseconds before `SIGKILL` during self-fencing |
| `POD_MESH_INTENT_MS` | `1500` (2-level) / `3000` (3-level spillover) | Two-phase pre-start claim window in milliseconds for tie-breaking |
| `POD_MESH_TAKEOVER_HOLD_MS` | `26000` (2-level) / `32000` (3-level spillover) | Peer wait duration in milliseconds after an ungraceful owner disappearance |
| `POD_MESH_HEALTH_INTERVAL_MS` | `5000` | Default interval in milliseconds between Stage 2 health probes |
| `POD_MESH_HEALTH_STARTUP_GRACE_MS` | `45000` | Default startup grace window in milliseconds before health probe eviction |
| `POD_MESH_HEALTH_FAIL_THRESHOLD` | `3` | Consecutive failed health probes after readiness before eviction |

### Mobile pod settings on `pod-mesh-<name>.service`

| Directive or environment variable | Default | Description |
| --- | --- | --- |
| `Environment=POD_MESH_V6=<ipv6>` | required | Unique IPv6 `/128` identifier for the pod in SAFI 133 FlowSpec records |
| `MemoryMax=` | `256M` | Host-level memory budget deducted by the placement solver |
| `CPUQuota=` | `50%` | Host-level CPU budget deducted by the placement solver |
| `CPUWeight=` | `100` | Placement priority (higher-weight bundles are placed first) |
| `BindsTo=pod-mesh-<other>.service` | none | Co-locate this pod on the same host as `<other>` as an atomic bundle |
| `Conflicts=pod-mesh-<other>.service` | none | Prevent placing this pod on the same host as `<other>` |
| `Environment=POD_MESH_HEALTH_APPS=<csv>` | empty | Stage 2 units verified via `systemctl -M <pod> is-active --quiet` |
| `Environment=POD_MESH_HEALTH_BGP_AFI=ipv4\|ipv6` | empty | Verify inner `bgpd` has at least one `Established` peer in this address family |
| `Environment=POD_MESH_HEALTH_BGP_PEERS=<csv>` | all peers | Restrict the inner BGP health check to specific peer interfaces or addresses |
| `Environment=POD_MESH_HEALTH_BGP_APP=<app>` | `bgpd` | Stage 2 app identifier passed to `pod-exec` for the inner BGP health check |
| `Environment=POD_MESH_HEALTH_CMD=<cmd>` | empty | Custom shell health check run on the host; when unset, `pod-mesh-ctl` falls back to `user.pod.healthcheck` on the Stage 2 image (with its `Interval`, `StartPeriod`, `Retries`, and `Timeout` as fallback defaults) |
| `Environment=POD_MESH_PRE_WITHDRAW_HOOK=<path>` | global default | Per-pod hook run as `<path> "<unit>" --on-stop` before withdrawing ownership |

## Generated runtime units and SAFI 133 states

`pod-runtime mesh-bootstrap` writes these transient units under `/run/systemd/system/`:

| Generated unit | Role |
| --- | --- |
| `mesh-quorum.target` | Active while majority anchor quorum holds (`2 * live_anchors > total_anchors`) and during the `12 s` quorum lease |
| `mesh-elect@<pod>.target` | Active on the single winning host for `<pod>`; starts and upholds `<pod>.service` |
| `mesh-ready@<pod>.target` | Active on all hosts in quorum while `<pod>` passes its health probes |
| `mesh-health@<pod>.service` | Runs `pod-runtime mesh-health <pod>` while `<pod>.service` is active |
| `mesh-stepdown@<pod>.service` | Triggered via `OnFailure=` to evict `<pod>` if it hits `StartLimitBurst` |
| `pod-mesh-.service.d/10-mesh.conf` | Drop-in binding every `pod-mesh-*.service` unit to `mesh-elect@%N.target` and lifecycle hooks |
| `mesh-bmp.socket` and `mesh-bmp.service` | Persistent BMP consumer on `127.0.0.1:1790` driving the placement solver |
| `mesh-node.socket` and `mesh-node@.service` | Local SAFI 133 BGP speaker on `[fd00::2]:1791` |

Each state transition is encoded as an IPv6 FlowSpec rule (`dst = pod_v6`, `src = host_v6`):

| `svc` | `state` | Name | Meaning |
| --- | --- | --- | --- |
| `0` | `2` | `HOST_CAPACITY READY` | Host is active and advertising allocatable memory (`16 MiB` blocks) and CPU (`%`) |
| `0` | `3` | `HOST_CAPACITY STOPPED` | Host is drained (`drain-node`); retains quorum visibility while shedding mobile pods |
| `1` | `1` | `ELIGIBLE` | Pod unit is installed, unmasked, and non-failed on this host |
| `1` | `2` | `READY` | Pod is running on this host and passing its health probes |
| `1` | `3` | `STOPPED` | Administrative cluster-wide stop (`stop-cluster`) |
| `1` | `4` | `VETOED` | Host has evicted, masked, or failed this pod (`0 ms` handover) |
| `1` | `5` | `CLAIM_INTENT` | Pre-start claim barrier (`1.5 s` in 2-level; `3 s` in 3-level spillover) for concurrent election races |
| `1` | `6` | `OWNED_RUNNING` | Active pod ownership lock; ungraceful loss triggers peer hold-down (`26 s` in 2-level; `32 s` in 3-level spillover) |

Return to [docs/clustering.md](clustering.md) or [README.md](../README.md).
