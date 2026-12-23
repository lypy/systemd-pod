# Clustering and automatic pod failover

`systemd-pod` can automatically place and fail over mobile pods across a cluster of three or more hosts. Hosts coordinate over their local FRR BGP daemon (`pod-bgp.service`), with no external database and no persistent cluster state on disk to back up or manage.

Every host runs the same placement rules against its local BGP routing table. Planned moves and host drains hand over immediately once a pod stops, while unexpected host failures wait a short safety window before failing over so a pod never runs on two hosts at once.

For the BGP architecture, scaling design, safety timing budget, and full `POD_MESH_*` reference, see [docs/clustering-protocol.md](clustering-protocol.md).

## Quickstart: 3-node cluster

In a 3-node cluster (`2001:db8::1`, `2001:db8::2`, and `2001:db8::3`), all three hosts act as quorum anchors. The cluster stays active whenever at least two of the three anchors can reach each other.

### 1. Start `pod-bgp.service` with clustering enabled

Configure `pod-bgp.service` on each host with its own IPv6 loopback address (`POD_MESH_SELF_V6`), the identical ordered list of cluster hosts (`POD_MESH_NODES`), and the `mesh-bootstrap` post-start command:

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

Reload `systemd` and restart `pod-bgp.service` on all three hosts. `pod-runtime` automatically configures the FRR mesh peerings, opens TCP port 179 for cluster peers, and starts the local clustering services:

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

Reload `systemd` on each host so the cluster discovers the unit and places it on a host:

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

For scripting and monitoring, `mesh-status --json` outputs the full cluster state as JSON, including waking hosts, anchor grants, and timer safety checks.

## Adding and removing hosts

The first three hosts in `POD_MESH_NODES` are the quorum anchors; every additional host joins as a worker and scales automatically into a multi-tier mesh for larger clusters.

To add two hosts (`2001:db8::4` and `2001:db8::5`), append them to `POD_MESH_NODES` in the exact same order on every host:

```ini
# /etc/systemd/system/pod-bgp.service (example for new Host 4: 2001:db8::4)
[Service]
Environment=POD_MESH_SELF_V6=2001:db8::4
Environment=POD_MESH_NODES=2001:db8::1,2001:db8::2,2001:db8::3,2001:db8::4,2001:db8::5
ExecStartPost=/usr/lib/systemd/pod-runtime mesh-bootstrap
```

Start `pod-bgp.service` on the new hosts. On existing hosts, apply the updated peer list without restarting `pod-bgp.service`:

```sh
sudo systemctl daemon-reload
sudo /usr/lib/systemd/pod-runtime mesh-sync-firewall
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr
```

When retiring a host permanently, if it is not the last entry in `POD_MESH_NODES`, replace its address with `-` (for example `2001:db8::1,2001:db8::2,2001:db8::3,-,2001:db8::5`) and reload existing hosts as above. Leaving a `-` placeholder keeps all remaining hosts at their existing positions in the cluster topology.

## Placement rules and affinity

| Control | How to configure | Cluster behaviour |
| --- | --- | --- |
| Host capacity reserves | Automatic by default, or override with `POD_MESH_RESERVE_MEM_MB` and `POD_MESH_RESERVE_CPU_PCT` on `pod-bgp.service` | Reserves a base OS floor (`1024 MiB` RAM, `50%` CPU) plus the `MemoryMax=` and `CPUQuota=` of all unmasked static `pod-*.service` units before advertising free host capacity |
| Host eligibility | Install `pod-mesh-<name>.service` only on eligible hosts, or run `systemctl mask` on hosts that should not run it | Places the pod only on unmasked, non-vetoed hosts where the unit is installed; pods limited to one or two hosts still run normally whenever two of the three anchor hosts are online |
| Co-location (pod bundles) | Add `BindsTo=pod-mesh-<parent>.service` to a child pod unit | Groups parent and child into a single bundle, sums their `MemoryMax=` and `CPUQuota=`, places them on the same host, and hands over only once every pod in the bundle has stopped |
| Anti-affinity (separation) | Add `Conflicts=pod-mesh-<peer>.service` to a pod unit | Automatically symmetrises the rule so the two pods are never placed on the same host |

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

