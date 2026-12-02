# systemd-pod

This repository implements an OCI-compatible, [rkt](https://github.com/rkt)-style pod runtime directly on top of `systemd` and `systemd-nspawn` (`systemd` 252+).

Images live sym linked under `/var/lib/machines` with a CAS under `/var/lib/machines/.store/<image>_<version>` as read-only directory trees. Image configuration is stored in extended attributes on the directory inode in the CAS.

## Installation

The repository contains three files for the host:

* `host/usr/lib/systemd/pod-runtime` manages image import, sealing, garbage collection, command-line compilation, pod lifecycle, and in-container helper actions (stage 0).
* `host/usr/lib/systemd/pod-mesh-ctl` is a Python 3 standard-library helper for optional MP-BGP SAFI 133 deterministic clustering.
* `host/etc/systemd/system/pod-.service.d/10-defaults.conf` applies unit settings (`Type=notify`, `Slice=machine.slice`, `Delegate=yes`, `KillMode=mixed`, `PrivateIPC=yes`, `PrivateMounts=yes`, `RuntimeDirectory=pods/%N`, `Environment=POD_NAME=%N`, and silent `UnregisterMachine` `ExecStartPre=`/`ExecStopPost=` hooks) to every `pod-*.service` unit.

Install the host packages and copy all three files into place (`python3` is required only when using the mesh subcommands):

```sh
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  systemd-container attr e2fsprogs skopeo umoci jq

sudo install -m 0755 host/usr/lib/systemd/pod-runtime /usr/lib/systemd/pod-runtime
sudo install -m 0755 host/usr/lib/systemd/pod-mesh-ctl /usr/lib/systemd/pod-mesh-ctl
sudo install -d -m 0755 /etc/systemd/system/pod-.service.d
sudo install -m 0644 host/etc/systemd/system/pod-.service.d/10-defaults.conf \
  /etc/systemd/system/pod-.service.d/10-defaults.conf
sudo systemctl daemon-reload

```

Reserve the `pod-*.service` unit prefix on the host for container pods so that unrelated host services or timers do not inherit `10-defaults.conf`.

## Downloading and building images

`pod-runtime` runs application images imported from OCI registries or sealed from local root filesystem directories. Each sealed image consists of a root filesystem directory in `/var/lib/machines/.store/` and extended attributes holding its unit directives, environment variables, version tag, and origin URL.

### Building the Stage 1 image

Default stage 1 uses a debian minbase directory tree built with `debootstrap` and sealed with `pod-runtime seal`. On pod startup, `pod-runtime start` configures the state of the stage.

```sh
STAGE_ROOT="$(mktemp -d)"

sudo debootstrap \
  --variant=minbase \
  --include=systemd,systemd-sysv,dbus,iproute2 \
  bookworm "${STAGE_ROOT}" http://deb.debian.org/debian

sudo /usr/lib/systemd/pod-runtime seal "${STAGE_ROOT}" stage1-debian

```

When `--stage1=` (`pod.stage1`) is omitted, `pod-runtime start` resolves `stage1-default`, `stage1-debian`, or the latest versioned `stage1-<arch>-*` directory in `/var/lib/machines/`.

### Importing OCI images

`pod-runtime import` fetches Docker and OCI images with `skopeo`, unpacks the root filesystem with `umoci`, and seals the directory with the OCI metadata:

```sh
sudo /usr/lib/systemd/pod-runtime import \
  docker://docker.io/library/redis:7-alpine redis-alpine

sudo /usr/lib/systemd/pod-runtime import \
  docker://docker.io/nginxinc/nginx-unprivileged:alpine nginx-unpriv-alpine

```

Supported flags for `pod-runtime import`: `--arch=<arch>`, `--os=<os>`, `--variant=<variant>`, `--creds=<user:pass>`, `--tls-verify=<bool>`, and `--version=<ver>`.

### Sealing a local root filesystem

`pod-runtime seal` converts a local root filesystem directory into a read-only `/var/lib/machines/.store/<image>_<version>` with metadata and updates the `/var/lib/machines/<name>` symlink:

```sh
sudo /usr/lib/systemd/pod-runtime seal "${TMP_ROOT}" test-ping \
  --exec="/bin/ping -c 4 127.0.0.1" \
  --version=v1

```

## Interacting with the local image store

```sh
# Simple images list
sudo machinectl list-images
```

`pod-runtime` provides subcommands to inspect image attributes, list image versions, and remove unused images from `/var/lib/machines/.store/`:

```sh
# Display resolved store path, mount status, version, origin URL, and unit attributes
sudo /usr/lib/systemd/pod-runtime inspect redis-alpine

# List active, pinned, and unused store versions
sudo /usr/lib/systemd/pod-runtime gc --status

# Preview unreferenced image versions that would be removed
sudo /usr/lib/systemd/pod-runtime gc --dry-run

# Remove unreferenced image versions
sudo /usr/lib/systemd/pod-runtime gc

```

## Running pods

Pods can be launched from the command line as transient units with `systemd-run` and `pod-runtime execute`, or defined as persistent `.service` units.

### Transient pods

`pod-runtime execute` translates command-line flags into `systemd-run` arguments (`--collect`, `-p PrivateNetwork=yes` when requested, `-p SetCredential=...`, and `/usr/lib/systemd/pod-runtime start`):

```sh
# Run a single image with its sealed defaults on the host network
sudo systemd-run -u pod-ping $(/usr/lib/systemd/pod-runtime execute test-ping)

# Run multiple images in a shared private network namespace
sudo systemd-run -u pod-stack $(/usr/lib/systemd/pod-runtime execute \
  -n postgres-alpine redis-alpine api-v2 nginx-alpine)

# Run a multi-container pod with a shared volume, startup ordering, and a command override
sudo systemd-run -u pod-webstack $(/usr/lib/systemd/pod-runtime execute \
  -n \
  --volume=run,kind=empty,mode=0775 \
  redis=redis-alpine --mount=volume=run,target=/run/redis --memory=128M \
    -- /usr/local/bin/docker-entrypoint.sh redis-server --port 6380 --- \
  nginx=nginx-unpriv-alpine --after=redis --mount=volume=run,target=/run/redis --memory=128M)

# Run a pod in a private network namespace with an 802.1Q VLAN interface
sudo systemd-run -u pod-vlan-ping $(/usr/lib/systemd/pod-runtime execute \
  --dns=1.1.1.1,8.8.8.8 \
  --net=vlan100:ifname=eth0,master=enp1s0,kind=vlan,vlan_id=100,addr=192.0.2.10/24,gw=192.0.2.1 \
  ping=test-ping -- /bin/ping 192.0.2.1)

```

### Persistent unit files

As of 252 the means of parameterising containers is by overloading SetCredentials. Persistent pods are standard `systemd` unit files named `pod-<name>.service`. Each `pod.app.<app>` credential places the image name on line 1 and `[Unit]` and `[Service]` INI overrides on subsequent lines:

```ini
[Unit]
Description=FRR BGP routing pod
After=network-online.target
Wants=network-online.target

[Service]
Restart=always
RestartSec=2s
PrivateNetwork=no

SetCredential=pod.stage1:stage1-amd64-v3
SetCredential=pod.caps:CAP_NET_ADMIN,CAP_NET_RAW,CAP_NET_BIND_SERVICE,CAP_SYS_ADMIN
SetCredential=vol.run:mode=0775,uid=106,gid=107
SetCredential=host.bind.conf:src=/etc/frr,dst=/vol/conf,ro=true
SetCredential=pod.app.zebra:frr-amd64-v3\n[Service]\nExecStart=\nExecStart=/usr/lib/frr/zebra -A 127.0.0.1 -f /dev/null\nBindPaths=/vol/run:/run/frr\nBindReadOnlyPaths=/vol/conf:/etc/frr
SetCredential=pod.app.bgpd:frr-amd64-v3\n[Unit]\nAfter=zebra.service\n[Service]\nExecStart=\nExecStart=/usr/lib/frr/bgpd -A 127.0.0.1 -f /dev/null\nBindPaths=/vol/run:/run/frr\nBindReadOnlyPaths=/vol/conf:/etc/frr

ExecStart=/usr/lib/systemd/pod-runtime start

[Install]
WantedBy=multi-user.target

```

## Pod inspection and management

Running pods register with `systemd-machined` under their unit name (`pod-<name>`) and integrate with `machinectl`, `systemctl`, and `systemd-run`:

```sh
# List running pods
machinectl list

# Check pod service status on the host
sudo systemctl status pod-bgp.service

# Open an interactive shell inside a specific Stage 2 container
sudo machinectl shell bgpd@pod-bgp

# Open an interactive shell on a single-application pod
sudo machinectl shell pod-ping

# Open an interactive shell inside the Stage 1 supervisor
sudo machinectl shell stage1@pod-bgp

# Execute a non-interactive command inside a running Stage 2 container
sudo systemd-run -M pod-bgp -q --collect --pipe --wait \
  pod-exec bgpd vtysh -c "show bgp summary"

# Stop a running pod
sudo systemctl stop pod-bgp.service

```

## Options for pod-runtime execute

`pod-runtime execute` accepts pod-level options and application blocks separated by `---`.

| Flag | Default | Scope | Description |
| --- | --- | --- | --- |
| `--net=host` | `host` | Pod | Use the host network namespace |
| `--net=private`, `-n` | `false` | Pod | Allocate a private network namespace (`-p PrivateNetwork=yes`) |
| `--net=<id>:<k=v,...>` | none | Pod | Allocate a private network namespace and configure interface `net.if.<id>` |
| `--dns=<ip1,ip2>` | host `/etc/resolv.conf` | Pod | Set DNS servers via `net.dns` |
| `--sysctl=<k=v,...>` | none | Pod | Allocate a private network namespace and set kernel sysctls via `net.sysctl` (repeatable) |
| `--hostname=<name>` | pod `INVOCATION_ID` | Pod | Set Stage 1 hostname via `pod.hostname` |
| `--stage1=<image>` | auto-resolved `stage1-*` | Pod | Select Stage 1 image via `pod.stage1` |
| `--caps=<cap1,cap2>` | standard nspawn set | Pod | Set bounding capability set for the pod via `pod.caps` |
| `--journal=<k=v,...>` | `64M` max, `8M` file | Pod | Append native `journald.conf(5)` `[Journal]` settings via `pod.journal` (repeatable; `90-volatile.conf` locks `Storage=volatile`) |
| `--volume=<name>,kind=empty[,mode=...,uid=...,gid=...]` | `mode=0755,uid=0,gid=0` | Pod | Create an empty shared tmpfs volume at `/vol/<name>` via `vol.<name>` |
| `--volume=<name>,kind=host,source=<path>[,target=...,ro=true]` | `target=/vol/<name>,ro=false` | Pod | Bind-mount a host directory into the pod via `host.bind.<name>` |
| `<image>` or `<app>=<image>` | none | App | Start a Stage 2 application block |
| `--name=<app>` | derived from `<image>` | App | Set or override the Stage 2 application name |
| `--exec=<cmd>` or `-- <cmd> <args...>` | image `user.pod.unit` | App | Override `ExecStart=` for the application |
| `--mount=volume=<name>,target=<dst>[,ro=true]` | `ro` from volume | App | Mount a declared pod volume into the application root filesystem |
| `--bind=<src>:<dst>`, `--bind-ro=<src>:<dst>` | none | App | Add a read-write or read-only bind path to the application |
| `--after=<app>`, `--before=<app>`, `--requires=<app>` | none | App | Add `[Unit]` ordering or dependency directives between applications |
| `--memory=`, `--memory-high=`, `--no-swap`, `--oom-policy=` | none | App | Set `MemoryMax=`, `MemoryHigh=`, `MemorySwapMax=0`, or `OOMPolicy=` on the application |
| `--cpu=`, `--tasks=` | none | App | Set `CPUQuota=` or `TasksMax=` on the application |
| `--user=`, `--group=`, `--working-dir=` | image `user.pod.unit` | App | Override `User=`, `Group=`, or `WorkingDirectory=` |
| `--read-only` | writable overlay | App | Mount the Stage 2 root filesystem read-only (`ProtectSystem=strict`, `ProtectHome=read-only`, `TemporaryFileSystem=/tmp:mode=1777`) |
| `--fail-pod` | Stage 1 restarts app | App | Propagate Stage 2 exit failure to the host pod unit (`Restart=no`, `FailureAction=exit`, `FailureActionExitStatus=1`) |
| `--app-caps=<cap1,cap2|none>` | pod capability set | App | Set `CapabilityBoundingSet=` and `AmbientCapabilities=` (auto-enabling `CAP_SETPCAP` in Stage 1; `none` clears both) |
| `--env=<KEY=VAL>` | image `user.pod.env` | App | Add an `Environment=` assignment |
| `--directive=<[Unit.|Service.]Key=Value>` | none | App | Append a native `[Service]` (default) or `[Unit]` (`Unit.` prefix) directive |
| `---` | none | Delimiter | Close the current application block

## Deterministic clustering with MP-BGP SAFI 133

`pod-runtime` exposes optional cluster-scheduling subcommands (`mesh-bootstrap`, `mesh-speak`, `mesh-bmp`, `mesh-notify`, `mesh-evict`, `mesh-unevict`, `mesh-health`, `mesh-config`, `mesh-status`, `mesh-compose-frr`, `mesh-reload-frr`, and `mesh-sync-firewall`) that delegate directly to `/usr/lib/systemd/pod-mesh-ctl`. Every node runs a deterministic state-machine solver over shared MP-BGP IPv6 FlowSpec (SAFI 133) state exchanged with FRR `bgpd`, keeping placement consistent across the cluster without an external consensus daemon.

### Unit-native configuration (`pod-bgp.service`)

By default, `pod-mesh-ctl` reads cluster settings directly from `Environment=` directives on `pod-bgp.service` (or `POD_MESH_BGP_POD`) and its `.service.d/*.conf` drop-ins across `/etc/systemd/system`, `/run/systemd/system`, and `/usr/local/lib/systemd/system`. Both `POD_MESH_SELF_V6` and a comma/whitespace-separated `POD_MESH_ANCHORS` list are required:

```ini
[Service]
Environment=POD_MESH_SELF_V6=2001:db8::1
Environment=POD_MESH_ANCHORS=2001:db8::1,2001:db8::2,2001:db8::3
Environment=POD_MESH_LOCAL_SPEAKER_V6=fd00::2
```

Supported optional `Environment=` overrides on `pod-bgp.service`:

* Topology and peering role: `POD_MESH_ROLE` (`anchor` when `POD_MESH_SELF_V6` is in `POD_MESH_ANCHORS`, else `spoke`) and `POD_MESH_SPOKES` (comma/whitespace-separated discrete spoke loopbacks). Anchors form discrete eBGP hub-to-hub (`mesh-hubs`) and hub-to-spoke (`mesh-spokes`, 1-hop AS-path filtered) sessions; spokes peer exclusively with `POD_MESH_ANCHORS` (`mesh-hubs`).
* Speaker, FRR composition, and daemon wiring: `POD_MESH_LOCAL_ASN` (unset by default, auto-mirroring FRR's 4-byte ASN from its BGP `OPEN` for zero-config iBGP), `POD_MESH_LOCAL_SPEAKER_V6` (`fd00::2`), `POD_MESH_LOCAL_SPEAKER_PORT` (`1791`), `POD_MESH_BMP_LISTEN` (`127.0.0.1:1790`), `POD_MESH_BGP_POD` (`pod-bgp`), `POD_MESH_FRR_BASE_DIR` (defaults to `SetCredential=host.bind.conf:src=<path>` on `pod-bgp.service` or `/etc/frr`), and global fallback `POD_MESH_PRE_WITHDRAW_HOOK` (empty by default).
* Explicit reserve overrides: `POD_MESH_RESERVE_MEM_MB` and `POD_MESH_RESERVE_CPU_PCT` (unset by default; when unset, reserves are computed dynamically from static `pod-*.service` units).
* Timing overrides (defaulting to the Lean-verified production profile): `POD_MESH_LEASE_MS` (`12000`), `POD_MESH_FENCE_STOP_MS` (`5000`), `POD_MESH_INTENT_MS` (`1500`), `POD_MESH_TAKEOVER_HOLD_MS` (`26000`), `POD_MESH_GR_RESTART_SEC` (`15`), `POD_MESH_GR_STALEPATH_SEC` (`20`), `POD_MESH_BGP_KEEPALIVE_SEC` (`2`), `POD_MESH_BGP_HOLD_SEC` (`6`), `POD_MESH_HEALTH_INTERVAL_MS` (`5000`), `POD_MESH_HEALTH_STARTUP_GRACE_MS` (`45000`), and `POD_MESH_HEALTH_FAIL_THRESHOLD` (`3`).

For external tooling or legacy setups, setting `POD_MESH_CONFIG=/path/to/pod-mesh.json` loads JSON configuration directly (with `/etc/systemd/pod-mesh.json` also supported as a rolling-upgrade fallback when `POD_MESH_SELF_V6` / `POD_MESH_ANCHORS` are not set on `pod-bgp.service`). Run `pod-runtime mesh-config` (or `pod-mesh-ctl config`) to inspect the resolved configuration JSON.

### Dynamic static-pod reserve deduction

When `POD_MESH_RESERVE_MEM_MB` / `POD_MESH_RESERVE_CPU_PCT` are not explicitly pinned, `host_allocatable_resources()` starts from a Stage 0 / base OS floor (`STAGE0_FLOOR_MEM_16M=64` = `1024 MiB`, `STAGE0_FLOOR_CPU_PCT=50` = `50%` CPU) and adds the effective `MemoryMax=` (falling back to `MemoryHigh=`) and `CPUQuota=` of every unmasked `pod-*.service` unit and its `.service.d/*.conf` drop-ins (excluding `pod-mesh-*` units and `infinity` limits). Converting a static pod to `pod-mesh-*` or masking it automatically releases its reserved capacity; `pod-runtime mesh-notify refresh-capacity local` pushes updated `HOST_CAPACITY` (`svc=0`) using announce-before-withdraw without dropping quorum.

### Ephemeral runtime units and sockets

When `POD_MESH_ANCHORS` is set in the environment of `pod-bgp.service`, `pod-runtime start` automatically composes `/run/systemd-pod-mesh-frr/frr.conf` via `pod-mesh-ctl compose-frr` (substituting the `/vol/conf` bind mount with the composed FRR config containing discrete `mesh-local`, `mesh-hubs`, and `mesh-spokes` peering, `bmp targets pod-mesh`, and `ipv6 flowspec` policies) and injects `-M bmp` into `bgpd`'s Stage 2 `ExecStart=`. `pod-runtime mesh-bootstrap` is normally invoked via `ExecStartPost=` on `pod-bgp.service`. It prepares `/run/systemd-pod-mesh/{stopped,vetoed,ready,claiming}`, adds `local <local_speaker_v6>/128 dev lo` (default `fd00::2/128`) in the `local` routing table, synchronizes the `ip6tables` `POD-MESH-BGP` TCP/179 allowlist chain for configured peers (`mesh-sync-firewall`), reloads `systemd`, and starts the persistent reconciler and socket listeners generated under `/run/systemd/system/` (decoupled from `BindsTo=pod-bgp.service` so `pod-bgp` restarts inside `lease_ms` and `gr_restart_sec` are hitless):

* `mesh-quorum.target`: held active while strict majority anchor quorum holds (`2 * live_anchors > len(anchors)`) and for `lease_ms` (`12 s` monotonic lease) after quorum loss before fencing local pods within `fence_stop_ms` (`5 s`).
* `mesh-elect@.target`: per-pod winner target (`BindsTo=mesh-quorum.target`, `After=mesh-quorum.target`, `Upholds=%i.service`).
* `mesh-ready@.target`: cluster-wide Stage 2 readiness indicator active while quorum holds and `state=2` (`READY`) is advertised without `state=3` (`STOPPED`).
* `mesh-health@.service`: per-pod Stage 2 readiness/liveness probe (`pod-runtime mesh-health %i`) gating `ready` (`state=2`) on built-in Stage 0 probes (`POD_MESH_HEALTH_APPS`, `POD_MESH_HEALTH_BGP_AFI`, `POD_MESH_HEALTH_BGP_PEERS`) and/or `POD_MESH_HEALTH_CMD`, triggering `mesh-evict` after `health_fail_threshold` consecutive failures or `health_startup_grace_ms` expiry.
* `mesh-stepdown@.service`: oneshot failure handler (`pod-runtime mesh-evict %i`) wired via `OnFailure=` so start-limit or runtime failures withdraw `ELIGIBLE` and publish `VETOED`.
* `pod-mesh-.service.d/10-mesh.conf`: drop-in (`BindsTo=mesh-elect@%N.target`, `After=mesh-elect@%N.target`, `Wants=mesh-health@%N.service`, `OnFailure=mesh-stepdown@%N.service`) emitting `announce` (`OWNED_RUNNING=6`) on start and `unready`, an `ExecStopPost=` hook that runs per-pod `POD_MESH_PRE_WITHDRAW_HOOK` (falling back to global `pre_withdraw_hook` if configured) with `"%N" --on-stop`, and `withdraw` on stop.
* `mesh-bmp.socket` and `mesh-bmp.service`: persistent `Accept=no` BMP consumer and monotonic-lease reconciler on `bmp_listen` (default `127.0.0.1:1790`), filtering `KEEPALIVE`s via zero-copy `memoryview`, coalescing bursts within `350 ms`, and waking on exact timer deadlines even if `bgpd` is temporarily disconnected.
* `mesh-node.socket` and `mesh-node@.service`: socket-activated local SAFI 133 BGP speaker on `[<local_speaker_v6>]:<local_speaker_port>` (default `[fd00::2]:1791`, `FreeBind=yes`, `Accept=yes`), parsing FRR's incoming BGP `OPEN` (including RFC 6793 4-byte ASN Capability 65 and RFC 9072 extended optional parameters) to auto-mirror FRR's 4-byte ASN as an iBGP speaker (empty `AS_PATH` + `LOCAL_PREF=100`, `AS_TRANS=23456` in header when >65535), negotiating RFC 4724 Graceful Restart (Capability 64), and sending an SAFI 133 End-of-RIB (`MP_UNREACH_NLRI`) after replaying `/run/systemd-pod-mesh/` markers (`drained`, `stopped/`, `vetoed/`, `ready/`, `claiming/`), local `ELIGIBLE`/`VETOED` pod states, and active `pod-mesh-*.service` ownership.

### Mobile pod unit conventions

Mesh-scheduled pod units are named `pod-mesh-<name>.service` and installed in `/usr/local/lib/systemd/system/` so `systemctl mask --runtime` overrides them cleanly. Each unit defines:

* `Environment=POD_MESH_V6=<ipv6>` (used as the FlowSpec destination prefix for that pod).
* Optional per-pod `Environment=POD_MESH_PRE_WITHDRAW_HOOK=<executable>` (for example, pre-withdraw state replication on stateful pods, omitted on stateless pods).
* Optional Stage 2 health probe environment overrides: `POD_MESH_HEALTH_APPS` (comma/whitespace-separated Stage 2 units checked via `systemctl -M <pod> is-active --quiet`), `POD_MESH_HEALTH_BGP_AFI` (`ipv4` or `ipv6`), `POD_MESH_HEALTH_BGP_PEERS` (comma/whitespace-separated BGP peer filter), `POD_MESH_HEALTH_CMD`, `POD_MESH_HEALTH_INTERVAL_MS`, `POD_MESH_HEALTH_STARTUP_GRACE_MS`, and `POD_MESH_HEALTH_FAIL_THRESHOLD`.
* Host-level `MemoryMax=`, `CPUQuota=`, and `CPUWeight=` directives parsed by the solver.
* Optional `BindsTo=pod-mesh-<other>.service` (atomic co-location bundles whose memory/CPU are summed before placement) and `Conflicts=pod-mesh-<other>.service` (symmetrised anti-affinity across bundles).
* No `[Install]` section, because `mesh-elect@pod-mesh-<name>.target` (`Upholds=`) drives activation.

### SAFI 133 record semantics and placement order

Every node encodes cluster state into IPv6 FlowSpec NLRIs keyed by destination prefix, source host prefix, `svc`, and `state`:

* `svc=0`, `state=2`: host allocatable memory (in `16 MiB` blocks) and CPU percentage computed from `/proc/meminfo` and CPU count minus explicit or dynamically derived static-pod reserves.
* `svc=1`, `state=1` (`ELIGIBLE`): positive eligibility advertised by hosts where the pod unit is installed, unmasked, and non-failed.
* `svc=1`, `state=2` (`READY`): Stage 2 dataplane readiness advertised by the owner while `mesh-health` passes.
* `svc=1`, `state=3` (`STOPPED`): administrative cluster-wide stop preventing election and dropping readiness everywhere.
* `svc=1`, `state=4` (`VETOED`): local-mask, failed-unit, or eviction veto triggering `0 ms` graceful failover.
* `svc=1`, `state=5` (`CLAIM_INTENT`): two-phase pre-start intent held for `intent_ms` (`1.5 s`) so concurrent in-partition claimants break ties deterministically by smallest `int(IPv6Address)` before starting any pod.
* `svc=1`, `state=6` (`OWNED_RUNNING`): active Stage 1/2 ownership; ungraceful disappearance triggers a `takeover_hold_ms` (`26 s`) peer hold-down timer so the departing owner fences strictly before takeover.

Unplaced atomic bundles (sorted by descending `CPUWeight`, then bundle ID) pick an explicitly `ELIGIBLE`, unvetoed, conflict-free host with sufficient remaining bundle memory and CPU using exact cross-multiplied integer arithmetic on `HostState` (`(rem_mem/max_mem + rem_cpu/max_cpu)`, `rem_mem`, `rem_cpu`, `int(addr)`).

### Mesh CLI command reference

`mesh-status` marshals cluster state purely from the local FRR SAFI 133 BGP RIB (`show bgp ipv6 unicast json` and `show bgp ipv6 flowspec detail json`) plus configured offline `anchors`/`spokes`—reporting quorum, every host's role (`anchor`/`spoke`), status (`ready`/`drained`/`offline`), and allocatable memory/CPU, and every observed `pod_v6` with its owner, phase (`no-quorum`, `stopped`, `draining`, `ready`, `running`, `claiming`, or `unowned`), eligible hosts, and vetoed hosts. `mesh-speak` and `mesh-bmp` are internal systemd socket handlers invoked by `mesh-node@.service` and `mesh-bmp.service`.

```sh
# Bootstrap ephemeral /run/systemd/system/ mesh units, loopback route, and sockets
sudo /usr/lib/systemd/pod-runtime mesh-bootstrap

# Inspect cluster quorum, host roles/allocatable capacity, and pure SAFI 133 pod ownership/eligibility
sudo /usr/lib/systemd/pod-runtime mesh-status
sudo /usr/lib/systemd/pod-runtime mesh-status --json

# Compose runtime FRR config, test or reload inside bgpd, and sync POD-MESH-BGP ip6tables chain
sudo /usr/lib/systemd/pod-runtime mesh-compose-frr [--src <dir>] [--dst <dir>]
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr [--test]
sudo /usr/lib/systemd/pod-runtime mesh-sync-firewall

# Print resolved mesh configuration JSON (from pod-bgp.service or POD_MESH_CONFIG)
sudo /usr/lib/systemd/pod-runtime mesh-config

# Veto, runtime-mask, and stop a mesh pod on the local host so another node elects it
sudo /usr/lib/systemd/pod-runtime mesh-evict pod-mesh-a0

# Clear the local runtime mask, reset failed state, and restore positive eligibility
sudo /usr/lib/systemd/pod-runtime mesh-unevict pod-mesh-a0

# Stop or start a mesh pod across the entire cluster (pass explicit IPv6 before unit rollout)
sudo /usr/lib/systemd/pod-runtime mesh-notify stop-cluster pod-mesh-a0 [ipv6]
sudo /usr/lib/systemd/pod-runtime mesh-notify start-cluster pod-mesh-a0 [ipv6]

# Recompute static-pod reserves and refresh HOST_CAPACITY announce-before-withdraw
sudo /usr/lib/systemd/pod-runtime mesh-notify refresh-capacity local

# Drain or undrain the local host by withdrawing or restoring its svc=0 capacity record
sudo /usr/lib/systemd/pod-runtime mesh-notify drain-node local
sudo /usr/lib/systemd/pod-runtime mesh-notify undrain-node local

# Run the Stage 2 readiness/liveness probe loop for a mesh pod (normally invoked by mesh-health@.service)
sudo /usr/lib/systemd/pod-runtime mesh-health pod-mesh-a0
```

## Logging

Each pod runs an inner `systemd-journald` instance configured for volatile storage under `/run/log/journal` (`Storage=volatile`, `RuntimeMaxUse=64M`, `RuntimeMaxFileSize=8M`).

### Accessing logs via journalctl

To read the logs of a running pod, pass the pod's machine name to `journalctl -M`:

```sh
$ machinectl list
MACHINE CLASS     SERVICE        OS     VERSION ADDRESSES
pod-bgp container systemd-nspawn debian 12      -

1 machines listed.

```

Retrieve all logs for the pod or filter by a specific Stage 2 service unit:

```sh
# All logs in the pod
sudo journalctl -M pod-bgp

# Logs for a single Stage 2 application
sudo journalctl -M pod-bgp -u bgpd.service -f
sudo journalctl -M pod-bgp -u zebra.service -f

```

### Applications writing to /dev/stdout and /dev/stderr

Some OCI images (for example, `nginx` or `httpd`) open `/dev/stdout` or `/dev/stderr` by path, which fails with `ENXIO` when standard output is connected to a `journald` stream socket. During `pod-runtime seal` and `pod-runtime import`, `pod-runtime` detects symlinks or configuration references to `/dev/stdout` and `/dev/stderr` and enables `pod-stdio@%N.service` in `user.pod.unit`, providing a per-application FIFO bridge to `systemd-journald` tagged with `POD_UNIT=<pod>`.
