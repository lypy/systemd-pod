# Clustering protocol and reference

Technical reference for `systemd-pod` clustering (`pod-mesh-ctl`): cluster topology and core route reflection, dual-RIB separation between traffic forwarding and cluster metadata, deterministic placement, silent settle and fencing rules, configuration variables, generated units, and SAFI 133 wire format. For setup guides and day-2 commands, see [docs/clustering.md](clustering.md).

## Cluster topology and route reflection

Every host listed in `POD_MESH_NODES` has the same equal-peer role, with no special quorum nodes and no persistent cluster state on disk. Cluster quorum holds whenever a strict majority of configured hosts are mutually visible (`2 × live > total`).

`pod-mesh-ctl` supports two BGP peering layouts:

- **Core switch route reflection (`POD_MESH_ROUTE_REFLECTORS`, recommended)**: every compute host connects over dual-homed links to a redundant pair of core switch route reflectors (for example `cr-00` and `cr-01` running `lypy-switchd` with FRR `bgpd`) using the `mesh-rr` peer group (`POD_MESH_RR_REMOTE_AS`, default `external`). The core switches act strictly as in-memory route reflectors for SAFI 1 unicast and SAFI 133 IPv6 FlowSpec, installing zero FlowSpec rules in switch ASIC or TCAM tables and carrying zero application awareness. Reflecting cluster state through the redundant core pair guarantees symmetric membership visibility and structurally prevents non-transitive lateral host splits.
- **Direct peer sessions (`mesh-peers`)**: when `POD_MESH_ROUTE_REFLECTORS` is omitted (or when `POD_MESH_PEERS` is explicitly configured), hosts peer directly with each other over `mesh-peers` (`remote-as external`).

```mermaid
flowchart TB
    subgraph Core["Core Switch Route Reflectors (for example cr-00 and cr-01)"]
        direction LR
        CR0["cr-00 FRR bgpd (SAFI 1 + SAFI 133 RR, GR disabled)"]
        CR1["cr-01 FRR bgpd (SAFI 1 + SAFI 133 RR, GR disabled)"]
    end

    subgraph Hosts["Dual-Homed Compute Hosts (Flat Equal-Peer Membership)"]
        direction LR
        H1["Host 1 (pod-bgp + mesh-bmp)"]
        H2["Host 2 (pod-bgp + mesh-bmp)"]
        H3["Host 3 (pod-bgp + mesh-bmp)"]
    end

    H1 <-->|"mesh-rr: SAFI 1 + SAFI 133"| CR0
    H1 <-->|"mesh-rr: SAFI 1 + SAFI 133"| CR1
    H2 <-->|"mesh-rr: SAFI 1 + SAFI 133"| CR0
    H2 <-->|"mesh-rr: SAFI 1 + SAFI 133"| CR1
    H3 <-->|"mesh-rr: SAFI 1 + SAFI 133"| CR0
    H3 <-->|"mesh-rr: SAFI 1 + SAFI 133"| CR1
```

### Why BGP Graceful Restart is disabled on cluster sessions

BGP Graceful Restart keeps stale routes alive while a peer restarts. For cluster metadata (SAFI 133), stale records would mask a crashed or isolated host and delay failover detection. `pod-mesh-ctl` sets `graceful-restart-disable` on both `mesh-rr` and `mesh-peers` and omits SAFI 133 from Graceful Restart capabilities on the local speaker session (`mesh-local`), while leaving Graceful Restart enabled for unicast traffic sessions to top-of-rack switches.

## Traffic routing versus cluster state

Each host's `pod-bgp.service` (`bgpd`) separates packet forwarding (SAFI 1 unicast) from factual cluster metadata (SAFI 133 IPv6 FlowSpec). Cluster metadata stays in `bgpd` memory and never enters the Linux kernel FIB, nftables, or switch ASIC tables.

