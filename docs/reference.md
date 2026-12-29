# Reference

Command-line and `[X-Pod]` configuration reference for `pod-runtime`, along with manual installation, Stage 1 image builds, networking, security presets, container shells, and `mesh-*` commands.

## Manual installation

To install from a git checkout instead of a `.deb`, `.rpm`, or Arch package, install the host dependencies and copy the three host files into place:

```sh
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  systemd-container attr e2fsprogs iproute2 util-linux mawk \
  skopeo umoci jq python3

sudo install -m 0755 host/usr/lib/systemd/pod-runtime /usr/lib/systemd/pod-runtime
sudo install -m 0755 host/usr/lib/systemd/pod-mesh-ctl /usr/lib/systemd/pod-mesh-ctl
sudo install -d -m 0755 /etc/systemd/system/pod-.service.d
sudo install -m 0644 host/etc/systemd/system/pod-.service.d/10-defaults.conf \
  /etc/systemd/system/pod-.service.d/10-defaults.conf
sudo systemctl daemon-reload
```

Packaged installations place `10-defaults.conf` at `/usr/lib/systemd/system/pod-.service.d/10-defaults.conf`. Reserve the `pod-*.service` prefix on the host for pods so unrelated units do not inherit `10-defaults.conf`.

## Image commands

Images are stored under `/var/lib/machines/.store/<image>_<version>` with symlinks at `/var/lib/machines/<image>`. On `ext2`/`ext3`/`ext4` filesystems without `ea_inode`, `pod-runtime seal` enforces a 3800-byte inline extended-attribute budget per image directory inode.

### `pod-runtime init-stage1`

Bootstraps and seals a minimal Debian Stage 1 image (`mmdebstrap` when installed, falling back to `debootstrap`):

```sh
sudo /usr/lib/systemd/pod-runtime init-stage1
```

| Flag | Default | Description |
| --- | --- | --- |
| `--suite=<suite>` | `bookworm` | Debian suite to bootstrap |
| `--mirror=<url>` | `http://deb.debian.org/debian` | Package mirror URL |
| `--name=<image-name>` | `stage1-debian` | Resulting image name in `/var/lib/machines` |
| `--include=<pkg1,pkg2,...>` | none | Extra Debian packages to install into Stage 1 |
| `--arch=<arch>` | host architecture | Target Debian architecture |
| `--version=<tag>` | timestamp | Explicit store version tag |
| `--builder=<mode>` | `auto` | Bootstrap tool (`auto`, `mmdebstrap`, or `debootstrap`) |

When `Stage1=` (`--stage1=`) is omitted, `pod-runtime execute` looks up `stage1-default`, `stage1-debian`, or the latest versioned `stage1-<arch>-*` (or `stage1-*`) entry in `/var/lib/machines/`.

To build a Stage 1 image manually without `init-stage1`:

```sh
STAGE_ROOT="$(mktemp -d)"

sudo debootstrap \
  --variant=minbase \
  --include=systemd,systemd-sysv,dbus,iproute2 \
  bookworm "${STAGE_ROOT}" http://deb.debian.org/debian

sudo /usr/lib/systemd/pod-runtime seal "${STAGE_ROOT}" stage1-debian
```

### `pod-runtime import`

Fetches an OCI or Docker image with `skopeo`, unpacks it with `umoci`, and seals it into the local store:

```sh
sudo /usr/lib/systemd/pod-runtime import \
  docker://docker.io/library/redis:7-alpine redis-alpine
```

Supported flags: `--arch=<arch>`, `--os=<os>`, `--variant=<variant>`, `--creds=<user:pass>`, `--tls-verify=<bool>`, and `--version=<ver>`.

### `pod-runtime seal`

Converts a local root filesystem directory into a read-only store entry and updates the `/var/lib/machines/<name>` symlink:

