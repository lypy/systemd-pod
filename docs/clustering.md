# Clustering and failover

`systemd-pod` provides multi-host placement and automatic failover for mobile pods across three or more equal-peer hosts using each host's local FRR BGP daemon (`pod-bgp.service`). Cluster state lives ephemerally in BGP and under `/run/systemd-pod-mesh/`; there is no external database and no persistent cluster state on disk to back up or rebuild.

Quorum requires a strict majority of the hosts listed in `POD_MESH_NODES` (`2 × live > total`; odd cluster sizes such as 3, 5, or 7 give the best fault tolerance).

## Quickstart: 3-node cluster

This example uses three hosts (`2001:db8::1`, `2001:db8::2`, and `2001:db8::3`) with optional core switch route reflectors (`2001:db8::ff00` and `2001:db8::ff01`).

### 1. Configure and start `pod-bgp.service`

Set `POD_MESH_SELF_V6`, `POD_MESH_NODES`, optional `POD_MESH_ROUTE_REFLECTORS` (and `POD_MESH_RR_REMOTE_AS` if different from `external`), and `ExecStartPost=/usr/lib/systemd/pod-runtime mesh-bootstrap` on each host:

```ini
# /etc/systemd/system/pod-bgp.service (example for Host 1: 2001:db8::1)
[Unit]
Description=FRR BGP routing pod
After=network-online.target
Wants=network-online.target

[Service]
Restart=always
RestartSec=2s
PrivateNetwork=no
Environment=POD_MESH_SELF_V6=2001:db8::1
Environment=POD_MESH_NODES=2001:db8::1,2001:db8::2,2001:db8::3
# Optional on dual-homed fabrics: core switch route reflectors
Environment=POD_MESH_ROUTE_REFLECTORS=2001:db8::ff00,2001:db8::ff01
Environment=POD_MESH_RR_REMOTE_AS=external
ExecStart=/usr/lib/systemd/pod-runtime execute
ExecStartPost=/usr/lib/systemd/pod-runtime mesh-bootstrap

[Install]
WantedBy=multi-user.target

[X-Pod]
Stage1=stage1-debian
Caps=CAP_NET_ADMIN,CAP_NET_RAW,CAP_NET_BIND_SERVICE,CAP_SYS_ADMIN
Volume=run,kind=empty,mode=0775,uid=106,gid=107
Volume=conf,kind=host,source=/etc/frr,target=/vol/conf,readOnly=true

App=zebra=frr
Mount=volume=run,target=/run/frr
Mount=volume=conf,target=/etc/frr
Exec=/usr/lib/frr/zebra -A 127.0.0.1 -f /dev/null

App=bgpd=frr
After=zebra
Mount=volume=run,target=/run/frr
Mount=volume=conf,target=/etc/frr
Exec=/usr/lib/frr/bgpd -A 127.0.0.1 -f /dev/null
```

If you do not use core route reflectors, omit `POD_MESH_ROUTE_REFLECTORS`; hosts peer directly with each other over `mesh-peers` automatically.

Reload `systemd` and restart `pod-bgp.service` on every host:

```sh
sudo systemctl daemon-reload
sudo systemctl restart pod-bgp.service
```

`mesh-bootstrap` generates the runtime cluster units under `/run/systemd/system/`, opens TCP port `179` in `ip6tables` (`POD-MESH-BGP`) for cluster peers and route reflectors, composes the FRR mesh peering config from your base `frr.conf`, and starts the cluster services.

### 2. Deploy a mobile pod unit

Place mobile pod units in `/usr/local/lib/systemd/system/` using the `pod-mesh-` prefix on every host allowed to run the workload. Assign a unique IPv6 identifier (`POD_MESH_V6`), resource budgets (`MemoryMax=` and `CPUQuota=`), and optional health checks. Omit `[Install]` because the cluster starts and stops the unit automatically:

