# Clustering and automatic pod failover

`systemd-pod` can automatically place and fail over mobile pods across a cluster of three or more hosts. Every host is an equal peer coordinating through its local FRR BGP daemon (`pod-bgp.service`), with no external database and no persistent cluster state on disk to back up or manage.

Each host publishes only factual local metadata over BGP and runs the same deterministic placement rules against its local BGP routing table. Planned moves and host drains hand over cleanly after a short local settle window once a pod stops, while unexpected host failures wait a safety hold-down window before failing over so a pod never runs on two hosts at once.

For the BGP architecture, core switch route reflection, fencing rules, safety timing budget, and full `POD_MESH_*` reference, see [docs/clustering-protocol.md](clustering-protocol.md).

## Quickstart: 3-node cluster

In a 3-node cluster (`2001:db8::1`, `2001:db8::2`, and `2001:db8::3`), all three hosts share flat equal-peer membership. The cluster stays active whenever a strict majority of configured hosts can reach each other (at least 2 of 3 hosts, or 3 of 5 hosts).

### 1. Start `pod-bgp.service` with clustering enabled

Configure `pod-bgp.service` on each host with its own IPv6 loopback address (`POD_MESH_SELF_V6`), the list of cluster hosts (`POD_MESH_NODES`), optional redundant core switch route reflectors (`POD_MESH_ROUTE_REFLECTORS`), and the `mesh-bootstrap` post-start command:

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
# Recommended on dual-homed fabrics: core switch route reflectors (for example cr-00 and cr-01)
Environment=POD_MESH_ROUTE_REFLECTORS=2001:db8::ff00,2001:db8::ff01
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

If your fabric does not run core BGP route reflectors, omit `POD_MESH_ROUTE_REFLECTORS`; `pod-mesh-ctl` automatically peers the hosts directly with each other over the `mesh-peers` peer group.

Reload `systemd` and restart `pod-bgp.service` on all three hosts. `pod-runtime` automatically composes the FRR mesh peering, opens TCP port 179 for cluster peers and route reflectors, and starts the local clustering services:

```sh
sudo systemctl daemon-reload
sudo systemctl restart pod-bgp.service
```

### 2. Deploy a mobile pod unit

Install mobile pod units in `/usr/local/lib/systemd/system/` using the `pod-mesh-` prefix on every host allowed to run the pod. Give each pod a unique IPv6 identifier (`POD_MESH_V6`), resource budgets (`MemoryMax=` and `CPUQuota=`), and optional health checks. Omit `[Install]` because the cluster starts and stops the unit automatically:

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

Reload `systemd` on each host so the cluster discovers the unit, settles, and places it on a host:

```sh
sudo systemctl daemon-reload
```

### 3. Check cluster status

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

For scripting and monitoring, `mesh-status --json` outputs the full cluster state as JSON, including waking hosts, live unicast VIP interlock status (`real_vip`), and timer safety checks (`fencing_safe` and `settle_safe`).

## Adding and removing hosts

Every host in `POD_MESH_NODES` has the same peer role, and quorum requires a strict majority of configured hosts (`2 × live > total`; odd cluster sizes such as 3, 5, or 7 give the best fault tolerance).

To add two hosts (`2001:db8::4` and `2001:db8::5`), add their IPv6 loopbacks to `POD_MESH_NODES` on every host:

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

Existing pods stay pinned on their current owners when new hosts join (no pre-emption). New pods — and existing pods moved with `mesh-evict` or `drain-node` — automatically place onto the least-loaded eligible host, levelling workloads cleanly across the cluster.

When retiring a host permanently, drain it first (`drain-node local`), stop `pod-bgp.service` on the retiring host, remove its address from `POD_MESH_NODES` on the remaining hosts, and run `daemon-reload`, `mesh-sync-firewall`, and `mesh-reload-frr`.

## Placement rules and affinity