```sh
sudo /usr/lib/systemd/pod-runtime seal "${TMP_ROOT}" test-ping \
  --exec="/bin/ping -c 4 127.0.0.1" \
  --version=v1
```

Supported flags: `--unit-file=<path>`, `--env-file=<path>`, `--exec=<cmd>`, `--version=<tag>`, `--origin=<url>`, `--expose=<ports>`, `--volumes=<paths>`, `--healthcheck=<json>`, `--entrypoint=<cmd>`, `--arch=<arch>`, `--digest=<sha256:...>`, `--label-version=<ver>`, and `--label-revision=<rev>`.

`pod-runtime seal` refuses to overwrite an active image version: pass a new `--version=<tag>` or stop pods using the image first.

### `pod-runtime inspect` and `pod-runtime gc`

```sh
# Display store path, mount status, version, origin URL, and sealed metadata
sudo /usr/lib/systemd/pod-runtime inspect redis-alpine

# Show active, pinned, and unused versions in the store
sudo /usr/lib/systemd/pod-runtime gc --status

# Preview unused versions that would be removed, then prune them
sudo /usr/lib/systemd/pod-runtime gc --dry-run
sudo /usr/lib/systemd/pod-runtime gc
```

## Running commands and shells in pods

Use `machinectl shell` (`pod-enter`) for interactive access and `pod-exec` for non-interactive commands inside a running Stage 2 container:

```sh
# Interactive shell inside a specific application container (uses the image user, UID/GID, and login shell)
sudo machinectl shell nginx@pod-web

# Interactive shell inside a single-app pod (drops directly into the app)
sudo machinectl shell pod-nginx

# Interactive shell inside the Stage 1 pod supervisor
sudo machinectl shell stage1@pod-web

# Run a single command inside a Stage 2 container
sudo systemd-run -M pod-web -q --collect --pipe --wait \
  pod-exec redis redis-cli ping
```

## Transient pod examples

`pod-runtime execute` validates arguments and emits `systemd-run` flags (`--collect`, `-p PrivateNetwork=yes` when needed, and `/usr/lib/systemd/pod-runtime execute`):

```sh
# Multi-container pod with a shared volume, startup ordering, and a command override
sudo systemd-run -u pod-webstack $(/usr/lib/systemd/pod-runtime execute \
  -n \
  --volume=run,kind=empty,mode=0775 \
  redis=redis-alpine --mount=volume=run,target=/run/redis --memory=128M \
    -- /usr/local/bin/docker-entrypoint.sh redis-server --port 6380 --- \
  nginx=nginx-unpriv-alpine --after=redis --mount=volume=run,target=/run/redis --memory=128M)

# Pod in a private network namespace with an 802.1Q VLAN interface
sudo systemd-run -u pod-vlan-ping $(/usr/lib/systemd/pod-runtime execute \
  --dns=1.1.1.1,8.8.8.8 \
  --net=vlan100:ifname=eth0,master=enp1s0,kind=vlan,vlan_id=100,addr=192.0.2.10/24,gw=192.0.2.1 \
  ping=test-ping -- /bin/ping 192.0.2.1)
```

## Networking, security presets, and logging notes