| Property | Unicast forwarding (AFI 1/2, SAFI 1) | Cluster metadata (AFI 2, SAFI 133) |
| --- | --- | --- |
| Purpose | Route live traffic to host `/128` loopbacks, container live VIPs (`REAL_VIP`), and sleeping-pod wake VIPs (`WAKE_VIP`) | Replicate factual host capacity, drain status, pod eligibility, ownership sub-states, vetoes, and cluster stops |
| BGP neighbours | Top-of-rack switches / core route reflectors plus local `mesh-local` speaker (`[fd00::2]:1791`) for wake VIPs | Core route reflectors (`mesh-rr`) or cluster peers (`mesh-peers`) with Graceful Restart disabled, plus local `mesh-local` speaker |
| Kernel / ASIC routing table | Installed by `zebra` for packet forwarding | Kept in `bgpd` memory only; never installed in the Linux kernel FIB or switch ASIC |
| Behaviour on host failure | Withdraws a dead host's `/128` loopback on session drop; untagged container `REAL_VIP` persists while a container's inner `bgpd` stays connected | Reconciler cross-checks peer records against SAFI 1 (when `POD_MESH_UNDERLAY_CHECK=unicast`) and discards unreachable hosts |

```mermaid
flowchart TB
    Core["Core Switches / Route Reflectors (SAFI 1 + SAFI 133)"]

    subgraph HostBGP["Host pod-bgp.service (FRR bgpd)"]
        SAFI1["SAFI 1: Unicast RIB (host loopbacks, REAL_VIP, WAKE_VIP)"]
        SAFI133["SAFI 133: IPv6 FlowSpec RIB (in-memory factual metadata)"]
    end

    subgraph HostMesh["Host Mesh Services"]
        Speaker["mesh-node@.service (local BGP speaker)"]
        Reconciler["mesh-bmp.service (BMP, inotify, wake reconciler, WatchdogSec)"]
        Watchdog["mesh-fence-watchdog (ExecStopPost unclean-exit fence)"]
        Targets["systemd targets (mesh-quorum, mesh-elect@, mesh-ready@)"]
        Health["mesh-health@.service (readiness probes)"]
    end

    Pod["Mobile Pod (pod-mesh-*.service)"]

    Core <-->|"SAFI 1 + SAFI 133 (GR disabled on mesh)"| HostBGP
    Speaker -->|"Factual capacity and pod state"| SAFI133
    Speaker -->|"WAKE_VIP (4294967295:196:10, LP 10)"| SAFI1
    SAFI1 -.->|"Underlay liveness + REAL_VIP interlock"| Reconciler
    SAFI133 -.->|"BMP events"| Reconciler
    Reconciler -.->|"Unclean / watchdog exit"| Watchdog
    Reconciler ==>|"Start / stop"| Targets
    Targets ==>|"Activates"| Pod
    Pod -->|"Health probes"| Health
    Health -->|"READY"| Speaker
    Pod -->|"Untagged REAL_VIP (LP 100)"| Core
```

### Dual-RIB SAFI 1 VIP interlock

`mesh-bmp.service` queries SAFI 1 unicast routes for each configured pod's `POD_MESH_V6` and `POD_MESH_WAKE_VIPS` alongside SAFI 133 state:

- **`REAL_VIP` always blocks failover**: a running container's inner `bgpd` originates its untagged live VIP (`LOCAL_PREF 100`) independently of `mesh-bmp.service`. Any valid SAFI 1 path without Large Community `4294967295:196:10` proves a container is live on the fabric (`real-vip-held` in `mesh-status`) and unconditionally blocks non-owning hosts from settling or promoting that pod, protecting running containers across a `mesh-bmp.service` crash or restart.
- **`WAKE_VIP` never blocks failover**: host-originated wake routes carry Large Community `4294967295:196:10` (`LOCAL_PREF 10`) and represent no running container. The interlock explicitly ignores routes tagged with `4294967295:196:10` so a stale wake route can never deadlock failover.

## Deterministic placement, silent settle, failover, and fencing

### Facts-only publishing and pure local placement

