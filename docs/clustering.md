# Clustering and automatic pod failover

`systemd-pod` includes an optional leaderless scheduler (`pod-mesh-ctl`, v0.4.0 causal BGP protocol) for running mobile pods across a cluster of hosts. Each host exchanges node capacity, pod ownership, causal epochs, and anchor votes over its local FRR `bgpd` daemon using MP-BGP IPv6 FlowSpec instead of an external consensus store.

Every host runs the same deterministic placement solver against its local BGP routing table. Voluntary drains and evictions hand over in **0 ms** via explicit `RELEASED(e)` messages, and ungraceful host crashes or partitions are protected by a grant-backed 2-of-3 owner lease and withdrawal-anchored takeover hold-down with BGP Graceful Restart disabled on SAFI 133.

For the BGP topology, 31-bit bit-packed NLRI layout, fencing inequality, environment variables, and wire-protocol states (`1..11`), see [docs/clustering-protocol.md](clustering-protocol.md).

## Quickstart: 3-node cluster setup

In a 3-node cluster (`2001:db8::1`, `2001:db8::2`, and `2001:db8::3`), all three hosts act as root quorum anchors (`T_0`) and peer laterally with each other via `mesh-lateral`.

### 1. Run `pod-bgp.service` with clustering enabled

Each cluster host runs a host-networked FRR BGP pod (`pod-bgp.service`) with its IPv6 loopback (`POD_MESH_SELF_V6`), the identical ordered cluster node list (`POD_MESH_NODES`), and the `mesh-bootstrap` post-start hook:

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
ExecStart=/usr/lib/systemd/pod-runtime execute
ExecStartPost=/usr/lib/systemd/pod-runtime mesh-bootstrap

[Install]
WantedBy=multi-user.target

[X-Pod]
Stage1=stage1-amd64-v3
Caps=CAP_NET_ADMIN,CAP_NET_RAW,CAP_NET_BIND_SERVICE,CAP_SYS_ADMIN
Volume=run,kind=empty,mode=0775,uid=106,gid=107
Volume=conf,kind=host,source=/etc/frr,target=/vol/conf,readOnly=true

App=zebra=frr-amd64-v3
Mount=volume=run,target=/run/frr
Mount=volume=conf,target=/etc/frr
Exec=/usr/lib/frr/zebra -A 127.0.0.1 -f /dev/null

App=bgpd=frr-amd64-v3
After=zebra
Mount=volume=run,target=/run/frr
Mount=volume=conf,target=/etc/frr
Exec=/usr/lib/frr/bgpd -A 127.0.0.1 -f /dev/null
```

Reload and restart `pod-bgp.service` on all three hosts so `pod-runtime` composes the mesh peerings (with `graceful-restart-disable` on mesh peer groups), opens TCP port 179 for cluster peers, creates `/var/lib/systemd-pod-mesh/` (`0700`) for durable anchor vote persistence, and starts the local mesh sockets:

```sh
sudo systemctl daemon-reload
sudo systemctl restart pod-bgp.service
```

### 2. Deploy a mobile pod unit

Install mobile pod units in `/usr/local/lib/systemd/system/` with the `pod-mesh-` prefix on every eligible host. Each unit declares a unique IPv6 identifier (`POD_MESH_V6`), resource budgets (`MemoryMax=` and `CPUQuota=`), and optional health checks. Omit `[Install]` because `mesh-elect@pod-mesh-<name>.target` controls activation:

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
Stage1=stage1-amd64-v3
Net=eth0:ifname=eth0,master=enp1s0,kind=vlan,vlan_id=30

App=zebra=frr-amd64-v3

App=bgpd=frr-amd64-v3

App=redis=redis-alpine
```

Reload `systemd` on each host so the reconciler discovers the unit:

```sh
sudo systemctl daemon-reload
```

### 3. Check cluster status

```sh
$ sudo /usr/lib/systemd/pod-runtime mesh-status
Observer: 2001:db8::1 | Quorum: ACTIVE (3/3 anchors) | Timers: lease=4000ms fence=5000ms hold=18000ms pin=0ms (OK)

HOSTS:
  HOST                 ROLE     STATUS     ALLOC_MEM      ALLOC_CPU
  2001:db8::1          anchor   ready      62144 MiB      1050%
  2001:db8::2          anchor   ready      45808 MiB      250%
  2001:db8::3          anchor   ready      63216 MiB      750%

PODS:
  POD_V6                 OWNER              PHASE        EPOCH    ELIGIBLE                 VETOED
  2001:db8::30:1         2001:db8::3        ready        1        2001:db8::1,2001:db8::2  -
```