- **802.1Q VLAN interfaces**: `Net=<id>:ifname=<if>,master=<parent>,kind=vlan,vlan_id=<id>[,addr=<cidr>,gw=<ip>,mvrp=on|off]` requires `PrivateNetwork=yes` on the pod unit. Optional `mvrp=` accepts `on`/`off`/`yes`/`no`/`true`/`false`/`1`/`0` (case-insensitive) and passes `mvrp on` or `mvrp off` to `ip link add ... type vlan`.
- **Joined host network namespaces**: when `UserNS=pick` is set without `Net=private`, `Net=<id>:...`, or `Sysctl=`, `pod-runtime` leaves `--private-network` unset so `JoinsNamespaceOf=` continues to share another unit's network namespace.
- **In-pod `systemd-networkd`**: enabled only in `Net=private` pods without `Net=<id>:...` when `.network` or `.netdev` files are present in `/etc/systemd/network`.
- **Port publishing (`Publish=`)**: forwards TCP ports from the host to pod loopback (`127.0.0.1:<cport>`) and implies private networking. Stopping `pod-<name>.service` closes all published listeners automatically. UDP publishing is unsupported.
- **Security presets (`Security=`)**:
  - `baseline` (default): native syscall architecture and a seccomp deny list (`~@clock @cpu-emulation @debug @module @obsolete @raw-io @reboot @swap`).
  - `hardened`: adds `NoNewPrivileges=yes`, kernel/clock/cgroup/namespace protections, `@mount` filtering, and drops `CAP_SYS_PTRACE` (unless `AppCaps=` is set).
  - `strict`: defaults `UserNS=pick` at pod level, enforces read-only root and home with ephemeral `/tmp`, sets `ProtectKernelTunables=yes`, restricts address families (`AF_UNIX AF_INET AF_INET6 AF_NETLINK`), enables `PrivateDevices=yes` (under `UserNS=no`), and clears capabilities unless overridden with `AppCaps=`.
- **Read-only root filesystems**: under `ReadOnly=yes` or `Security=strict`, declared OCI `VOLUME` paths not overridden by `Mount=` or `Bind=` remain writable in the ephemeral overlay.
- **Logging**: each pod runs volatile `systemd-journald` under `/run/log/journal` (`RuntimeMaxUse=64M`, `RuntimeMaxFileSize=8M`; override via `Journal=`, while `Storage=volatile` stays locked). Applications referencing `/dev/stdout`, `/dev/stderr`, or `/proc/*/fd/[12]` are bridged automatically to the pod journal during `import` and `seal`, tagged with `POD_UNIT=<pod>`.

## Unified `[X-Pod]` and `pod-runtime execute` option reference

In `[X-Pod]` unit sections, pod-level keys must appear before the first `App=` line in each file (drop-in files reset section state per file). Trailing `\` continuations fold with a single space, skipping intervening `#` or `;` comment lines. In `pod-runtime execute`, separate multiple application blocks with `---`.