- Each host's local speaker (`mesh-node@.service`) publishes only local facts: allocatable memory and CPU (`HOST_CAPACITY READY`, subtracting unmasked static `pod-*.service` reserves plus a `1024 MiB` / `50%` OS floor, or `HOST_CAPACITY STOPPED` when drained), together with every installed `pod-mesh-*.service` unit's factual state (`ELIGIBLE`, `VETOED`, `STOPPED`, `OWNED_PAUSED`, `WAKING`, `OWNED_RUNNING`, or `READY`).
- `mesh-bmp.service` reconciles on BMP updates, local unit/state changes, and `NFLOG` wake packets, plus a bounded wakeup timer. When `POD_MESH_UNDERLAY_CHECK=unicast` (default), records from hosts whose `/128` loopback is absent from SAFI 1 unicast BGP are ignored.
- Every host runs the same deterministic three-pass local solver:
  1. **Pass 1 (No pre-emption and orthogonal ownership)**: treats all four owned sub-states (`OWNED_PAUSED`, `WAKING`, `OWNED_RUNNING`, and `READY`) identically as owned. Every live owner keeps its bundle and deducts its memory, CPU, and `Conflicts=` exclusions first, so dynamic host joins and static-pod capacity changes never pre-empt running or sleeping pods. If an extreme network stall ever produces dual ownership, a deterministic tie-break safety valve keeps the `READY` owner (or lowest IPv6 address) and yields/fences the loser.
  2. **Pass 2 (Sequential priority-ordered placement)**: folds unowned bundles purely locally in strict `(-weight, bundle_id)` order. For each bundle, the solver excludes drained hosts, `VETOED` hosts, hosts missing any member unit, hosts forbidden by `Conflicts=` (against both Pass 1 owners and earlier Pass 2 planned winners), and hosts lacking RAM or CPU headroom. Among remaining hosts, the deterministic comparator picks the host with the highest fractional free headroom (`rem_mem / max_mem + rem_cpu / max_cpu`, evaluated in exact integer cross-multiplication), breaking ties by remaining RAM, remaining CPU, and lowest IPv6 address, and immediately deducts that winner's capacity and anti-affinity before placing the next bundle.
  3. **Pass 3 (`systemd` target reconciliation)**: synchronises `mesh-quorum.target`, `mesh-elect@<pod>.target`, and `mesh-ready@<pod>.target`.

### Pure local silent settle (`SETTLE_MS > 2 × PROP_DELAY`)

Hosts send no BGP claim traffic while preparing to take over an unowned pod:

- Whenever Pass 2 continuously selects the local host — with majority quorum active, not drained or vetoed, no takeover hold-down active, and no remote `REAL_VIP` present — the host advances a strictly in-memory silent settle timer (`POD_MESH_SETTLE_MS`, default `2000 ms`).
- The instant any observed RIB fact, quorum state, drain flag, veto, or hold-down changes so local placement no longer selects the local host, the settle timer resets immediately to `0` with zero BGP announcements or withdrawals.
- Only after `POD_MESH_SETTLE_MS` elapses continuously does the host promote directly to `OWNED_RUNNING` (active pods, starting `mesh-elect@<pod>.target`) or `OWNED_PAUSED` (sleeping pods, installing `table 196` and `WAKE_VIP`).
- Single-owner safety across cold boot, late undrain, and dynamic host joins requires:

```text
POD_MESH_SETTLE_MS > 2 * POD_MESH_PROP_DELAY_MS
```

With the defaults (`POD_MESH_SETTLE_MS = 2000 ms`, `POD_MESH_PROP_DELAY_MS = 500 ms`), `2000 ms > 1000 ms` gives comfortable margin on core route-reflector fabrics.

### Socket-activated make-before-break lifecycle

Socket-activated (`POD_MESH_STARTUP=sleep`) pods keep ownership pinned across wake and clean idle-exit transitions with zero re-election and zero `POD_MESH_SETTLE_MS` wait:

```mermaid
stateDiagram-v2
    [*] --> OWNED_PAUSED: Silent SETTLE_MS elapsed (+table 196, +WAKE_VIP LP 10)
    OWNED_PAUSED --> WAKING: NFLOG wake packet (keep table 196 and WAKE_VIP)
    WAKING --> OWNED_RUNNING: Container started (keep table 196 and WAKE_VIP)
    OWNED_RUNNING --> READY: Advertise REAL_VIP LP 100 and READY first, then drop WAKE_VIP and table 196
    READY --> OWNED_PAUSED: Clean idle exit: arm table 196 and WAKE_VIP first, then stop container and drop REAL_VIP
```

- **Wake-to-ready**: the container starts and advertises untagged `REAL_VIP` (`LOCAL_PREF 100`) while `WAKE_VIP` and `table 196` stay active; only after health probes pass and `READY` is published does the host withdraw `WAKE_VIP` and flush `table 196`.
- **Clean idle exit**: on clean exit (`SERVICE_RESULT=success`), the host re-arms `table 196` and `WAKE_VIP` first, then stops `mesh-elect@<pod>.target` and withdraws `REAL_VIP`, returning directly to `OWNED_PAUSED`. If `mesh-bmp.service` restarts after a crash mid-idle-exit, it automatically flushes any stale wake markers and routes for already-`READY` running units.
- **Clean cancellation from all sub-states**: `drain-node`, `mesh-evict`, and self-fencing cancel mid-`WAKING` startup immediately, stop containers, flush `table 196`, and withdraw `WAKE_VIP` and `OWNED_*` cleanly from `OWNED_PAUSED`, `WAKING`, `OWNED_RUNNING`, and `READY`.

### Planned handover and eviction (`voluntary` versus `health` vetoes)

- During `mesh-evict`, `drain-node`, or `stop-cluster`, the owner flushes any wake routes, stops the pod container (and all co-located `BindsTo` members), and withdraws `OWNED_*` while remaining live in BGP. Because the former owner is still live, surviving peers skip `POD_MESH_TAKEOVER_HOLD_MS` (`0 ms` hold) and promote the next host after `POD_MESH_SETTLE_MS`.
- On SAFI 133, an evicted, masked, or failed host publishes plain `VETOED`. Locally, `/run/systemd-pod-mesh/veto_kind/<unit>` records how the veto clears:
  - `voluntary` (`mesh-evict`, default): auto-unevicts as soon as a live peer advertises any `OWNED` sub-state (`OWNED_PAUSED`, `WAKING`, `OWNED_RUNNING`, or `READY`), allowing sleeping pods to move without waking them.
  - `health` (`mesh-evict --reason health`, invoked by `mesh-stepdown@` and `mesh-health@`): auto-unevicts **only** once a live peer advertises `READY`, preventing broken pods from ping-ponging across hosts.
  - `sticky` (`mesh-evict --sticky`): never auto-unevicts; requires `mesh-unevict`.

### Host failures, partitions, `WatchdogSec` fencing, and timing budget

- **Majority quorum lease and parallel `WatchdogSec` fencing**:
  - When a host loses strict majority quorum (`2 × live <= total`), `mesh-bmp.service` immediately clears all silent settle timers, starts its quorum lease (`POD_MESH_LEASE_MS`, default `6000 ms`), and stops sending `WATCHDOG=1` notifications while it owns any local pods or wake routes.
  - When the lease expires, `mesh-bmp.service` stops `mesh-quorum.target`, fences all local mobile pods within `POD_MESH_FENCE_STOP_MS` (default `5000 ms`, escalating to `SIGKILL`), withdraws `WAKE_VIP` and `OWNED_*`, and flushes `table 196`.
  - If `mesh-bmp.service` hangs or crashes abnormally (`SERVICE_RESULT` in `watchdog`, `timeout`, `signal`, `core-dump`, or `oom-kill`), `systemd` kills it on `WatchdogSec` (`POD_MESH_WATCHDOG_MS`, default `6000 ms`) and runs `ExecStopPost=/usr/lib/systemd/pod-runtime mesh-fence-watchdog`, executing the same full container and wake-route fence within `POD_MESH_FENCE_STOP_MS`. Because quorum loss gates watchdog petting, even a partition followed by a reconciler hang completes within `max(LEASE_MS, WATCHDOG_MS) + FENCE_STOP_MS`.
  - A clean planned `systemctl restart mesh-bmp.service` (`SERVICE_RESULT=success`) exits `mesh-fence-watchdog` hitlessly, keeping running containers online while their `REAL_VIP` protects them.