| Control | How to configure | Cluster behaviour |
| --- | --- | --- |
| Host capacity reserves | Automatic by default, or override with `POD_MESH_RESERVE_MEM_MB` and `POD_MESH_RESERVE_CPU_PCT` on `pod-bgp.service` | Reserves a base OS floor (`1024 MiB` RAM, `50%` CPU) plus the `MemoryMax=` and `CPUQuota=` of all unmasked static `pod-*.service` units before advertising free host capacity |
| Host eligibility | Install `pod-mesh-<name>.service` only on eligible hosts, or run `systemctl mask` on hosts that should not run it | Places the pod only on unmasked, non-vetoed hosts where the unit is installed; pods limited to one or two hosts still run normally whenever cluster majority quorum holds |
| Co-location (pod bundles) | Add `BindsTo=pod-mesh-<parent>.service` to a child pod unit | Groups parent and child into a single bundle, sums their `MemoryMax=` and `CPUQuota=`, places them on the same host, and hands over once every pod in the bundle has stopped |
| Anti-affinity (separation) | Add `Conflicts=pod-mesh-<peer>.service` to a pod unit | Automatically symmetrises the rule so the two pods are never placed on the same host |
| No pre-emption and auto-levelling | Built in | Keeps running and sleeping pods pinned on their current owner during host joins or static-pod capacity changes, while selecting the host with the highest fractional headroom for new or moved pods |

## On-demand (sleeping) pods

Mobile pods can reserve host capacity and hold cluster ownership without keeping containers running while idle. Configure the unit with `POD_MESH_STARTUP=sleep`, `IdleExitPod=yes`, and `Restart=on-failure`, plus optional `POD_MESH_WAKE_VIPS` (defaults to `<POD_MESH_V6>/128` when omitted) and `POD_MESH_WAKE_PORTS`:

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

How an on-demand pod wakes and sleeps:

1. **Idle reservation**: When placed on a host, the pod reserves its memory, CPU, and anti-affinity without starting its containers. The host installs kernel `table 196` wake routes, advertises `POD_MESH_WAKE_VIPS` over BGP, and watches for incoming traffic matching `POD_MESH_WAKE_VIPS` (and `POD_MESH_WAKE_PORTS`, if set).
2. **Traffic wakes the pod**: As soon as matching traffic arrives — from the network or from the host itself — the host starts the pod automatically while keeping its wake routes armed. You can also wake a sleeping pod manually with `sudo /usr/lib/systemd/pod-runtime mesh-notify wake pod-mesh-<name>`.
3. **Make-before-break shift to live traffic**: The starting container announces its live untagged VIP (`LOCAL_PREF 100`) and passes health probes first. Only after the pod reports ready does the host withdraw the temporary wake route and flush `table 196`.
4. **Make-before-break idle exit**: When the application exits cleanly with status 0 after an idle timeout, `IdleExitPod=yes` and `Restart=on-failure` return the pod directly to sleep on the same host without re-election: the host re-arms `table 196` and the wake VIP first, then stops the container and withdraws the live VIP. If a sleeping or waking pod is drained, evicted, or fenced instead, startup is cancelled immediately, wake routes are flushed, and ownership is withdrawn cleanly so another host can take over.

> **Upstream switches**: If your upstream switches or routers apply BGP route policy, match RFC 8092 Large Community `4294967295:196:10` (`LOCAL_PREF 10`) to prioritise untagged live pod announcements (`LOCAL_PREF 100`) over sleeping wake routes. See [docs/clustering-protocol.md](clustering-protocol.md) for the routing and protocol details.

## Day-2 operations

### Check status and configuration

```sh
# Human-readable cluster table (quorum, hosts, pods, and timer safety status)
sudo /usr/lib/systemd/pod-runtime mesh-status

# Machine-readable JSON output (includes waking state, real VIP interlock, and timers)
sudo /usr/lib/systemd/pod-runtime mesh-status --json

# Resolved local cluster configuration as JSON
sudo /usr/lib/systemd/pod-runtime mesh-config
```

### Move a pod off a host

`mesh-evict` flushes any wake routes, stops the pod cleanly on the current host (cancelling mid-wake startup if needed), runtime-masks the unit locally, and withdraws ownership so another eligible host takes over after the local settle window (`2 s` by default).

Auto-unevict behaviour depends on the eviction reason:

- **Voluntary eviction (`--reason voluntary`, default)**: automatically unmasks the pod and clears the local veto as soon as another live host owns the pod (whether running, ready, or sleeping). The pod stays on its new host and does not fail back automatically.
- **Health eviction (`--reason health`)**: used automatically by `mesh-stepdown@` and `mesh-health@` when health probes fail or the unit hits its restart limit. Automatically unmasks the local host only once another live host runs the pod and reports it `READY`, preventing broken active or sleeping pods from bouncing across hosts.
- **Sticky eviction (`--sticky`)**: keeps the pod off this host until you manually run `mesh-unevict`.

```sh
# Move the pod off this host (auto-unevicts once a peer takes ownership)
sudo /usr/lib/systemd/pod-runtime mesh-evict pod-mesh-redis

# Evict after a health failure (auto-unevicts only once a peer reports READY)
sudo /usr/lib/systemd/pod-runtime mesh-evict --reason health pod-mesh-redis

# Move the pod off this host and keep it barred until you run mesh-unevict
sudo /usr/lib/systemd/pod-runtime mesh-evict --sticky pod-mesh-redis

# Re-enable this host for future failovers and clear any local veto or failed state
# (leaves the pod running on its current host)
sudo /usr/lib/systemd/pod-runtime mesh-unevict pod-mesh-redis
```

### Stop or start a pod across the cluster

Use `stop-cluster` to stop a mobile pod everywhere and prevent failover, and `start-cluster` to resume automatic placement. Include the pod's IPv6 address only if the unit file is not installed on the host where you run the command:

```sh
# Stop the pod on all hosts and prevent failover
sudo /usr/lib/systemd/pod-runtime mesh-notify stop-cluster pod-mesh-redis [2001:db8::30:1]

# Clear the cluster-wide stop and resume automatic placement
sudo /usr/lib/systemd/pod-runtime mesh-notify start-cluster pod-mesh-redis [2001:db8::30:1]
```

### Drain a host for maintenance and restart cluster services

Draining a host stops and moves all of its mobile pods (including sleeping and waking pods) to peer hosts cleanly while keeping the host visible for majority quorum:

```sh
# Move all mobile pods off this host cleanly without dropping quorum
sudo /usr/lib/systemd/pod-runtime mesh-notify drain-node local

# Allow mobile pods to be placed on this host again
sudo /usr/lib/systemd/pod-runtime mesh-notify undrain-node local

# Recalculate static pod reserves and publish updated host capacity
sudo /usr/lib/systemd/pod-runtime mesh-notify refresh-capacity local
```

When restarting cluster services:

- **Restarting `pod-bgp.service`**: Run `drain-node local` first so mobile pods hand over cleanly (within the `2 s` default settle window), restart `pod-bgp.service`, then run `undrain-node local`. If `pod-bgp.service` stops without draining, peer hosts wait one takeover hold-down window (`24 s` by default) plus the settle window before taking over its pods.
- **Restarting `mesh-bmp.service`**: A clean planned restart (`systemctl restart mesh-bmp.service`) is hitless and keeps running pods online without interruption; while `mesh-bmp.service` restarts, any running container's live BGP VIP continues protecting it from premature failover. If `mesh-bmp.service` hangs or crashes abnormally, `systemd` `WatchdogSec` (`6 s` by default) triggers `mesh-fence-watchdog` to fence local mobile pods and flush wake routes safely inside the failover window.

### Reboot a host

Cluster hosts keep no persistent cluster state on disk, so rebooting, reinstalling, or replacing any host requires no backup or manual state rebuild.

During rolling host maintenance, drain one host at a time (`drain-node local`), reboot it, confirm it has rejoined quorum in `mesh-status`, and run `undrain-node local` before moving to the next host so majority quorum stays active throughout.

### Reload FRR configuration and firewall rules

```sh
# Regenerate the composed FRR configuration and validate its syntax without applying it
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr --test

# Apply FRR configuration changes live inside pod-bgp.service
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr

# Refresh host ip6tables firewall rules for cluster BGP peers (TCP port 179) and sleeping pods
sudo /usr/lib/systemd/pod-runtime mesh-sync-firewall
```

Continue to [docs/clustering-protocol.md](clustering-protocol.md) for the route-reflection architecture, wire protocol, safety timing inequalities, and full `POD_MESH_*` reference, or return to [README.md](../README.md).