1. **Idle reservation**: When placed on a host, the pod reserves its memory and CPU without starting its containers. The host advertises the pod's wake addresses over BGP and watches for incoming traffic matching `POD_MESH_WAKE_VIPS` (and `POD_MESH_WAKE_PORTS`, if set).
2. **Traffic wakes the pod**: As soon as matching traffic arrives — from the network or from the host itself — the host starts the pod automatically. You can also wake a sleeping pod manually with `sudo /usr/lib/systemd/pod-runtime mesh-notify wake pod-mesh-<name>`.
3. **Traffic shifts once healthy**: While the pod starts up, the host keeps its temporary wake route advertised. Only after the pod passes its health checks and announces its live routes does the host withdraw the wake route.
4. **Idle exit returns to sleep**: When the application exits with status 0 after an idle timeout, `IdleExitPod=yes` and `Restart=on-failure` stop the pod instead of restarting it. The host returns the pod to sleep and re-arms traffic wake-up. If a sleeping or waking pod is drained, evicted, or stopped instead, it is released immediately so another host can take over.

> **Upstream switches**: If your upstream switches or routers apply BGP route policy, match RFC 8092 Large Community `4294967295:196:10` to prioritise live pod announcements over sleeping wake routes. See [docs/clustering-protocol.md](clustering-protocol.md) for the routing and protocol details.

## Day-2 operations

### Check status and configuration

```sh
# Human-readable cluster table (quorum, hosts, pods, and timer safety status)
sudo /usr/lib/systemd/pod-runtime mesh-status

# Machine-readable JSON output (includes waking state, anchor grants, and timers)
sudo /usr/lib/systemd/pod-runtime mesh-status --json

# Resolved local cluster configuration as JSON
sudo /usr/lib/systemd/pod-runtime mesh-config
```

### Move a pod off a host

`mesh-evict` stops the pod cleanly on the current host, hands ownership over to another eligible host immediately, and runtime-masks the unit locally so it does not restart there.

By default, the evicted host automatically unmasks the pod and becomes eligible again as soon as another host is running the pod and reports it ready (or holds it asleep, if the pod was already sleeping when evicted). The pod stays on its new host and does not fail back automatically. Pass `--sticky` to keep the pod off this host until you manually run `mesh-unevict`.

```sh
# Move the pod off this host (automatically becomes eligible again once a peer takes over)
sudo /usr/lib/systemd/pod-runtime mesh-evict pod-mesh-redis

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

### Drain a host for maintenance and restart `pod-bgp.service`

Draining a host moves all of its mobile pods to peer hosts immediately while keeping the host online for quorum:

```sh
# Move all mobile pods off this host immediately without dropping quorum
sudo /usr/lib/systemd/pod-runtime mesh-notify drain-node local

# Allow mobile pods to be placed on this host again
sudo /usr/lib/systemd/pod-runtime mesh-notify undrain-node local

# Recalculate static pod reserves and publish updated host capacity
sudo /usr/lib/systemd/pod-runtime mesh-notify refresh-capacity local
```

When restarting cluster services:

- **Restarting `pod-bgp.service` (default)**: Run `drain-node local` first so mobile pods hand over immediately, restart `pod-bgp.service`, then run `undrain-node local`. If `pod-bgp.service` restarts without draining, peer hosts wait one failover window (18 seconds by default for up to 99 hosts, or 26 seconds for 100 or more hosts) before taking over its pods.
- **Riding out brief `pod-bgp.service` restarts**: Optionally set `POD_MESH_GRANT_PIN_GRACE_MS` (for example `6000`–`8000` ms) on `pod-bgp.service`. Anchors then briefly hold existing pod ownership across short BGP restarts before triggering failover.
- **Restarting `mesh-bmp.service`**: Restarting `mesh-bmp.service` on its own is hitless and keeps running pods online without interruption.

### Reboot an anchor host

Anchor hosts keep no persistent cluster state on disk, so rebooting, reinstalling, or replacing an anchor requires no special backup or rebuild steps.

After booting, an anchor automatically waits one failover window (18 seconds by default for up to 99 hosts, or 26 seconds for 100 or more hosts) and synchronises with a peer anchor before casting votes. Any pod that relied on the anchor before the reboot will already have stopped or moved on, so reboots cannot trigger duplicate pods.

During rolling anchor maintenance, wait for the rebooted anchor to finish its cooldown and rejoin active pod grants (visible in `mesh-status --json`) before rebooting the next anchor so running pods stay uninterrupted.

### Reload FRR configuration and firewall rules

```sh
# Regenerate the composed FRR configuration and validate its syntax without applying it
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr --test

# Apply FRR configuration changes live inside pod-bgp.service
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr

# Refresh host ip6tables firewall rules for cluster BGP peers (TCP port 179) and sleeping pods
sudo /usr/lib/systemd/pod-runtime mesh-sync-firewall
```

Continue to [docs/clustering-protocol.md](clustering-protocol.md) for the scaling architecture, wire protocol, safety timing budget, and full `POD_MESH_*` reference, or return to [README.md](../README.md).