- **Uniform takeover hold-down (`POD_MESH_TAKEOVER_HOLD_MS`)**:
  - Surviving hosts arm `POD_MESH_TAKEOVER_HOLD_MS` (default `24000 ms`) whenever:
    1. An observed owner disappears ungracefully — including when its last observed state was `OWNED_PAUSED` (because a sleeping owner may have received a wake packet right before partitioning); or
    2. While a pod is unowned, an eligible non-vetoed live peer disappears ungracefully (covering the brief propagation window in which a peer could have completed silent settle and promoted just before partitioning).
- **Safety timing inequalities**: single-runner safety requires both inequalities to hold under monotonic clock skew `±POD_MESH_CLOCK_SKEW_PPM` (default `±500 ppm`, with base `D = 1,000,000`, `d_min = D - skew`, `d_max = D + skew`):

  ```text
  1. (BGP_HOLD + PROP_DELAY + RECONCILE_LAG) * d_min * d_max
       + (max(LEASE_MS, WATCHDOG_MS) + FENCE_STOP_MS) * D * d_max
       < TAKEOVER_HOLD_MS * D * d_min

  2. SETTLE_MS > 2 * PROP_DELAY_MS
  ```

  - **Default calculation**: `6000 ms` BGP hold + `500 ms` propagation (`POD_MESH_PROP_DELAY_MS`) + `1000 ms` reconcile lag (`POD_MESH_RECONCILE_LAG_MS`) + `max(6000 ms lease, 6000 ms watchdog)` + `5000 ms` fence stop = **`18,500 ms`** (`18,514.8 ms` adjusted for `±500 ppm` clock skew), safely below the default `POD_MESH_TAKEOVER_HOLD_MS` of **`24,000 ms`** (`24 s`); and `POD_MESH_SETTLE_MS = 2000 ms > 2 × 500 ms = 1000 ms`.
  - If custom overrides violate either inequality, `pod-mesh-ctl` logs a warning to stderr and sets `fencing_safe: false` (and `settle_safe: false` if the settle check fails) in `mesh-config` and `mesh-status`, while still honouring the configured values.

## Configuration reference

### Host settings on `pod-bgp.service`

