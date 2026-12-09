# Clustering and automatic pod failover

`systemd-pod` includes an optional leaderless scheduler (`pod-mesh-ctl`) for running mobile pods across a cluster of hosts. Each host exchanges node capacity and pod ownership records over its local FRR `bgpd` daemon using MP-BGP IPv6 FlowSpec instead of an external consensus store.

Every host runs the same deterministic placement solver against its local BGP routing table. When a host fails or enters maintenance drain, surviving hosts elect the node with the highest free memory and CPU headroom and start the pod through standard `systemd` target dependencies.

For the BGP topology, control loop, environment variables, and wire-protocol states, see [docs/clustering-protocol.md](clustering-protocol.md).

## Quickstart: 3-node cluster setup

In a 3-node cluster (`2001:db8::1`, `2001:db8::2`, and `2001:db8::3`), all three hosts act as quorum anchors and peer with each other in a full mesh.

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

Reload and restart `pod-bgp.service` on all three hosts so `pod-runtime` composes the mesh peerings, opens TCP port 179 for cluster peers, and starts the local mesh sockets:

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
Observer: 2001:db8::1 | Quorum: ACTIVE (3/3 anchors)

HOSTS:
  HOST                 ROLE     STATUS     ALLOC_MEM      ALLOC_CPU
  2001:db8::1          anchor   ready      62144 MiB      1050%
  2001:db8::2          anchor   ready      45808 MiB      250%
  2001:db8::3          anchor   ready      63216 MiB      750%

PODS:
  POD_V6                 OWNER              PHASE        ELIGIBLE                 VETOED
  2001:db8::30:1         2001:db8::3        ready        2001:db8::1,2001:db8::2  -
```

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
| Host eligibility per pod | Install `pod-mesh-<name>.service` on eligible hosts, or run `systemctl mask` on ineligible hosts | Only hosts advertising `ELIGIBLE` without `VETOED` are considered |
| Co-location bundles | Add `BindsTo=pod-mesh-<parent>.service` to a child pod unit | Groups parent and child into one atomic bundle, sums their `MemoryMax=` and `CPUQuota=`, and places them together |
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

1. When elected, the owner advertises `OWNED_PAUSED` (`state=7`), installs blackhole routes for `POD_MESH_WAKE_VIPS` in kernel routing `table 196` (`metric 100`, matched by `ip rule pref 196`), inserts `POD-MESH-WAKE` `NFLOG` group `133` rules while leaving the container stopped, and automatically advertises `POD_MESH_WAKE_VIPS` over BGP unicast (`mesh-speak` -> `mesh-local`) with synthetic discard next-hops (`fd00::196` for IPv6, `192.0.2.196` for IPv4) and RFC 8092 Large Community `4294967295:196:10`.
2. Matching traffic hitting `POD-MESH-WAKE` triggers `mesh-bmp.service` over netlink `NFLOG` group `133` (or you can trigger a wake manually with `sudo /usr/lib/systemd/pod-runtime mesh-notify wake pod-mesh-<name>`). `pod-mesh-ctl` atomically renames the state file from `paused/` to `waking/` to deduplicate packet bursts, clears `POD-MESH-WAKE` for that pod, starts `mesh-elect@pod-mesh-<name>.target`, and advertises `OWNED_RUNNING` (`state=6`) while keeping both `table 196` blackholes and BGP unicast wake routes advertised.
3. Only when the pod reaches `READY` (`state=2`) and its inner service/BGP routes are live does `pod-mesh-ctl` withdraw the `table 196` blackholes and BGP unicast wake routes (make-before-break).
4. When the application exits cleanly after an idle timeout, `IdleExitPod=yes` sets `Unit.SuccessAction=exit` (`status=0`) so `systemd` stops the pod cleanly rather than restarting it (`Restart=on-failure`). The `ExecStopPost` hook transitions `SERVICE_RESULT=success` back to `OWNED_PAUSED` (`state=7`), re-arms `table 196` and `POD-MESH-WAKE`, and re-advertises the BGP unicast wake routes.

`compose_frr_config` automatically injects the host-side BGP wake plumbing on `pod-bgp.service`: blackhole static routes (`ipv6 route fd00::196/128 blackhole` and `ip route 192.0.2.196/32 blackhole`), `bgp large-community-list standard lc-mesh-wake permit 4294967295:196:10`, `route-map rm-mesh-wake-in` (`set local-preference 10`), and `route-map rm-mesh-wake-out` (`deny 10`), activating `neighbor mesh-local` on `ipv6 unicast` (and `ipv4 unicast` when present in the base FRR config). On upstream switches or peers, match `4294967295:196:10` to rank active pod announcements above paused wake blackholes (`LP 100 > 80 > 10 > 5`).

## Day-2 operations

### Inspect cluster state and configuration

```sh
# Human-readable cluster table
sudo /usr/lib/systemd/pod-runtime mesh-status

# Machine-readable JSON output
sudo /usr/lib/systemd/pod-runtime mesh-status --json

# Resolved local mesh configuration as JSON
sudo /usr/lib/systemd/pod-runtime mesh-config
```

### Move a pod off a host (evict and unevict)

```sh
# Veto, runtime-mask, and stop the pod locally so another host takes over
sudo /usr/lib/systemd/pod-runtime mesh-evict pod-mesh-redis

# Clear the local runtime mask and failed state to restore eligibility
# (the pod stays on its current owner without failing back)
sudo /usr/lib/systemd/pod-runtime mesh-unevict pod-mesh-redis
```

### Stop or start a pod across the whole cluster

```sh
# Stop the pod on all hosts and prevent failover
# (pass the IPv6 address if the unit file is not installed on this host)
sudo /usr/lib/systemd/pod-runtime mesh-notify stop-cluster pod-mesh-redis [2001:db8::30:1]

# Clear the cluster stop and resume election
sudo /usr/lib/systemd/pod-runtime mesh-notify start-cluster pod-mesh-redis [2001:db8::30:1]
```

### Drain a host for maintenance

```sh
# Evacuate all mobile pods from this host while keeping anchor quorum intact
sudo /usr/lib/systemd/pod-runtime mesh-notify drain-node local

# Restore capacity and allow new placements
sudo /usr/lib/systemd/pod-runtime mesh-notify undrain-node local

# Recompute static pod reserves and publish updated capacity without dropping quorum
sudo /usr/lib/systemd/pod-runtime mesh-notify refresh-capacity local
```

### Reload host FRR configuration and firewall rules

```sh
# Re-compose /run/systemd-pod-mesh-frr/frr.conf and validate syntax
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr --test

# Apply FRR configuration changes live inside pod-bgp via frr-reload.py
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr

# Re-populate the ip6tables POD-MESH-BGP TCP/179 allowlist chain
sudo /usr/lib/systemd/pod-runtime mesh-sync-firewall
```

Continue to [docs/clustering-protocol.md](clustering-protocol.md) for the topology maths, BMP control loop, and full `POD_MESH_*` reference, or return to [README.md](../README.md).
