# systemd-pod

This repository implements an OCI-compatible, [rkt](https://github.com/rkt)-style pod runtime directly on top of `systemd` and `systemd-nspawn` (`systemd` 252+).

Images live symlinked under `/var/lib/machines` with a CAS under `/var/lib/machines/.store/<image>_<version>` as read-only directory trees. Image configuration is stored in extended attributes on the directory inode in the CAS.

```mermaid
flowchart LR
    CAS["Image CAS<br/>/var/lib/machines/.store/<br/>user.pod.* xattrs"]

    subgraph Pod["Pod Lifecycle"]
        direction TB
        S0["Stage 0: Host systemd<br/>pod-*.service + pod-runtime execute"]
        S1["Stage 1: systemd-nspawn (PID 1)<br/>Shared pod namespaces + optional UserNS="]
        S2["Stage 2: In-pod systemd<br/>&lt;app&gt;.service + RootDirectory= + Security="]
        S0 -->|"boots supervisor"| S1
        S1 -->|"supervises apps"| S2
    end

    CAS -->|"resolves metadata"| S0
    CAS -->|"stage1 rootfs"| S1
    CAS -->|"app lowerdir"| S2
```

## Installation

`systemd-pod` ships three host components:

* `/usr/lib/systemd/pod-runtime` manages image bootstrap, import, sealing, garbage collection, command-line compilation, pod lifecycle, and in-container helper actions (stage 0).
* `/usr/lib/systemd/pod-mesh-ctl` is a Python 3 standard-library helper for optional MP-BGP SAFI 133 deterministic clustering.
* `10-defaults.conf` applies unit settings (`Type=notify`, `Slice=machine.slice`, `Delegate=yes`, `KillMode=mixed`, `PrivateIPC=yes`, `PrivateMounts=yes`, `RuntimeDirectory=pods/%N`, `Environment=POD_NAME=%N`, and silent `UnregisterMachine` `ExecStartPre=`/`ExecStopPost=` hooks) to every `pod-*.service` unit.

Packaged installations place `10-defaults.conf` in `/usr/lib/systemd/system/pod-.service.d/10-defaults.conf`, while manual installations use `/etc/systemd/system/pod-.service.d/10-defaults.conf`.

### Prebuilt packages (recommended)

Download the prebuilt `.deb` (Debian/Ubuntu) or `.rpm` (Fedora/RHEL) package from [GitHub Releases](https://github.com/lypy/systemd-pod/releases):

```sh
# Debian / Ubuntu (replace <version> with the release tag without leading 'v', for example 0.2.1)
curl -fsSLO "https://github.com/lypy/systemd-pod/releases/download/v<version>/systemd-pod_<version>_all.deb"
sudo apt-get update
sudo apt-get install -y "./systemd-pod_<version>_all.deb"
```

```sh
# Fedora / RHEL-compatible
curl -fsSLO "https://github.com/lypy/systemd-pod/releases/download/v<version>/systemd-pod-<version>-1.noarch.rpm"
sudo dnf install -y "./systemd-pod-<version>-1.noarch.rpm"
```

Optional tools (`skopeo`, `umoci`, `jq` for `pod-runtime import`; `mmdebstrap` or `debootstrap` for `pod-runtime init-stage1`; `python3` for `mesh-*` subcommands) are declared as package `Recommends`. Minimal hosts that do not need these tools can pass `--no-install-recommends` to `apt-get install`.

### Manual installation (fallback)

If installing directly from a git checkout instead of a release package, install the host dependencies and copy all three files into place:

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

Default stage 1 uses a minimal Debian root filesystem. Bootstrap and seal it in one command with `pod-runtime init-stage1` (which automatically uses `mmdebstrap` if installed, or falls back to `debootstrap`):

```sh
sudo /usr/lib/systemd/pod-runtime init-stage1
```

Common flags for `init-stage1`: `--suite=<suite>` (default `bookworm`), `--mirror=<url>` (default `http://deb.debian.org/debian`), `--name=<image-name>` (default `stage1-debian`), `--include=<pkg1,pkg2,...>`, `--arch=<arch>`, `--version=<tag>`, and `--builder=<auto|mmdebstrap|debootstrap>`.

If you prefer to build Stage 1 manually, bootstrap a Debian `minbase` tree with `debootstrap` and seal it with `pod-runtime seal`:

```sh
STAGE_ROOT="$(mktemp -d)"

sudo debootstrap \
  --variant=minbase \
  --include=systemd,systemd-sysv,dbus,iproute2 \
  bookworm "${STAGE_ROOT}" http://deb.debian.org/debian

sudo /usr/lib/systemd/pod-runtime seal "${STAGE_ROOT}" stage1-debian
```

When `--stage1=` is omitted, `pod-runtime execute` resolves `stage1-default`, `stage1-debian`, or the latest versioned `stage1-<arch>-*` directory in `/var/lib/machines/`.

### Importing OCI images

`pod-runtime import` fetches Docker and OCI images with `skopeo`, unpacks the root filesystem with `umoci`, and seals the directory with the OCI metadata:

```sh
sudo /usr/lib/systemd/pod-runtime import \
  docker://docker.io/library/redis:7-alpine redis-alpine

sudo /usr/lib/systemd/pod-runtime import \
  docker://docker.io/nginxinc/nginx-unprivileged:alpine nginx-unpriv-alpine

```

Supported flags for `pod-runtime import`: `--arch=<arch>`, `--os=<os>`, `--variant=<variant>`, `--creds=<user:pass>`, `--tls-verify=<bool>`, and `--version=<ver>`. `import` also persists OCI image metadata in extended attributes: `user.pod.arch`, `user.pod.digest`, `user.pod.label.version`, `user.pod.label.revision`, `user.pod.expose`, `user.pod.volumes`, `user.pod.entrypoint`, and `user.pod.healthcheck`.

### Sealing a local root filesystem

`pod-runtime seal` converts a local root filesystem directory into a read-only `/var/lib/machines/.store/<image>_<version>` with metadata (including optional `--expose=`, `--volumes=`, `--healthcheck=`, `--entrypoint=`, `--arch=`, `--digest=`, `--label-version=`, and `--label-revision=` `user.pod.*` attributes) and updates the `/var/lib/machines/<name>` symlink:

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

`pod-runtime execute` validates command-line flags and emits `systemd-run` arguments (`--collect`, `-p PrivateNetwork=yes` when requested, `-p SetCredential=pod.spec:...`, and `/usr/lib/systemd/pod-runtime execute`) for transient `systemd-run` pods, passing each CLI argument directly through one per line:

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

Persistent pods are standard `systemd` unit files named `pod-<name>.service` with an `[X-Pod]` section.

```ini
[Unit]
Description=FRR BGP routing pod
After=network-online.target
Wants=network-online.target

[Service]
Restart=always
RestartSec=2s
PrivateNetwork=no
ExecStart=/usr/lib/systemd/pod-runtime execute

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

#### `[X-Pod]` key reference

Pod-level keys must appear before the first `App=` line within a file (drop-ins reset section state per file). Trailing `\` line continuations are unfolded with a single space, skipping intervening `#`/`;` comment lines.

| `[X-Pod]` key | Scope | Equivalent `pod-runtime execute` token | Notes |
| --- | --- | --- | --- |
| `Stage1=` | Pod | `--stage1=<val>` | Stage 1 image name |
| `Hostname=` | Pod | `--hostname=<val>` | Stage 1 and Stage 2 hostname (preserved across stages when set) |
| `Net=` | Pod | `--net=<val>` | `host`, `private`, or `<id>:<k=v,...>` (VLAN-only `kind=vlan`) |
| `Publish=` | Pod or App | `--publish=<val>` | Publish TCP ports to the host via `systemd-socket-proxyd` (implies private net) |
| `DNS=` | Pod | `--dns=<val>` | Comma-separated nameservers |
| `Sysctl=` | Pod | `--sysctl=<val>` | Comma-separated sysctls (repeatable) |
| `Caps=` | Pod | `--caps=<val>` | Pod bounding capability set |
| `UserNS=` | Pod | `--user-ns=<val>` | User namespace mode (`no`, `pick`, or `<base>[:<count>]`) |
| `Security=` | Pod or App | `--security=<val>` | Security preset (`baseline` with default Stage 2 seccomp, `hardened`, or `strict`) |
| `Journal=` | Pod | `--journal=<val>` | `journald.conf(5)` settings (repeatable) |
| `Volume=` | Pod | `--volume=<val>` | Pod volume declaration (repeatable) |
| `App=` | App header | `<val>` (with `---` between apps) | Starts an application block (`<app>=<image>` or `<image>`) |
| `Name=` | App | `--name=<val>` | Override Stage 2 application name |
| `Mount=` | App | `--mount=<val>` | Mount a declared pod volume |
| `Bind=` | App | `--bind=<val>` | Read-write bind path `<src>:<dst>` |
| `BindRO=` | App | `--bind-ro=<val>` | Read-only bind path `<src>:<dst>` |
| `After=` | App | `--after=<val>` | Stage 2 `[Unit]` `After=` |
| `Before=` | App | `--before=<val>` | Stage 2 `[Unit]` `Before=` |
| `Requires=` | App | `--requires=<val>` | Stage 2 `[Unit]` `Requires=` |
| `Memory=` | App | `--memory=<val>` | `MemoryMax=` |
| `MemoryHigh=` | App | `--memory-high=<val>` | `MemoryHigh=` |
| `OOMPolicy=` | App | `--oom-policy=<val>` | `OOMPolicy=` |
| `CPU=` | App | `--cpu=<val>` | `CPUQuota=` |
| `Tasks=` | App | `--tasks=<val>` | `TasksMax=` |
| `User=` | App | `--user=<val>` | `User=` |
| `Group=` | App | `--group=<val>` | `Group=` |
| `WorkingDirectory=` | App | `--working-dir=<val>` | `WorkingDirectory=` |
| `Exec=` | App | `--exec=<val>` | Override `ExecStart=` |
| `Args=` | App | `--args=<val>` | Append arguments to `user.pod.entrypoint` (mutually exclusive with `Exec=`) |
| `LimitNOFILE=` | App | `--limit-nofile=<val>` | `LimitNOFILE=` (`infinity` or `soft[:hard]`) |
| `OOMScoreAdjust=` | App | `--oom-score-adjust=<val>` | `OOMScoreAdjust=` (`-1000..1000`) |
| `AppCaps=` | App | `--app-caps=<val>` | Capability set (empty value emits `none`) |
| `Env=` | App | `--env=<val>` | `KEY=VALUE` environment variable |
| `Directive=` | App | `--directive=<val>` | `[Service]` (default) or `Unit.` directive |
| `NoSwap=` | App | `--no-swap` | Boolean (`yes|true|1|on` emits; `no|false|0|off` omits) |
| `ReadOnly=` | App | `--read-only` | Boolean (`yes|true|1|on` emits; preserves `VOLUME` targets via `ReadWritePaths=`) |
| `FailPod=` | App | `--fail-pod` | Boolean (`yes|true|1|on` emits; `no|false|0|off` omits) |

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
| `--net=<id>:<k=v,...>` | none | Pod | Allocate a private network namespace and configure VLAN interface `<id>` (`kind=vlan` only) |
| `--publish=<spec>` | none | Pod or App | Publish TCP ports to host via `systemd-socket-proxyd` (`auto`/`exposed`, `<port>`, `<hport>:<cport>`, `<ip>:<hport>:<cport>`, `[<ipv6>]:<hport>:<cport>`, optional `/tcp`) |
| `--dns=<ip1,ip2>` | host `/etc/resolv.conf` | Pod | Set DNS servers in Stage 1 `/etc/resolv.conf` |
| `--sysctl=<k=v,...>` | none | Pod | Allocate a private network namespace and set kernel sysctls (repeatable) |
| `--hostname=<name>` | pod `INVOCATION_ID` | Pod | Set and preserve hostname across Stage 1 and Stage 2 |
| `--stage1=<image>` | auto-resolved `stage1-*` | Pod | Select Stage 1 image |
| `--caps=<cap1,cap2>` | standard nspawn set | Pod | Set bounding capability set for the pod |
| `--user-ns=<mode>` | `no` | Pod | Map container UIDs to an unprivileged host range (`no`, `pick`, or `<base>[:<count>]`) |
| `--security=<preset>` | `baseline` | Pod or App | Apply security preset (`baseline` applies Stage 2 seccomp deny list, `hardened`, or `strict`) |
| `--journal=<k=v,...>` | `64M` max, `8M` file | Pod | Append native `journald.conf(5)` `[Journal]` settings (repeatable; `90-volatile.conf` locks `Storage=volatile`) |
| `--volume=<name>,kind=empty[,mode=...,uid=...,gid=...]` | `mode=0755,uid=0,gid=0` | Pod | Create an empty shared tmpfs volume at `/vol/<name>` |
| `--volume=<name>,kind=host,source=<path>[,target=...,ro=true]` | `target=/vol/<name>,ro=false` | Pod | Bind-mount a host directory into the pod |
| `<image>` or `<app>=<image>` | none | App | Start a Stage 2 application block |
| `--name=<app>` | derived from `<image>` | App | Set or override the Stage 2 application name |
| `--exec=<cmd>` or `-- <cmd> <args...>` | image `user.pod.unit` | App | Override `ExecStart=` for the application |
| `--args=<arg...>` | none | App | Append arguments to `user.pod.entrypoint` (mutually exclusive with `--exec=`/`--`) |
| `--limit-nofile=<val>` | none | App | Set `LimitNOFILE=` (`infinity` or `soft[:hard]`) |
| `--oom-score-adjust=<n>` | none | App | Set `OOMScoreAdjust=` (`-1000..1000`) |
| `--mount=volume=<name>,target=<dst>[,ro=true]` | `ro` from volume | App | Mount a declared pod volume into the application root filesystem |
| `--bind=<src>:<dst>`, `--bind-ro=<src>:<dst>` | none | App | Add a read-write or read-only bind path to the application |
| `--after=<app>`, `--before=<app>`, `--requires=<app>` | none | App | Add `[Unit]` ordering or dependency directives between applications |
| `--memory=`, `--memory-high=`, `--no-swap`, `--oom-policy=` | none | App | Set `MemoryMax=`, `MemoryHigh=`, `MemorySwapMax=0`, or `OOMPolicy=` on the application |
| `--cpu=`, `--tasks=` | none | App | Set `CPUQuota=` or `TasksMax=` on the application |
| `--user=`, `--group=`, `--working-dir=` | image `user.pod.unit` | App | Override `User=`, `Group=`, or `WorkingDirectory=` |
| `--read-only` | writable overlay | App | Mount the Stage 2 root filesystem read-only (`ProtectSystem=strict`, `ProtectHome=read-only`, `TemporaryFileSystem=/tmp:mode=1777`, `VOLUME` `ReadWritePaths=`) |
| `--fail-pod` | Stage 1 restarts app | App | Propagate Stage 2 exit failure to the host pod unit (`Restart=no`, `FailureAction=exit`, `FailureActionExitStatus=1`) |
| `--app-caps=<cap1,cap2|none>` | pod capability set | App | Set `CapabilityBoundingSet=` and `AmbientCapabilities=` (auto-enabling `CAP_SETPCAP` in Stage 1; `none` clears both) |
| `--env=<KEY=VAL>` | image `user.pod.env` | App | Add an `Environment=` assignment |
| `--directive=<[Unit.|Service.]Key=Value>` | none | App | Append a native `[Service]` (default) or `[Unit]` (`Unit.` prefix) directive |
| `---` | none | Delimiter | Close the current application block

### Runtime isolation and OCI alignment details

* **VLAN-only `Net=` and `JoinsNamespaceOf=` under `UserNS=pick`:** `Net=` / `--net=<id>:<k=v,...>` only supports `kind=vlan`. When `UserNS=pick` is used without `Net=private`, `Net=<id>:...`, or `Sysctl=`, `pod-runtime` does not force `--private-network`, preserving systemd `JoinsNamespaceOf=` network namespace sharing.
* **Stage 1 `systemd-networkd` gating:** Stage 1 automatically masks `systemd-networkd.service` and `systemd-networkd.socket` in host-network or `Net=<id>:...` pods, and enables them only in private-network pods that supply `.network`/`.netdev` configuration in `/etc/systemd/network` (baked into Stage 1 or host-bound).
* **TCP port publishing (`Publish=` / `--publish=`):** Uses `systemd-socket-activate` on the host namespace and `systemd-socket-proxyd` inside the pod network namespace (`127.0.0.1:<cport>`). UDP publishing is not supported.
* **Stage 2 environment and filesystem alignment:** Populates `/etc/hosts` (including `127.0.1.1 <hostname>`), shares `/dev/shm` and `/dev/net/tun` (when present on the host) across Stage 1 and Stage 2 containers, mounts a per-app `/run` tmpfs populated from `tmpfiles.d`, automatically grants `ReadWritePaths=` for OCI `user.pod.volumes` paths when `ReadOnly=` or `Security=strict` is enabled, and applies a default Stage 2 seccomp deny list (`@clock`, `@cpu-emulation`, `@debug`, `@module`, `@obsolete`, `@raw-io`, `@reboot`, `@swap`) under `Security=baseline`.

## Clustering and automatic pod failover

`systemd-pod` includes an optional leaderless scheduler (`pod-mesh-ctl`) for running mobile pods across a cluster of hosts. Instead of running an external consensus store, each host exchanges node capacity and pod ownership records over its local FRR `bgpd` daemon using MP-BGP IPv6 FlowSpec (SAFI 133).

Every host runs the same placement solver against its local BGP routing table. When a host fails or enters maintenance drain, the surviving hosts elect the node with the highest free memory and CPU headroom and start the pod there through standard `systemd` target dependencies.

### Quickstart: 3-node cluster setup

In a 3-node cluster (`2001:db8::1`, `2001:db8::2`, and `2001:db8::3`), all three hosts act as quorum anchors and peer with each other in a full mesh.

#### 1. Enable clustering on `pod-bgp.service`

Add each host's IPv6 loopback (`POD_MESH_SELF_V6`), the identical ordered cluster node list (`POD_MESH_NODES`), and the `mesh-bootstrap` post-start hook to `pod-bgp.service` on all three hosts:

```ini
# /etc/systemd/system/pod-bgp.service (on Host 1: 2001:db8::1)
[Service]
Environment=POD_MESH_SELF_V6=2001:db8::1
Environment=POD_MESH_NODES=2001:db8::1,2001:db8::2,2001:db8::3
ExecStartPost=/usr/lib/systemd/pod-runtime mesh-bootstrap
```

When `POD_MESH_NODES` is present, `pod-runtime execute` composes the mesh BGP peerings and BMP target into `/run/systemd-pod-mesh-frr/frr.conf`, adds `-M bmp` to `bgpd`, opens TCP port 179 for the resolved peers in the `POD-MESH-BGP` `ip6tables` chain, and starts the local mesh sockets:

```sh
sudo systemctl daemon-reload
sudo systemctl restart pod-bgp.service
```

#### 2. Deploy a mobile pod unit

Install mobile pod units in `/usr/local/lib/systemd/system/` with the `pod-mesh-` prefix on every host where the pod is allowed to run. Each unit declares a unique IPv6 identifier (`POD_MESH_V6`), resource budgets (`MemoryMax=` and `CPUQuota=`), and optional Stage 2 health checks. Omit the `[Install]` section because `mesh-elect@pod-mesh-<name>.target` starts and stops the unit:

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

#### 3. Check cluster status

Run `pod-runtime mesh-status` on any host to inspect quorum, host capacity, and pod ownership:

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

---

### Scaling beyond three hosts: flat `POD_MESH_NODES` and automatic spillover

For a cluster of three hosts, all three act as quorum anchors. When scaling to larger fleets, making every host an anchor couples quorum to workload maintenance and causes quadratic BGP session growth ($\frac{N(N-1)}{2}$).

Instead of configuring roles manually, every host carries the same ordered `POD_MESH_NODES` list. `pod-mesh-ctl` maps consecutive 3-slot triads ($T_g = \text{nodes}[3g : 3g+3]$) into a bounded tree (maximum 3 levels, fan-out `K = POD_MESH_FANOUT_TRIADS`, default `32`):

* **Level 0 (`T_0 = nodes[0..2]`, role `anchor`):** Fixed root triad providing strict majority quorum (`2 of 3`).
* **Level 1 (`T_1 .. T_K`, up to `3K` hosts):** Direct spokes peering upward to `T_0` (2-level hub-and-spoke up to `3(1 + K)` hosts, `99` by default). Above that threshold, Level 1 triads automatically become `relay` nodes for Level 2 children.
* **Level 2 (`T_{K+1} .. T_{K+K^2}`, role `spoke`):** Spillover leaf hosts peering upward to their Level 1 parent triad `T_{(g-1)//K}` (hard cap `3(1 + K + K^2)` slots).
* **Slot-stable removals:** Replacing a decommissioned host with a tombstone token (`-`, `none`, or `null`) preserves all subsequent slot indices so downstream triads never shift during rolling reloads.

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

#### How BGP state distribution works across tiers

`pod-mesh-ctl compose-frr` selects the outbound policy automatically from the cluster size:

* **2-level mode (`len(nodes) <= 3 * (1 + K)`):** Uses `AS_PATH` filters. Spokes and anchors advertise only locally originated records (`^$`) on `mesh-hubs`; anchors relay both local and 1-hop records (`^([0-9]+)?$`) downward on `mesh-spokes` with zero hub-to-hub bounce.
* **3-level spillover mode (`len(nodes) > 3 * (1 + K)`):** Switches to peer groups `mesh-lateral`, `mesh-up`, and `mesh-down` with RFC 8092 large-community valley-free route-maps (`lc-mesh-any` stripped on ingress; `from-down` tagged `4294967295:133:1`, `from-lateral` `4294967295:133:2`, `from-up` `4294967295:133:3`). Local and `from-down` routes propagate uphill and laterally; `from-lateral` and `from-up` routes propagate strictly downhill (`mesh-down` only), preventing loops and valley bounce. Default timers and TTL scale automatically (`intent_ms = 3000`, `takeover_hold_ms = 32000`, `ebgp_multihop = 8`) unless explicitly overridden.

#### Routing domains: unicast forwarding (SAFI 1) vs FlowSpec cluster state (SAFI 133)

A cluster host uses BGP for two distinct jobs inside the same host `bgpd` process (`pod-bgp.service`): forwarding network packets (SAFI 1) and replicating scheduler state (SAFI 133). Keeping these jobs in separate BGP address families allows the cluster to share network reachability and daemon health without polluting the Linux kernel routing table with scheduler metadata.

| Property | Unicast domain (AFI 1/2, SAFI 1) | FlowSpec state domain (AFI 2, SAFI 133) |
| --- | --- | --- |
| Primary role | Route live network traffic to host loopbacks and running pod VIPs | Replicate host capacity, pod eligibility, and ownership claims across cluster nodes |
| BGP neighbours | Physical top-of-rack switches over point-to-point VLAN subinterfaces | Cluster peers (`mesh-hubs`/`mesh-spokes`, or `mesh-lateral`/`mesh-up`/`mesh-down` in 3-level spillover) plus the local `pod-mesh-ctl` speaker on `[fd00::2]:1791` |
| Linux kernel FIB impact | Installed by `zebra` into the kernel routing table for packet forwarding | Kept strictly in `bgpd` memory; never installed into the kernel forwarding table or nftables |
| Role during a failure | Withdraws a dead host's `/128` loopback as soon as its physical switch link drops | Solver cross-checks every SAFI 133 record against the SAFI 1 table and ignores claims from unreachable hosts |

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

#### What happens inside the SAFI 133 domain

Instead of writing files to a shared database, `pod-mesh-ctl` packs scheduler facts into 6-field IPv6 FlowSpec rules (`Destination Prefix`, `Source Prefix`, `IP Protocol`, `Destination Port`, `Source Port`, and `Packet Length`) and exchanges them with the local `bgpd` daemon. The control loop runs in five stages on every host:

1. **Local state injection (`[fd00::2]:1791`):**
   When `bgpd` starts, it opens an internal BGP session to `mesh-node.socket` (`pod-mesh-ctl speak`). The local speaker reads the host's free memory and CPU (after subtracting static `pod-*.service` reserves) and inspects all installed `/usr/local/lib/systemd/system/pod-mesh-*.service` units. It sends one SAFI 133 update for the host's capacity (`svc=0`, carrying memory and CPU in the FlowSpec port and length fields) and one SAFI 133 update per installed mobile pod (`svc=1, state=1` for `ELIGIBLE`, or `state=4` for `VETOED` if masked or failed).
2. **Inter-host BGP replication:**
   The host `bgpd` daemon propagates those SAFI 133 records over multihop eBGP sessions bound to the hosts' `/128` loopbacks, using 2-level `AS_PATH` filters up to `3(1 + K)` hosts and 3-level RFC 8092 large-community valley-free route-maps above that threshold.
3. **Incremental BMP RIB cache and SAFI 1 cross-checking (`127.0.0.1:1790`):**
   FRR streams `bmp mirror` (raw SAFI 133 updates), `bmp monitor ipv6 unicast post-policy` (SAFI 1 `/128` changes), and `bmp stats interval 3000` heartbeats to `mesh-bmp.service`. `mesh-bmp.service` decodes incoming BGP `UPDATE` PDUs directly into an in-memory `BmpRibCache`, coalescing bursts for `350 ms`. Steady-state reconciles and lease ticks read from memory without shelling out to `vtysh`; baseline snapshots and `30 s` anti-entropy resyncs query `/run/pods/pod-bgp/vol/run/bgpd.vty` directly over `AF_UNIX` (falling back to `systemd-run ... vtysh` only if the socket is absent). Any FlowSpec rule whose originating host `/128` loopback is absent from SAFI 1 unicast is discarded immediately.
4. **Deterministic solver and `systemd` target activation:**
   Using the filtered SAFI 133 records, the solver verifies anchor quorum (`mesh-quorum.target`), deducts already-owned pod bundles (`state=6`), and scores remaining host headroom for any unowned pod bundle. If the local host wins election for `pod-mesh-redis`, it publishes a pre-start claim (`state=5`) for `1.5 s` (`3 s` in 3-level spillover) to break any concurrent tie, then starts `mesh-elect@pod-mesh-redis.target`, which starts `pod-mesh-redis.service` via `Upholds=`.
5. **Dataplane convergence and SAFI 133 feedback:**
   When `pod-mesh-redis.service` starts in its own private network namespace, `ExecStartPost` notifies the local speaker to advertise active ownership (`state=6`, `OWNED_RUNNING`). Concurrently, `mesh-health@pod-mesh-redis.service` polls the pod's inner Stage 2 services and inner SAFI 1 BGP session to the physical switches. Once the pod's inner BGP session reaches `Established`, `mesh-health@` notifies the local speaker to advertise `state=2` (`READY`), which activates `mesh-ready@pod-mesh-redis.target` across every host in the cluster.

#### Adding or decommissioning nodes

To add two workload hosts (`2001:db8::4` and `2001:db8::5`) to an existing 3-node cluster, append them to the identical `POD_MESH_NODES` line on every host (no role or separate spoke list needed):

```ini
# /etc/systemd/system/pod-bgp.service (identical POD_MESH_NODES on all 5 hosts)
[Service]
Environment=POD_MESH_SELF_V6=2001:db8::4
Environment=POD_MESH_NODES=2001:db8::1,2001:db8::2,2001:db8::3,2001:db8::4,2001:db8::5
ExecStartPost=/usr/lib/systemd/pod-runtime mesh-bootstrap
```

Apply the change on existing hosts without restarting `pod-bgp.service`:

```sh
sudo systemctl daemon-reload
sudo /usr/lib/systemd/pod-runtime mesh-sync-firewall
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr
```

When permanently removing a non-tail node, replace its entry in `POD_MESH_NODES` with `-` (for example `2001:db8::1,2001:db8::2,2001:db8::3,-,2001:db8::5`) before reloading so remaining hosts keep their slot indices. Running `pod-runtime mesh-status` displays all hosts with their resolved `ROLE` (`anchor`, `relay`, or `spoke`) and `tier`.

---

### Placement rules, capacity reserves, and affinity

| Feature | How to configure it | Solver behaviour |
| --- | --- | --- |
| Static pod reserve deduction | Automatic by default (or override via `POD_MESH_RESERVE_MEM_MB` and `POD_MESH_RESERVE_CPU_PCT` on `pod-bgp.service`) | Subtracts a base OS floor (`1024 MiB` RAM, `50%` CPU) plus the `MemoryMax=` and `CPUQuota=` of all unmasked non-mesh `pod-*.service` units from `/proc/meminfo` and CPU count |
| Host eligibility per pod | Install `pod-mesh-<name>.service` on eligible hosts (or run `systemctl mask` on ineligible hosts) | Only hosts advertising positive `ELIGIBLE` (`state=1`) without `VETOED` (`state=4`) are considered |
| Co-location bundles | Add `BindsTo=pod-mesh-<parent>.service` to a child pod unit | Groups the parent and child into one atomic bundle, sums their `MemoryMax=` and `CPUQuota=`, and places them together on the same host |
| Anti-affinity | Add `Conflicts=pod-mesh-<peer>.service` to a pod unit | Symmetrises the conflict and never places the two pods on the same host |

---

### Day-2 cluster operations

#### Inspect cluster state and resolved configuration

```sh
# Human-readable cluster table from the local SAFI 133 RIB
sudo /usr/lib/systemd/pod-runtime mesh-status

# Machine-readable JSON output
sudo /usr/lib/systemd/pod-runtime mesh-status --json

# Print the resolved local node configuration as JSON
sudo /usr/lib/systemd/pod-runtime mesh-config
```

#### Move a pod off a specific host (evict and unevict)

```sh
# Veto, runtime-mask, and stop the pod on this host so another host takes over
sudo /usr/lib/systemd/pod-runtime mesh-evict pod-mesh-redis

# Remove the local runtime mask, clear failed state, and restore eligibility
# (the pod remains on its current owner without failing back)
sudo /usr/lib/systemd/pod-runtime mesh-unevict pod-mesh-redis
```

#### Stop or start a pod across the entire cluster

```sh
# Stop the pod on all hosts and prevent failover
# (pass the explicit IPv6 address if the unit file is not yet installed on this host)
sudo /usr/lib/systemd/pod-runtime mesh-notify stop-cluster pod-mesh-redis [2001:db8::30:1]

# Clear the cluster stop and allow election to resume
sudo /usr/lib/systemd/pod-runtime mesh-notify start-cluster pod-mesh-redis [2001:db8::30:1]
```

#### Drain a host for maintenance

```sh
# Evacuate all mobile pods from the local host while keeping anchor quorum intact
sudo /usr/lib/systemd/pod-runtime mesh-notify drain-node local

# Restore host capacity and allow new pod placements
sudo /usr/lib/systemd/pod-runtime mesh-notify undrain-node local

# Recompute static pod reserves and publish updated host capacity without dropping quorum
sudo /usr/lib/systemd/pod-runtime mesh-notify refresh-capacity local
```

#### Reload host FRR configuration and firewall allowlist

```sh
# Re-compose /run/systemd-pod-mesh-frr/frr.conf from the base config and test syntax
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr --test

# Apply FRR config changes live inside pod-bgp via frr-reload.py
sudo /usr/lib/systemd/pod-runtime mesh-reload-frr

# Re-populate the ip6tables POD-MESH-BGP TCP/179 peer allowlist chain
sudo /usr/lib/systemd/pod-runtime mesh-sync-firewall
```

---

### Configuration and protocol reference

#### Host settings on `pod-bgp.service`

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
| `POD_MESH_BGP_APP` | `bgpd` | Stage 2 app identifier inside the host BGP pod that runs FRR `bgpd` |
| `POD_MESH_FRR_BASE_DIR` | `--volume=conf,...` / `Volume=conf,...` `source`/`src` in unit (`[X-Pod]` or `SetCredential=pod.spec:`), else `/etc/frr` | Directory containing the base underlay `frr.conf` |
| `POD_MESH_FRR_CONF_VOL` | `conf` | Volume name in `--volume=` / `Volume=` inspected to locate the base FRR configuration directory |
| `POD_MESH_FRR_CONF_TARGET` | `/vol/conf` | Container mount target intercepted by `pod-runtime` to inject the composed `frr.conf` |
| `POD_MESH_FRR_RUN_VOL` | `run` | Volume subdirectory under `/run/pods/<pod>/vol/` holding `bgpd.vty` |
| `POD_MESH_SELF_ANNOUNCE_UNICAST` | `false` | When enabled (`true`/`1`/`yes`/`on`), advertise `POD_MESH_SELF_V6/128` over an `ipv6 unicast` address family across the mesh peers with RFC 8212 prefix-lists and route-maps |
| `POD_MESH_UNDERLAY_CHECK` | `unicast` | Underlay reachability check applied to received FlowSpec rules (`unicast` requires the originator `/128` in IPv6 unicast RIB; `none` disables the check) |
| `POD_MESH_RESERVE_MEM_MB` | derived from static `pod-*.service` | Override static memory reserve in MiB |
| `POD_MESH_RESERVE_CPU_PCT` | derived from static `pod-*.service` | Override static CPU reserve in percent |
| `POD_MESH_PRE_WITHDRAW_HOOK` | empty | Global fallback executable run as `<hook> "<unit>" --on-stop` before claim withdrawal |
| `POD_MESH_BGP_KEEPALIVE_SEC` | `2` | Keepalive interval in seconds on inter-host mesh BGP sessions |
| `POD_MESH_BGP_HOLD_SEC` | `6` | Hold time in seconds on inter-host mesh BGP sessions |
| `POD_MESH_GR_RESTART_SEC` | `15` | BGP Graceful Restart time in seconds |
| `POD_MESH_GR_STALEPATH_SEC` | `20` | BGP Graceful Restart stale-path retention time in seconds |
| `POD_MESH_LEASE_MS` | `12000` | Monotonic quorum lease duration in milliseconds before local pod self-fencing |
| `POD_MESH_FENCE_STOP_MS` | `5000` | Maximum teardown budget in milliseconds before `SIGKILL` during self-fencing |
| `POD_MESH_INTENT_MS` | `1500` (2-level) / `3000` (3-level spillover) | Two-phase pre-start claim window in milliseconds for tie-breaking |
| `POD_MESH_TAKEOVER_HOLD_MS` | `26000` (2-level) / `32000` (3-level spillover) | Peer wait duration in milliseconds after an ungraceful owner disappearance |
| `POD_MESH_HEALTH_INTERVAL_MS` | `5000` | Default interval in milliseconds between Stage 2 health probes |
| `POD_MESH_HEALTH_STARTUP_GRACE_MS` | `45000` | Default startup grace window in milliseconds before health probe eviction |
| `POD_MESH_HEALTH_FAIL_THRESHOLD` | `3` | Consecutive failed health probes after readiness before eviction |

#### Mobile pod settings on `pod-mesh-<name>.service`

| Directive or environment variable | Default | Description |
| --- | --- | --- |
| `Environment=POD_MESH_V6=<ipv6>` | required | Unique IPv6 `/128` identifier for the pod in SAFI 133 FlowSpec records |
| `MemoryMax=` | `256M` | Host-level memory budget deducted by the placement solver |
| `CPUQuota=` | `50%` | Host-level CPU budget deducted by the placement solver |
| `CPUWeight=` | `100` | Placement priority (higher-weight bundles are placed first) |
| `BindsTo=pod-mesh-<other>.service` | none | Co-locate this pod on the same host as `<other>` as an atomic bundle |
| `Conflicts=pod-mesh-<other>.service` | none | Never place this pod on the same host as `<other>` |
| `Environment=POD_MESH_HEALTH_APPS=<csv>` | empty | Stage 2 units verified via `systemctl -M <pod> is-active --quiet` |
| `Environment=POD_MESH_HEALTH_BGP_AFI=ipv4\|ipv6` | empty | Verify inner `bgpd` has at least one `Established` peer in this address family |
| `Environment=POD_MESH_HEALTH_BGP_PEERS=<csv>` | all peers | Restrict the inner BGP health check to specific peer interfaces or addresses |
| `Environment=POD_MESH_HEALTH_BGP_APP=<app>` | `bgpd` | Stage 2 app identifier passed to `pod-exec` when running the inner BGP health check |
| `Environment=POD_MESH_HEALTH_CMD=<cmd>` | empty | Custom shell health check run on the host in addition to built-in probes (when `POD_MESH_HEALTH_APPS`, `POD_MESH_HEALTH_BGP_AFI`, and `POD_MESH_HEALTH_CMD` are all unset, `pod-mesh-ctl` automatically falls back to `user.pod.healthcheck` from the Stage 2 image metadata) |
| `Environment=POD_MESH_PRE_WITHDRAW_HOOK=<path>` | global default | Per-pod hook run as `<path> "<unit>" --on-stop` before withdrawing ownership |

#### Runtime units and SAFI 133 protocol states

`pod-runtime mesh-bootstrap` generates these ephemeral units under `/run/systemd/system/`:

| Generated unit | Role |
| --- | --- |
| `mesh-quorum.target` | Active while majority anchor quorum holds (`2 * live_anchors > total_anchors`) and during the `12 s` quorum lease |
| `mesh-elect@<pod>.target` | Active on the single winning host for `<pod>`; starts and upholds `<pod>.service` |
| `mesh-ready@<pod>.target` | Active on all hosts in quorum while `<pod>` passes its Stage 2 health probe |
| `mesh-health@<pod>.service` | Runs `pod-runtime mesh-health <pod>` while `<pod>.service` is active |
| `mesh-stepdown@<pod>.service` | Triggered via `OnFailure=` to evict `<pod>` if it hits `StartLimitBurst` |
| `pod-mesh-.service.d/10-mesh.conf` | Drop-in binding every `pod-mesh-*.service` unit to `mesh-elect@%N.target` and lifecycle hooks |
| `mesh-bmp.socket` and `mesh-bmp.service` | Persistent BMP consumer on `127.0.0.1:1790` that drives the placement solver |
| `mesh-node.socket` and `mesh-node@.service` | Local SAFI 133 BGP speaker on `[fd00::2]:1791` |

Each state transition is encoded as an IPv6 FlowSpec rule (`dst = pod_v6`, `src = host_v6`):

| `svc` | `state` | Name | Meaning |
| --- | --- | --- | --- |
| `0` | `2` | `HOST_CAPACITY READY` | Host is active and advertising allocatable memory (`16 MiB` blocks) and CPU (`%`) |
| `0` | `3` | `HOST_CAPACITY STOPPED` | Host is drained (`drain-node`); retains quorum visibility while shedding mobile pods |
| `1` | `1` | `ELIGIBLE` | Pod unit is installed, unmasked, and non-failed on this host |
| `1` | `2` | `READY` | Pod is running on this host and passing its Stage 2 health probes |
| `1` | `3` | `STOPPED` | Administrative cluster-wide stop (`stop-cluster`) |
| `1` | `4` | `VETOED` | Host has evicted, masked, or failed this pod (triggers `0 ms` handover) |
| `1` | `5` | `CLAIM_INTENT` | Pre-start claim barrier (`1.5 s` in 2-level; `3 s` in 3-level spillover) used to resolve concurrent election races |
| `1` | `6` | `OWNED_RUNNING` | Active pod ownership lock; ungraceful loss triggers peer hold-down (`26 s` in 2-level; `32 s` in 3-level spillover) |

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