| Environment variable | Default | Description |
| --- | --- | --- |
| `POD_MESH_SELF_V6` | required | Local host IPv6 loopback address |
| `POD_MESH_NODES` | required | List of cluster host IPv6 loopbacks defining flat cluster membership and majority quorum (`2 × live > total`) |
| `POD_MESH_ROUTE_REFLECTORS` | empty | Optional IPv6 addresses of core switch route reflectors (alias `POD_MESH_CORE_RR`); configures `mesh-rr` peering and omits lateral host-to-host sessions unless `POD_MESH_PEERS` is also set |
| `POD_MESH_RR_REMOTE_AS` | `external` | BGP `remote-as` value for `mesh-rr` route-reflector sessions (`external`, `internal`, or numeric ASN) |
| `POD_MESH_PEERS` | derived from `POD_MESH_NODES` when no route reflectors are set | Optional explicit list of lateral cluster BGP peer IPv6 addresses (`mesh-peers`, `remote-as external`) |
| `POD_MESH_EBGP_MULTIHOP` | `4` | eBGP multihop TTL on `mesh-peers` and external `mesh-rr` peer groups |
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
| `POD_MESH_BGP_KEEPALIVE_SEC` | `2` | Keepalive interval in seconds on cluster mesh BGP sessions |
| `POD_MESH_BGP_HOLD_SEC` | `6` | Hold time in seconds on cluster mesh BGP sessions |
| `POD_MESH_GR_RESTART_SEC` | `15` | Global BGP Graceful Restart time in seconds (applies to switch/non-mesh unicast sessions only) |
| `POD_MESH_GR_STALEPATH_SEC` | `20` | Global BGP Graceful Restart stale-path retention time in seconds (non-mesh unicast only) |
| `POD_MESH_SETTLE_MS` | `2000` | Purely local silent settle window in milliseconds before promoting an unowned pod (must satisfy `SETTLE_MS > 2 × PROP_DELAY_MS`) |
| `POD_MESH_PROP_DELAY_MS` | `500` | Bounded worst-case BGP propagation delay in milliseconds used in both the settle and fencing inequalities |
| `POD_MESH_LEASE_MS` | `6000` | Majority-quorum lease duration in milliseconds before self-fencing local mobile pods |
| `POD_MESH_WATCHDOG_MS` | `6000` | `systemd` `WatchdogSec` timeout in milliseconds for `mesh-bmp.service` (rounded up to whole seconds in the generated unit) |
| `POD_MESH_FENCE_STOP_MS` | `5000` | Maximum teardown budget in milliseconds before `SIGKILL` during local fencing |
| `POD_MESH_TAKEOVER_HOLD_MS` | `24000` | Uniform hold-down duration in milliseconds after an ungraceful owner or eligible-peer disappearance before peers may settle and promote |
| `POD_MESH_RECONCILE_LAG_MS` | `1000` | Worst-case reconciler scheduling lag budget in milliseconds used in the fencing safety check |
| `POD_MESH_CLOCK_SKEW_PPM` | `500` | Assumed monotonic clock skew (`±ppm`) used in the fencing safety check |
| `POD_MESH_HEALTH_INTERVAL_MS` | `5000` | Default interval in milliseconds between Stage 2 health probes |
| `POD_MESH_HEALTH_STARTUP_GRACE_MS` | `45000` | Default startup grace window in milliseconds before a failing probe triggers health eviction |
| `POD_MESH_HEALTH_FAIL_THRESHOLD` | `3` | Default consecutive failed health probes after readiness before health eviction |

### Mobile pod settings on `pod-mesh-<name>.service`