| `[X-Pod]` key | `pod-runtime execute` token | Scope | Default | Description |
| --- | --- | --- | --- | --- |
| `Stage1=` | `--stage1=<image>` | Pod | auto-resolved `stage1-*` | Stage 1 supervisor image name |
| `Hostname=` | `--hostname=<name>` | Pod | pod `INVOCATION_ID` | Set and preserve hostname across Stage 1 and Stage 2 |
| `Net=` | `--net=<val>`, `-n` | Pod | `host` | `host`, `private` (`-n`), or `<id>:<k=v,...>` for an 802.1Q VLAN (`kind=vlan` only; optional `mvrp=on\|off`) |
| `Publish=` | `--publish=<spec>` | Pod or App | none | Forward TCP ports from the host to pod loopback (`auto`/`exposed`, `<port>`, `<hport>:<cport>`, `<ip>:<hport>:<cport>`, `[<ipv6>]:<hport>:<cport>`, optional `/tcp`; implies private networking; UDP is unsupported) |
| `DNS=` | `--dns=<ip1,ip2>` | Pod | host `/etc/resolv.conf` | Comma-separated DNS servers for `/etc/resolv.conf` |
| `Sysctl=` | `--sysctl=<k=v,...>` | Pod | none | Kernel sysctls applied in the private network namespace (repeatable) |
| `Caps=` | `--caps=<cap1,cap2>` | Pod | standard nspawn set | Bounding capability set for the pod |
| `UserNS=` | `--user-ns=<mode>` | Pod | `no` | Map container UIDs to an unprivileged host range (`no`, `pick`, or `<base>[:<count>]`) |
| `Security=` | `--security=<preset>` | Pod or App | `baseline` | Security preset: `baseline`, `hardened`, or `strict` |
| `Journal=` | `--journal=<k=v,...>` | Pod | `64M` max, `8M` file | Native `journald.conf(5)` `[Journal]` settings (repeatable; `Storage=volatile` stays locked) |
| `Volume=` | `--volume=<spec>` | Pod | `mode=0755,uid=0,gid=0` | Declare `<name>,kind=empty[,mode=...,uid=...,gid=...]` or `<name>,kind=host,source=<path>[,target=...,ro=true]` (repeatable) |
| `App=` | `<image>` or `<app>=<image>` | App header | none | Start a Stage 2 application block (emits `---` between apps in `[X-Pod]`) |
| `Name=` | `--name=<app>` | App | derived from `<image>` | Override the Stage 2 application name |
| `Mount=` | `--mount=volume=<name>,target=<dst>[,ro=true]` | App | `ro` from volume | Mount a declared pod volume into the application root filesystem |
| `Bind=` | `--bind=<src>:<dst>` | App | none | Add a read-write bind mount to the application |
| `BindRO=` | `--bind-ro=<src>:<dst>` | App | none | Add a read-only bind mount to the application |
| `After=` | `--after=<app>` | App | none | Add Stage 2 `[Unit]` `After=` ordering |
| `Before=` | `--before=<app>` | App | none | Add Stage 2 `[Unit]` `Before=` ordering |
| `Requires=` | `--requires=<app>` | App | none | Add Stage 2 `[Unit]` `Requires=` dependency |
| `Memory=` | `--memory=<size>` | App | none | Set `MemoryMax=` |
| `MemoryHigh=` | `--memory-high=<size>` | App | none | Set `MemoryHigh=` |
| `NoSwap=` | `--no-swap` | App | off | Boolean (`yes|true|1|on`) setting `MemorySwapMax=0` |
| `OOMPolicy=` | `--oom-policy=<val>` | App | none | Set `OOMPolicy=` |
| `OOMScoreAdjust=` | `--oom-score-adjust=<n>` | App | none | Set `OOMScoreAdjust=` (`-1000..1000`) |
| `CPU=` | `--cpu=<pct>` | App | none | Set `CPUQuota=` |
| `Tasks=` | `--tasks=<n>` | App | none | Set `TasksMax=` |
| `LimitNOFILE=` | `--limit-nofile=<val>` | App | none | Set `LimitNOFILE=` (`infinity` or `soft[:hard]`) |
| `User=` | `--user=<user>` | App | image default | Override `User=` |
| `Group=` | `--group=<group>` | App | image default | Override `Group=` |
| `WorkingDirectory=` | `--working-dir=<path>` | App | image default | Override `WorkingDirectory=` |
| `Exec=` | `--exec=<cmd>` or `-- <cmd> <args...>` | App | image default | Override `ExecStart=` (escape literal `$` as `$$` in `Exec=`; `--` escapes both `%` and `$`) |
| `Args=` | `--args=<arg...>` | App | none | Append arguments to the image entrypoint (mutually exclusive with `Exec=`/`--exec=`/`--`) |
| `AppCaps=` | `--app-caps=<cap1,cap2|none>` | App | pod capability set | Set `CapabilityBoundingSet=` and `AmbientCapabilities=` (`none` or empty clears both) |
| `Env=` | `--env=<KEY=VAL>` | App | image default | Add an `Environment=` assignment |
| `Directive=` | `--directive=<[Unit.|Service.]Key=Value>` | App | none | Append a native `[Service]` (default) or `[Unit]` (`Unit.` prefix) directive |
| `ReadOnly=` | `--read-only` | App | off | Boolean (`yes|true|1|on`) setting `ProtectSystem=strict`, `ProtectHome=read-only`, `/tmp` tmpfs, and `ReadWritePaths=` for OCI `VOLUME` targets |
| `FailPod=` | `--fail-pod` | App | off | Boolean (`yes|true|1|on`) propagating Stage 2 exit failure to the host pod unit (`Restart=no`, `Unit.FailureAction=exit`, `Unit.FailureActionExitStatus=1`) |
| `IdleExitPod=` | `--idle-exit-pod` | App | off | Boolean (`yes|true|1|on`) exiting the pod cleanly when the Stage 2 app exits with status `0` (`Restart=on-failure`, `Unit.SuccessAction=exit`, `Unit.SuccessActionExitStatus=0`) |
| — | `---` | Delimiter | none | Close the current application block on the CLI |