```ini
# /usr/local/lib/systemd/system/pod-mesh-redis.service (installed on all 3 hosts)
[Unit]
Description=Mobile Redis pod
After=network-online.target
Wants=network-online.target

[Service]
Restart=always
RestartSec=2s
PrivateNetwork=yes

Environment=POD_MESH_V6=2001:db8::30:1
Environment=POD_MESH_HEALTH_APPS=bgpd,redis
Environment=POD_MESH_HEALTH_BGP_AFI=ipv6
MemoryMax=512M
CPUQuota=100%
CPUWeight=100

ExecStart=/usr/lib/systemd/pod-runtime execute

[X-Pod]
Stage1=stage1-debian
Net=eth0:ifname=eth0,master=enp1s0,kind=vlan,vlan_id=30

App=zebra=frr

App=bgpd=frr

App=redis=redis-alpine
```

Reload `systemd` on each host so the cluster discovers the unit and places it:

```sh
sudo systemctl daemon-reload
```

### 3. Verify cluster status

```sh
$ sudo /usr/lib/systemd/pod-runtime mesh-status
Observer: 2001:db8::1 | Quorum: ACTIVE (3/3 hosts) | Timers: settle=2000ms lease=6000ms watchdog=6000ms fence=5000ms hold=24000ms (OK)

HOSTS:
  HOST                 STATUS     ALLOC_MEM      ALLOC_CPU
  2001:db8::1          ready      62144 MiB      1050%
  2001:db8::2          ready      45808 MiB      250%
  2001:db8::3          ready      63216 MiB      750%

PODS:
  POD_V6                 OWNER              PHASE          ELIGIBLE                 VETOED
  2001:db8::30:1         2001:db8::3        ready          2001:db8::1,2001:db8::2  -
```

Use `mesh-status --json` for machine-readable output including `owners`, `ready_on`, `paused_on`, `waking_on`, `eligible`, `vetoed`, and `timers` (`fencing_safe`, `settle_safe`, and `fencing_min_takeover_hold_ms`).

## Adding and removing hosts

To add hosts (for example `2001:db8::4` and `2001:db8::5`), update `POD_MESH_NODES` in `pod-bgp.service` on every host:

```ini
# /etc/systemd/system/pod-bgp.service (example for new Host 4: 2001:db8::4)
[Service]
Environment=POD_MESH_SELF_V6=2001:db8::4
Environment=POD_MESH_NODES=2001:db8::1,2001:db8::2,2001:db8::3,2001:db8::4,2001:db8::5
Environment=POD_MESH_ROUTE_REFLECTORS=2001:db8::ff00,2001:db8::ff01
ExecStartPost=/usr/lib/systemd/pod-runtime mesh-bootstrap
```

Start `pod-bgp.service` on the new hosts. On existing hosts, apply the updated membership without restarting `pod-bgp.service`:

```sh
sudo systemctl daemon-reload
sudo /usr/lib/systemd/pod-runtime mesh-sync-firewall
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr
```

Existing pods stay pinned on their current owners when new hosts join. New pods — and existing pods moved with `mesh-evict` or `drain-node` — are placed on the least-loaded eligible host.

To retire a host permanently, drain it first (`mesh-notify drain-node local`), stop `pod-bgp.service` on the retiring host, remove its IPv6 address from `POD_MESH_NODES` on the remaining hosts, and run `daemon-reload`, `mesh-sync-firewall`, and `mesh-reload-frr`.

## Placement and anti-affinity

| Control | How to configure | Effect |
| --- | --- | --- |
| Host capacity floor | Built in (`1024 MiB` RAM, `50%` CPU) | Subtracts a fixed host floor from system memory and CPU count before advertising free capacity |
| Pod resource budgets | `MemoryMax=`, `CPUQuota=`, and `CPUWeight=` on `pod-mesh-<name>.service` | Defaults to `256M`, `50%`, and weight `100`; higher-weight pods are placed first |
| Host eligibility | Install `pod-mesh-<name>.service` only on eligible hosts, or run `systemctl mask` persistently | Restricts placement to unmasked, non-vetoed hosts where the unit file is installed |
| Anti-affinity | `Conflicts=pod-mesh-<peer>.service` on a pod unit | Ensures the two pods are never placed on the same host |

## On-demand (sleeping) pods

Mobile pods can reserve host capacity and hold ownership without keeping containers running while idle. Configure the unit with `POD_MESH_STARTUP=sleep`, `IdleExitPod=yes`, and `Restart=on-failure`, plus optional `POD_MESH_WAKE_VIPS` (defaults to `<POD_MESH_V6>/128`) and `POD_MESH_WAKE_PORTS`:

```ini
[Service]
Restart=on-failure
Environment=POD_MESH_V6=2001:db8::30:10
Environment=POD_MESH_STARTUP=sleep
Environment=POD_MESH_WAKE_VIPS=192.0.2.10/32,2001:db8::10/128
Environment=POD_MESH_WAKE_PORTS=tcp/25565
ExecStart=/usr/lib/systemd/pod-runtime execute

[X-Pod]
App=app=my-idle-server
IdleExitPod=yes
```

- While paused, the owning host installs wake routes in kernel routing table `196` via `pod-wake0`, advertises `POD_MESH_WAKE_VIPS` with Large Community `4294967295:196:10` (`LOCAL_PREF 10`), and listens for matching traffic via `POD-MESH-WAKE`.
- Matching inbound or local traffic starts the pod automatically. You can also wake it manually:

```sh
sudo /usr/lib/systemd/pod-runtime mesh-notify wake pod-mesh-<name>
```

- Once the pod reports ready, wake routes are withdrawn. When the application exits cleanly with status `0`, the host re-arms wake routes and returns the pod to sleep on the same host.
- If upstream switches or routers apply BGP route policy, match Large Community `4294967295:196:10` to keep sleeping wake routes below live untagged pod prefixes (`LOCAL_PREF 100`).

## Health probes and pre-withdraw hook

Configure readiness and liveness probes directly on `pod-mesh-<name>.service`:

- **`POD_MESH_HEALTH_APPS`**: comma- or space-separated Stage 2 unit names checked with `systemctl -M <pod> is-active --quiet`.
- **`POD_MESH_HEALTH_BGP_AFI`**, **`POD_MESH_HEALTH_BGP_PEERS`**, **`POD_MESH_HEALTH_BGP_APP`**: verify the container's inner `bgpd` has at least one `Established` peer in `ipv4` or `ipv6` (optionally restricted to listed peer addresses or interfaces).
- **`POD_MESH_HEALTH_CMD`**: optional shell command run on the host to verify application health.
- **`POD_MESH_HEALTH_INTERVAL_MS`**, **`POD_MESH_HEALTH_STARTUP_GRACE_MS`**, **`POD_MESH_HEALTH_FAIL_THRESHOLD`**: per-pod overrides for probe interval (`5000 ms`), startup grace window (`45000 ms`), and consecutive failure count (`3`).
- **`POD_MESH_PRE_WITHDRAW_HOOK`**: executable path invoked as `<hook> <unit> --on-stop` (30 s timeout) before ownership withdrawal on stop or handover.

When health probes exceed the failure threshold or the unit hits its restart limit, `mesh-stepdown@<unit>.service` automatically runs `mesh-evict --reason health <unit>`.

## Day-2 operations

### Inspect status and configuration

```sh
sudo /usr/lib/systemd/pod-runtime mesh-status
sudo /usr/lib/systemd/pod-runtime mesh-status --json
sudo /usr/lib/systemd/pod-runtime mesh-config
```

### Move or evict a pod

`mesh-evict` flushes wake routes, stops the pod locally, runtime-masks the unit, and withdraws ownership so another eligible host takes over:

- **`--reason voluntary` (default)**: automatically unmasks and clears the local veto as soon as another live host owns the pod (running, ready, or paused).
- **`--reason health`**: automatically unmasks only once another live host reports the pod `READY`, preventing broken pods from bouncing between hosts.

```sh
# Move the pod off this host (auto-unevicts once a peer takes ownership)
sudo /usr/lib/systemd/pod-runtime mesh-evict pod-mesh-redis

# Evict for health reasons (auto-unevicts only once a peer reports READY)
sudo /usr/lib/systemd/pod-runtime mesh-evict --reason health pod-mesh-redis

# Clear local veto, runtime mask, and failed state (does not pull the pod back)
sudo /usr/lib/systemd/pod-runtime mesh-unevict pod-mesh-redis
```

### Stop or start a pod cluster-wide

Supply the pod's IPv6 address only if the unit file is not installed on the host where you run the command:

```sh
sudo /usr/lib/systemd/pod-runtime mesh-stop --wait pod-mesh-redis
sudo /usr/lib/systemd/pod-runtime mesh-start --wait pod-mesh-redis
sudo /usr/lib/systemd/pod-runtime mesh-restart pod-mesh-redis
```