| Directive or environment variable | Default | Description |
| --- | --- | --- |
| `Environment=POD_MESH_V6=<ipv6>` | required | Unique IPv6 `/128` identifier for the pod in SAFI 133 FlowSpec records and SAFI 1 VIP interlock checks |
| `MemoryMax=` | `256M` | Host-level memory budget deducted by the placement solver (falls back to `MemoryHigh=` if unset) |
| `CPUQuota=` | `50%` | Host-level CPU budget deducted by the placement solver |
| `CPUWeight=` | `100` | Placement priority (higher-weight bundles are placed first) |
| `BindsTo=pod-mesh-<other>.service` | none | Co-locate this pod on the same host as `<other>` as one atomic bundle |
| `Conflicts=pod-mesh-<other>.service` | none | Prevent placing this pod on the same host as `<other>` |
| `Environment=POD_MESH_HEALTH_APPS=<csv>` | empty | Stage 2 units verified with `systemctl -M <pod> is-active --quiet` |
| `Environment=POD_MESH_HEALTH_BGP_AFI=ipv4\|ipv6` | empty | Verify inner `bgpd` has at least one `Established` peer in this address family |
| `Environment=POD_MESH_HEALTH_BGP_PEERS=<csv>` | all peers | Restrict the inner BGP health check to specific peer interfaces or addresses |
| `Environment=POD_MESH_HEALTH_BGP_APP=<app>` | `bgpd` | Stage 2 app name passed to `pod-exec` for the inner BGP health check |
| `Environment=POD_MESH_HEALTH_CMD=<cmd>` | empty | Custom shell health check run on the host; when unset, falls back to `user.pod.healthcheck` on the Stage 2 image |
| `Environment=POD_MESH_HEALTH_INTERVAL_MS=<ms>` | OCI `Interval`, else host default (`5000`) | Per-pod override for the interval between health probes |
| `Environment=POD_MESH_HEALTH_STARTUP_GRACE_MS=<ms>` | OCI `StartPeriod`, else host default (`45000`) | Per-pod override for the startup grace window before health eviction |
| `Environment=POD_MESH_HEALTH_FAIL_THRESHOLD=<n>` | OCI `Retries`, else host default (`3`) | Per-pod override for consecutive probe failures before health eviction |
| `Environment=POD_MESH_STARTUP=active\|sleep` | `active` | Startup mode (`sleep`, `paused`, or `on-demand` parks ownership in `OWNED_PAUSED` until woken by traffic) |
| `Environment=POD_MESH_WAKE_VIPS=<csv>` | `<POD_MESH_V6>/128` when `POD_MESH_STARTUP=sleep`, else empty | Comma- or space-separated VIP CIDRs routed into `table 196` (`pod-wake0`, fallback `blackhole`), matched by `POD-MESH-WAKE` `NFLOG` triggers, and advertised over BGP unicast (`4294967295:196:10`, `LOCAL_PREF 10`, next-hops `fd00::196` / `192.0.2.196`) while paused or waking |
| `Environment=POD_MESH_WAKE_PORTS=<csv>` | empty | Optional comma- or space-separated `<proto>/<port>`, `<proto>:<port>`, or `<port>` filter list (`tcp`/`udp`, default `tcp`) narrowing wake triggers |
| `Environment=POD_MESH_PRE_WITHDRAW_HOOK=<path>` | global default | Per-pod hook run as `<path> "<unit>" --on-stop` before withdrawing ownership |

## Generated systemd units and runtime state

`pod-runtime mesh-bootstrap` generates ephemeral runtime units under `/run/systemd/system/`, initialises volatile state directories under `/run/systemd-pod-mesh/` (`stopped`, `vetoed`, `veto_kind`, `ready`, `paused`, `waking`), configures the local speaker route and mesh/wake firewall rules, and starts the mesh sockets and reconciler.

| Generated unit | Role |
| --- | --- |
| `mesh-quorum.target` | Active while strict majority quorum holds and during the quorum lease window |
| `mesh-elect@<pod>.target` | Active on the owning host for `<pod>`; binds to `mesh-quorum.target` and pulls in `<pod>.service` |
| `mesh-ready@<pod>.target` | Active across all hosts in quorum while `<pod>` passes its health probes |
| `mesh-health@<pod>.service` | Runs readiness and liveness probes for `<pod>` while it is active |
| `mesh-stepdown@<pod>.service` | Automatically runs `pod-runtime mesh-evict --reason health %i` if `<pod>` hits its failure restart limit |
| `pod-mesh-.service.d/10-mesh.conf` | Shared drop-in binding every `pod-mesh-*.service` unit to `mesh-elect@%N.target`, wiring health and failure stepdown, and notifying the mesh on start and stop |
| `mesh-bmp.socket` and `mesh-bmp.service` | Persistent `Type=notify` BMP event consumer (`127.0.0.1:1790`), unit/state watcher, and `NFLOG` wake listener with `WatchdogSec` (`6s` default) and `ExecStopPost=/usr/lib/systemd/pod-runtime mesh-fence-watchdog` |
| `mesh-node.socket` and `mesh-node@.service` | Local BGP speaker (`[fd00::2]:1791`) advertising SAFI 133 factual cluster metadata (no GR) and sleeping-pod unicast wake VIPs (with GR) |

## Wire format (SAFI 133)

`pod-mesh-ctl` encodes factual cluster records as 6-component RFC 8956 IPv6 FlowSpec NLRIs (`54` bytes total: 1-byte length `0x35` plus a 53-byte body):