## Clustering commands

`pod-runtime` dispatches `mesh-*` subcommands directly to `/usr/lib/systemd/pod-mesh-ctl`. For setup, configuration variables, and day-2 workflows, see [docs/clustering.md](clustering.md).

| Command | Description |
| --- | --- |
| `pod-runtime mesh-bootstrap` | Generate runtime mesh `systemd` units under `/run/systemd/system/`, sync firewall rules, and start the mesh sockets and reconciler |
| `pod-runtime mesh-status [--json|-j]` | Display cluster quorum, host headroom, pod ownership, and timer safety status |
| `pod-runtime mesh-config` | Print resolved local cluster configuration and timer safety flags as JSON |
| `pod-runtime mesh-evict [--reason health|voluntary] <unit>` | Veto, flush wake routes, stop, and runtime-mask `<unit>` on the local host (default `--reason voluntary`) |
| `pod-runtime mesh-unevict <unit>` | Runtime-unmask `<unit>`, reset failed state, and clear its local veto (refuses persistently `/etc`-masked units) |
| `pod-runtime mesh-stop [--wait] [--timeout <sec>] <unit>` | Stop a mobile pod cluster-wide (default wait timeout `60s`) |
| `pod-runtime mesh-start [--wait] [--timeout <sec>] <unit>` | Start a mobile pod cluster-wide (default wait timeout `60s`) |
| `pod-runtime mesh-restart [--in-place] [--timeout <sec>] <unit>` | Restart a mobile pod via voluntary peer handover if a peer fits, otherwise stop/start in-place (default timeout `60s`) |
| `pod-runtime mesh-drain [--wait] [--timeout <sec>]` | Drain all mobile pods off the local host (default wait timeout `120s`) |
| `pod-runtime mesh-undrain` | Clear local host drain state |
| `pod-runtime mesh-notify <action> <target> [v6]` | Send a cluster or local state notification (for example `drain-node local`, `undrain-node local`, `stop-pod`, `start-pod`, `wake`) |
| `pod-runtime mesh-reload-frr [--test]` | Compose runtime FRR configuration and validate (`--test`) or reload it inside `pod-bgp.service` |
| `pod-runtime mesh-compose-frr [--src <dir>] [--dst <dir>]` | Compose runtime FRR configuration with mesh peering into `/run/systemd-pod-mesh-frr` (or `--dst`) |
| `pod-runtime mesh-sync-firewall` | Synchronise `ip6tables` rules for cluster BGP peers (`POD-MESH-BGP`) and sleeping-pod wake triggers (`POD-MESH-WAKE`) |
| `pod-runtime mesh-fence-watchdog [--force]` | Fence local mobile pods and flush wake routes when `mesh-bmp.service` exits uncleanly (or immediately with `--force`) |
| `pod-runtime mesh-health <unit>` | Run Stage 2 readiness and liveness probes for `<unit>` (invoked by `mesh-health@.service`) |
| `pod-runtime mesh-pre-withdraw <unit>` | Execute the configured `POD_MESH_PRE_WITHDRAW_HOOK` before ownership withdrawal |
| `pod-runtime mesh-bmp` | Run the FRR BMP event consumer and local reconciler (invoked by `mesh-bmp.service`) |
| `pod-runtime mesh-speak` | Run the local BGP speaker (invoked by `mesh-node@.service`) |

Return to [README.md](../README.md).