`mesh-restart` performs a voluntary handover when another eligible, non-vetoed peer has sufficient headroom, and falls back to `stop-pod` / `start-pod` (or with `--in-place`). `pod-mesh-*.service` units carry `RefuseManualStart=yes` and `RefuseManualStop=yes`; control mobile pods through `mesh-stop`, `mesh-start`, `mesh-restart`, `mesh-evict`, or `mesh-drain`. Legacy `mesh-notify stop-cluster` / `start-cluster` remain accepted as silent aliases for `stop-pod` / `start-pod`.

### Drain a host and perform maintenance

Draining moves all local mobile pods (including sleeping and waking pods) to peers while keeping the host visible for majority quorum:

```sh
sudo /usr/lib/systemd/pod-runtime mesh-drain --wait
sudo /usr/lib/systemd/pod-runtime mesh-undrain
```

- **Restarting `pod-bgp.service`**: run `drain-node local` first for a clean handover, restart `pod-bgp.service`, then run `undrain-node local`.
- **Restarting `mesh-bmp.service`**: a clean `systemctl restart mesh-bmp.service` leaves running pods online without interruption. If `mesh-bmp.service` hangs or crashes abnormally, `WatchdogSec` triggers `mesh-fence-watchdog` to stop local mobile pods and flush wake routes safely.
- **Stopping `mesh-bmp.service` administratively**: run `drain-node local` before stopping `mesh-bmp.service` so mobile pods do not keep running without quorum monitoring.
- **Rolling host reboots**: drain one host at a time, reboot it, wait until `mesh-status` shows it `ready` in quorum, and run `undrain-node local` before moving to the next host.

### Reload FRR configuration and firewall rules

```sh
# Validate the composed FRR configuration without applying it
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr --test

# Apply FRR configuration changes inside pod-bgp.service
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr

# Sync ip6tables rules for cluster BGP peers (POD-MESH-BGP) and wake triggers (POD-MESH-WAKE)
sudo /usr/lib/systemd/pod-runtime mesh-sync-firewall
```

## Troubleshooting

### Runtime versus persistent masks

- `mesh-evict` creates a **runtime** mask under `/run/systemd/system/`. `mesh-unevict` (and automatic uneviction) runs `systemctl unmask --runtime` and clears only runtime masks.
- A **persistent** mask created with `systemctl mask <unit>` under `/etc/systemd/system/` controls static host eligibility. It is never cleared automatically, and `mesh-unevict` refuses to proceed (leaving vetoes intact and emitting no `unveto`/`eligible`) while a persistent mask is present. To check which mask is present and clear a persistent mask:

```sh
systemctl status pod-mesh-redis.service
ls -l /etc/systemd/system/pod-mesh-redis.service /run/systemd/system/pod-mesh-redis.service
sudo systemctl unmask pod-mesh-redis.service
sudo /usr/lib/systemd/pod-runtime mesh-unevict pod-mesh-redis
```

### Transition logs in `journalctl -u mesh-bmp`

`mesh-bmp.service` produces no log output in steady state and writes one line on each state transition:

```sh
sudo journalctl -u mesh-bmp.service -n 50 --no-pager
```

Key messages include `quorum gained`, `quorum lost ... grace lease started`, `hard quorum loss`, `dual-owned tie-break`, `takeover hold started` / `cleared`, `promoting <unit>`, `auto-unevicting <unit>`, `pre-withdraw hook ...`, and `notify dgram send failed`.

### Timer safety warnings

If custom timer overrides violate either safety constraint (`POD_MESH_SETTLE_MS > 2 × POD_MESH_PROP_DELAY_MS` or the takeover hold-down budget relative to BGP hold, propagation, reconcile lag, lease/watchdog, fence stop, and clock skew), `mesh-bmp.service` logs `WARNING: timing inequality violated` and `mesh-status --json` reports `fencing_safe: false` or `settle_safe: false`. Review `mesh-config` and adjust the overrides on `pod-bgp.service`.

### FRR composition and wake-route checks