`mesh-status --json` also reports per-pod `waking_on`, `grants`, `split_void`, and `released_by`, plus `timers` (`fencing_safe` and `fencing_min_takeover_hold_ms`).

## Adding or decommissioning nodes

To expand a 3-node cluster with two additional hosts (`2001:db8::4` and `2001:db8::5`), append them to the identical `POD_MESH_NODES` list on every host:

```ini
[Service]
Environment=POD_MESH_SELF_V6=2001:db8::4
Environment=POD_MESH_NODES=2001:db8::1,2001:db8::2,2001:db8::3,2001:db8::4,2001:db8::5
ExecStartPost=/usr/lib/systemd/pod-runtime mesh-bootstrap
```

Apply the updated peer list on existing hosts without restarting `pod-bgp.service`:

```sh
sudo systemctl daemon-reload
sudo /usr/lib/systemd/pod-runtime mesh-sync-firewall
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr
```

When removing a non-tail node permanently, replace its slot with `-` (for example `2001:db8::1,2001:db8::2,2001:db8::3,-,2001:db8::5`) so remaining hosts keep their slot indices and tree assignments.

## Placement rules, capacity reserves, and affinity

| Feature | How to configure | Solver behaviour |
| --- | --- | --- |
| Static pod reserve deduction | Automatic by default, or override with `POD_MESH_RESERVE_MEM_MB` and `POD_MESH_RESERVE_CPU_PCT` on `pod-bgp.service` | Subtracts a base OS floor (`1024 MiB` RAM, `50%` CPU) plus `MemoryMax=` and `CPUQuota=` of all unmasked non-mesh `pod-*.service` units from host totals |
| Host eligibility per pod | Install `pod-mesh-<name>.service` on eligible hosts, or run `systemctl mask` on ineligible hosts | Only hosts advertising `ELIGIBLE` without `VETOED` are considered; 1-host and 2-host pods are eligible whenever a 2-of-3 anchor quorum is live |
| Co-location bundles | Add `BindsTo=pod-mesh-<parent>.service` to a child pod unit | Groups parent and child into one atomic bundle, sums their `MemoryMax=` and `CPUQuota=`, places them together, and emits `RELEASED(root, e)` only once all members stop |
| Anti-affinity | Add `Conflicts=pod-mesh-<peer>.service` to a pod unit | Symmetrises the conflict and prevents placing both pods on the same host |

## Socket-activated lazy pods

Mobile pods can reserve capacity and hold cluster ownership without keeping the Stage 1/Stage 2 container running when idle. Configure the unit with `POD_MESH_STARTUP=sleep`, optional `POD_MESH_WAKE_VIPS` (defaults to `<POD_MESH_V6>/128` when omitted), optional `POD_MESH_WAKE_PORTS`, `IdleExitPod=yes`, and `Restart=on-failure`:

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

Make-before-break wake and idle-sleep lifecycle:

1. When elected, the owner advertises `OWNED_PAUSED` (`state=7`), routes `POD_MESH_WAKE_VIPS` in kernel routing `table 196` (`metric 100`, matched by `ip rule pref 196`) to the `pod-wake0` dummy interface (falling back to `blackhole` if dummy creation fails), inserts `POD-MESH-WAKE` `NFLOG` group `133` rules in `raw PREROUTING` and `raw OUTPUT` (so both remote and same-host packets wake the pod), and automatically advertises `POD_MESH_WAKE_VIPS` over BGP unicast (`mesh-speak` -> `mesh-local`) with synthetic discard next-hops (`fd00::196` for IPv6, `192.0.2.196` for IPv4) and RFC 8092 Large Community `4294967295:196:10`.
2. Matching traffic hitting `POD-MESH-WAKE` triggers `mesh-bmp.service` over netlink `NFLOG` group `133` (or you can trigger a wake manually with `sudo /usr/lib/systemd/pod-runtime mesh-notify wake pod-mesh-<name>`). `pod-mesh-ctl` atomically renames the state file from `paused/` to `waking/` to deduplicate packet bursts, clears `POD-MESH-WAKE` for that pod, starts `mesh-elect@pod-mesh-<name>.target`, and advertises `WAKING` (`state=9`) on the wire while keeping `table 196` wake routes and BGP unicast wake routes advertised.
3. Only when the pod reaches `READY` (`state=2`) and its inner service/BGP routes are live does `pod-mesh-ctl` withdraw the `table 196` wake routes and BGP unicast wake routes (make-before-break).
4. When the application exits cleanly after an idle timeout, `IdleExitPod=yes` sets `Unit.SuccessAction=exit` (`status=0`) so `systemd` stops the pod cleanly rather than restarting it (`Restart=on-failure`). The `ExecStopPost` hook (`unready` -> `mesh-pre-withdraw` -> `withdraw`, running wake route and firewall sync in the host netns via `nsenter --net=/proc/1/ns/net`) intercepts `SERVICE_RESULT=success` and transitions back to `OWNED_PAUSED` (`state=7`), re-arming `table 196`, `POD-MESH-WAKE`, and the BGP unicast wake routes.
5. If a waking or running lazy pod is drained, stopped, or evicted, `pod-mesh-ctl` removes both `paused/` and `waking/` state files, tears down wake routes, and emits `RELEASED(root, e)` (`state=10`) after the container stops so another host takes over in **0 ms**.

`compose_frr_config` automatically injects the host-side BGP wake plumbing on `pod-bgp.service`: blackhole static routes (`ipv6 route fd00::196/128 blackhole` and `ip route 192.0.2.196/32 blackhole`), `bgp large-community-list standard lc-mesh-wake permit 4294967295:196:10`, `route-map rm-mesh-wake-in` (`set local-preference 10`), and `route-map rm-mesh-wake-out` (`deny 10`), activating `neighbor mesh-local` on `ipv6 unicast` (and `ipv4 unicast` when present in the base FRR config). On upstream switches or peers, match `4294967295:196:10` to rank active pod announcements above paused wake blackholes (`LP 100 > 80 > 10 > 5`).

## Day-2 operations

### Inspect cluster state and configuration

```sh
# Human-readable cluster table (includes EPOCH column and timer safety check)
sudo /usr/lib/systemd/pod-runtime mesh-status

# Machine-readable JSON output (includes grants, split_void, released_by, timers)
sudo /usr/lib/systemd/pod-runtime mesh-status --json

# Resolved local mesh configuration as JSON (includes fencing_safe and persist_dir)
sudo /usr/lib/systemd/pod-runtime mesh-config
```

### Move a pod off a host (`mesh-evict` and `mesh-unevict`)

By default, `mesh-evict` records `evict_epoch` in `/run/systemd-pod-mesh/auto-unevict/<unit>` and automatically unmasks and clears `VETOED` once another live owner reaches **`READY(e')` with `e' > evict_epoch`** (never on `OWNED_PAUSED`, preventing lazy-pod ping-pong). Pass `--sticky` to keep the host evicted until you manually run `mesh-unevict`:

```sh
# Veto, stop mesh-elect@<unit>.target (running mesh-pre-withdraw and emitting RELEASED(e)),
# then runtime-mask the pod locally (auto-unevicts once peer is READY at a newer epoch)
sudo /usr/lib/systemd/pod-runtime mesh-evict pod-mesh-redis

# Same, but opt out of auto-unevict so the pod stays off this host until mesh-unevict
sudo /usr/lib/systemd/pod-runtime mesh-evict --sticky pod-mesh-redis

# Clear the local runtime mask, auto-unevict marker, veto, and failed state
# (the pod stays on its current owner without failing back)
sudo /usr/lib/systemd/pod-runtime mesh-unevict pod-mesh-redis
```

`mesh-evict` stops `mesh-elect@<unit>.target` *before* applying `systemctl mask --runtime` (using a dynamic timeout of `min(300, max(45, (TimeoutStopSec or 30) + 30))` seconds) so `ExecStopPost` runs cleanly while the unit is still unmasked.

### Stop or start a pod across the whole cluster