```text
+------+-----+------+----------+-----+------+----------+-----+------+-----+-----+------+-----+-----+------+-----+------+------+-----+
| Len  | T=1 | 0x80 | 00 + dst | T=2 | 0x80 | 00 + src | T=3 | 0x81 | u8  | T=5 | 0x91 | u16 | T=6 | 0x91 | u16 | T=10 | 0x91 | u16 |
| 1 B  | 1 B | 1 B  | 1+16 B   | 1 B | 1 B  | 1+16 B   | 1 B | 1 B  | 1 B | 1 B | 1 B  | 2 B | 1 B | 1 B  | 2 B | 1 B  | 1 B  | 2 B |
+------+-----+------+----------+-----+------+----------+-----+------+-----+-----+------+-----+-----+------+-----+------+------+-----+
  0x35                                                  <---- proto -----> <----- dstp -----> <----- srcp -----> <---- pktlen ----->
                                                             (state)             (svc)          (mem_16m / 0)      (cpu_pct / 0)
```

Field layout:

```text
HOST_CAPACITY (svc=0): dstp = 0, srcp = alloc_mem_16m, pktlen = alloc_cpu_pct
POD_RECORD    (svc=1): dstp = 1, srcp = 0,             pktlen = 0
```

Alongside SAFI 133 FlowSpec records, host-originated SAFI 1 sleeping-pod wake routes carry RFC 8092 Large Community `4294967295:196:10` and `LOCAL_PREF 10`.

### `PodWireState` codes (`proto`, FlowSpec Type 3)

| `svc` (`dstp`) | `state` (`proto`) | Name | `dst` | `srcp` | `pktlen` | Meaning |
| --- | --- | --- | --- | --- | --- | --- |
| `0` | `2` | `HOST_CAPACITY READY` | `host_v6` | `alloc_mem_16m` | `alloc_cpu_pct` | Host is live, undrained, and advertising allocatable memory (`16 MiB` blocks) and CPU (`%`) |
| `0` | `3` | `HOST_CAPACITY STOPPED` | `host_v6` | `0` | `0` | Host is drained (`drain-node`); retains quorum visibility while shedding mobile pods |
| `1` | `1` | `ELIGIBLE` | `pod_v6` | `0` | `0` | Pod unit is installed, unmasked, and non-failed on `src` |
| `1` | `2` | `READY` | `pod_v6` | `0` | `0` | Pod is running and passing health probes on `src` |
| `1` | `3` | `STOPPED` | `pod_v6` | `0` | `0` | Administrative cluster-wide stop (`stop-cluster`) |
| `1` | `4` | `VETOED` | `pod_v6` | `0` | `0` | Host has evicted, masked, or failed this pod locally (`veto_kind` tracked locally under `/run/systemd-pod-mesh/veto_kind/`) |
| `1` | `6` | `OWNED_RUNNING` | `pod_v6` | `0` | `0` | Host owns the pod and is starting or running its container prior to `READY` |
| `1` | `7` | `OWNED_PAUSED` | `pod_v6` | `0` | `0` | Host owns the sleeping pod with `table 196` wake routes, `WAKE_VIP`, and `POD-MESH-WAKE` triggers armed |
| `1` | `9` | `WAKING` | `pod_v6` | `0` | `0` | Sleeping pod waking from `OWNED_PAUSED`; wake routes remain active until `READY` |

## Formal verification

The deterministic protocol, socket-activation lifecycle, `WatchdogSec` fencing, VIP interlock, and multi-pod placement rules are formally modelled and exhaustively verified in TLA+:

- [tla/v05/README.md](../tla/v05/README.md) — `0.5.0` protocol TLA+ specifications (`PodMeshV05Core.tla` and `PodMeshV05MultiPod.tla`) and TLC verification suite
- [tla/v04/README.md](../tla/v04/README.md) — `0.4.2` protocol TLA+ specifications and TLC verification suite

Return to [docs/clustering.md](clustering.md) or [README.md](../README.md).