```sh
# Test composing FRR config explicitly
sudo /usr/lib/systemd/pod-runtime mesh-compose-frr --src /etc/frr --dst /tmp/frr-test
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr --test

# Verify sleeping-pod wake device, table 196 routes, and firewall chains
ip link show pod-wake0
ip route show table 196
ip -6 route show table 196
sudo ip6tables -S POD-MESH-BGP
sudo ip6tables -S POD-MESH-WAKE
```

## Configuration reference

### Host settings on `pod-bgp.service`

| Environment variable | Default | Description |
| --- | --- | --- |
| `POD_MESH_SELF_V6` | required | Local host IPv6 loopback address |
| `POD_MESH_NODES` | required | Comma-separated cluster host IPv6 loopbacks defining membership and majority quorum |
| `POD_MESH_ROUTE_REFLECTORS` | empty | Optional IPv6 addresses of core switch route reflectors (`mesh-rr` peer group) |
| `POD_MESH_RR_REMOTE_AS` | `external` | BGP `remote-as` for `mesh-rr` sessions (`external`, `internal`, or numeric ASN) |
| `POD_MESH_PEERS` | derived from `POD_MESH_NODES` when no route reflectors are set | Optional explicit list of direct cluster peer IPv6 addresses (`mesh-peers`, `remote-as external`) |
| `POD_MESH_EBGP_MULTIHOP` | `4` | eBGP multihop TTL on `mesh-peers` and external `mesh-rr` sessions |
| `POD_MESH_LOCAL_SPEAKER_V6` | `fd00::2` | Loopback address for the local BGP speaker socket |
| `POD_MESH_LOCAL_SPEAKER_PORT` | `1791` | TCP port for the local BGP speaker socket |
| `POD_MESH_BMP_LISTEN` | `127.0.0.1:1790` | Local listen address and port for the FRR BMP stream |
| `POD_MESH_BGP_POD` | `pod-bgp` | Name of the host BGP container unit |
| `POD_MESH_BGP_APP` | `bgpd` | Stage 2 app name running FRR `bgpd` inside the host BGP pod |
| `POD_MESH_FRR_CONF_VOL` | `conf` | Volume name holding the base `frr.conf` |
| `POD_MESH_FRR_CONF_TARGET` | `/vol/conf` | Container mount target intercepted for the composed `frr.conf` |
| `POD_MESH_FRR_RUN_VOL` | `run` | Volume subdirectory under `/run/pods/<pod>/vol/` holding `bgpd.vty` |
| `POD_MESH_BGP_KEEPALIVE_SEC` | `2` | Keepalive interval (seconds) on cluster BGP sessions |
| `POD_MESH_BGP_HOLD_SEC` | `6` | Hold time (seconds) on cluster BGP sessions |
| `POD_MESH_GR_RESTART_SEC` | `15` | Global BGP Graceful Restart time (seconds; applies to non-mesh unicast sessions only) |
| `POD_MESH_GR_STALEPATH_SEC` | `20` | Global BGP Graceful Restart stale-path time (seconds; non-mesh unicast only) |
| `POD_MESH_SETTLE_MS` | `2000` | Local settle window (ms) before promoting an unowned pod (`> 2 × POD_MESH_PROP_DELAY_MS`) |
| `POD_MESH_PROP_DELAY_MS` | `500` | Worst-case BGP propagation delay budget (ms) |
| `POD_MESH_LEASE_MS` | `6000` | Quorum-loss grace lease (ms) before fencing local mobile pods |
| `POD_MESH_WATCHDOG_MS` | `6000` | `systemd` `WatchdogSec` timeout (ms) for `mesh-bmp.service` (rounded up to whole seconds) |
| `POD_MESH_FENCE_STOP_MS` | `5000` | Teardown timeout (ms) before `SIGKILL` during local fencing |
| `POD_MESH_TAKEOVER_HOLD_MS` | `24000` | Hold-down window (ms) after an ungraceful owner or eligible-peer loss |
| `POD_MESH_RECONCILE_LAG_MS` | `1000` | Reconciler scheduling lag budget (ms) for the timer safety check |
| `POD_MESH_CLOCK_SKEW_PPM` | `500` | Monotonic clock skew assumption (`±ppm`) for the timer safety check |
| `POD_MESH_HEALTH_INTERVAL_MS` | `5000` | Default health probe interval (ms) |
| `POD_MESH_HEALTH_STARTUP_GRACE_MS` | `45000` | Default startup grace window (ms) before health eviction |
| `POD_MESH_HEALTH_FAIL_THRESHOLD` | `3` | Default consecutive probe failures before health eviction |