```sh
# Stop the pod on all hosts and prevent failover
# (pass the IPv6 address if the unit file is not installed on this host)
sudo /usr/lib/systemd/pod-runtime mesh-notify stop-cluster pod-mesh-redis [2001:db8::30:1]

# Clear the cluster stop and resume election
sudo /usr/lib/systemd/pod-runtime mesh-notify start-cluster pod-mesh-redis [2001:db8::30:1]
```

### Drain a host for maintenance and restart `pod-bgp.service`

```sh
# Evacuate all mobile pods from this host (0 ms RELEASED(e) handover) while keeping anchor quorum intact
sudo /usr/lib/systemd/pod-runtime mesh-notify drain-node local

# Restore capacity and allow new placements
sudo /usr/lib/systemd/pod-runtime mesh-notify undrain-node local

# Recompute static pod reserves and publish updated capacity without dropping quorum
sudo /usr/lib/systemd/pod-runtime mesh-notify refresh-capacity local
```

- **Option 3b (default: `POD_MESH_GRANT_PIN_GRACE_MS=0`)**: always drain the host before restarting `pod-bgp.service` so owned pods release cleanly at 0 ms. If `pod-bgp.service` restarts un-drained, anchors revoke its grants immediately and wait `POD_MESH_TAKEOVER_HOLD_MS` (`18 s` in 2-level / `26 s` in 3-level) before failing over.
- **Option 3a (optional: `POD_MESH_GRANT_PIN_GRACE_MS > 0`, e.g. `6000`–`8000`)**: anchors hold `CLAIM_GRANT` during a brief `pod-bgp.service` restart before revoking and starting `POD_MESH_TAKEOVER_HOLD_MS`.
- **`mesh-bmp.service` restarts**: active ownership epochs are saved under `/run/systemd-pod-mesh/owned-epoch/`, so restarting `mesh-bmp.service` alone is hitless and preserves active pods without self-fencing.

### Disk-wiped anchor recovery

Root anchors persist `grants` and `split_voids` durably in `/var/lib/systemd-pod-mesh/anchor-votes.json` (`POD_MESH_PERSIST_DIR`). On a normal reboot, the anchor waits for BMP `EOR` from a peer anchor (ignoring `mesh-local` EOR, with the fallback deadline armed when the BMP client connects) and never double-votes in a persisted epoch.

If an anchor host is rebuilt or its `/var/lib/systemd-pod-mesh/` directory is wiped, do not let it vote before synchronizing with the surviving anchors: ensure the other 2 anchors are live so `e_max` propagates via BMP `EOR` (or keep the node drained/offline longer than `POD_MESH_TAKEOVER_HOLD_MS`) before allowing it to cast grants.

### Reload host FRR configuration and firewall rules

```sh
# Re-compose /run/systemd-pod-mesh-frr/frr.conf and validate syntax
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr --test

# Apply FRR configuration changes live inside pod-bgp via frr-reload.py
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr

# Re-populate the ip6tables POD-MESH-BGP TCP/179 allowlist chain
sudo /usr/lib/systemd/pod-runtime mesh-sync-firewall
```

## Upgrading from v0.3.9 to v0.4.0

1. Upgrade `systemd-pod` / `pod-mesh-ctl` on all cluster hosts together (v0.4.0 packs 31-bit epochs into `dstp`/`pktlen`, adds wire states `9..11`, disables GR on mesh peer groups, and omits `(2, 133)` from `mesh-local` GR capabilities).
2. Remove any obsolete `POD_MESH_LEASE_MS` / `POD_MESH_TAKEOVER_HOLD_MS` overrides that violate the v0.4.0 fencing inequality (`POD_MESH_LEASE_MS` now defaults to `4000`, `POD_MESH_TAKEOVER_HOLD_MS` to `18000` / `26000`).
3. Ensure `/var/lib/systemd-pod-mesh` (or `POD_MESH_PERSIST_DIR`) is on persistent storage, then run `sudo systemctl restart pod-bgp.service` (draining first under default Option 3b).
4. Verify `sudo /usr/lib/systemd/pod-runtime mesh-status` reports `Quorum: ACTIVE` and `(OK)` for the timer fencing check.

Continue to [docs/clustering-protocol.md](clustering-protocol.md) for the topology maths, NLRI bit layout, fencing inequality, and full `POD_MESH_*` reference, or return to [README.md](../README.md).