### Mobile pod settings on `pod-mesh-<name>.service`

| Directive or environment variable | Default | Description |
| --- | --- | --- |
| `Environment=POD_MESH_V6=<ipv6>` | required | Unique IPv6 identifier for the pod |
| `MemoryMax=` | `256M` | Host-level memory budget for placement |
| `CPUQuota=` | `50%` | Host-level CPU budget for placement |
| `CPUWeight=` | `100` | Placement priority (higher weights are placed first) |
| `Conflicts=pod-mesh-<other>.service` | none | Prevent placing this pod on the same host as `<other>` |
| `Environment=POD_MESH_STARTUP=active|sleep` | `active` | Use `sleep` (or `paused` / `on-demand`) for lazy socket-activated pods |
| `Environment=POD_MESH_WAKE_VIPS=<csv>` | `<POD_MESH_V6>/128` when sleeping | Comma- or space-separated VIP CIDRs routed via `pod-wake0` in table `196` and advertised with `4294967295:196:10` |
| `Environment=POD_MESH_WAKE_PORTS=<csv>` | empty | Optional `<proto>/<port>`, `<proto>:<port>`, or `<port>` filter list (`tcp`/`udp`, default `tcp`) |
| `Environment=POD_MESH_HEALTH_APPS=<csv>` | empty | Stage 2 units checked with `systemctl -M <pod> is-active --quiet` |
| `Environment=POD_MESH_HEALTH_BGP_AFI=ipv4|ipv6` | empty | Require at least one `Established` inner `bgpd` peer in this address family |
| `Environment=POD_MESH_HEALTH_BGP_PEERS=<csv>` | all peers | Restrict the inner BGP check to listed peer interfaces or addresses |
| `Environment=POD_MESH_HEALTH_BGP_APP=<app>` | `bgpd` | Stage 2 app name passed to `pod-exec` for the inner BGP check |
| `Environment=POD_MESH_HEALTH_CMD=<cmd>` | empty | Custom shell health check run on the host |
| `Environment=POD_MESH_HEALTH_INTERVAL_MS=<ms>` | host default (`5000`) | Per-pod probe interval override |
| `Environment=POD_MESH_HEALTH_STARTUP_GRACE_MS=<ms>` | host default (`45000`) | Per-pod startup grace override |
| `Environment=POD_MESH_HEALTH_FAIL_THRESHOLD=<n>` | host default (`3`) | Per-pod consecutive failure threshold override |
| `Environment=POD_MESH_PRE_WITHDRAW_HOOK=<path>` | empty | Executable run as `<path> <unit> --on-stop` before ownership withdrawal |

## Generated runtime units

`pod-runtime mesh-bootstrap` writes ephemeral units under `/run/systemd/system/` and stores volatile state under `/run/systemd-pod-mesh/` (`stopped`, `vetoed`, `veto_kind`, `ready`, `paused`, `waking`, and `reconciler-state.json`):

| Generated unit | Role |
| --- | --- |
| `mesh-quorum.target` | Active while majority quorum holds (and during the quorum-loss grace lease) |
| `mesh-elect@<pod>.target` | Active on the owning host for `<pod>` and pulls in `<pod>.service` |
| `mesh-ready@<pod>.target` | Active across quorum hosts while `<pod>` passes its health probes |
| `mesh-health@<pod>.service` | Runs Stage 2 readiness and liveness probes for `<pod>` |
| `mesh-stepdown@<pod>.service` | Runs `pod-runtime mesh-evict --reason health %i` if `<pod>` hits its restart limit |
| `pod-mesh-.service.d/10-mesh.conf` | Shared drop-in wiring mobile pods to `mesh-elect@`, `mesh-health@`, `mesh-stepdown@`, and `mesh-notify` |
| `mesh-bmp.socket` and `mesh-bmp.service` | FRR BMP consumer and local reconciler with `WatchdogSec` and `mesh-fence-watchdog` |
| `mesh-node.socket` and `mesh-node@.service` | Local BGP speaker socket (`[fd00::2]:1791`) |

Return to [README.md](../README.md).
