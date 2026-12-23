# Reference

Complete command-line and `[X-Pod]` reference for `pod-runtime`, along with manual installation and Stage 1 build instructions.

## Manual installation

To install from a git checkout instead of a prebuilt `.deb` or `.rpm` package, install the host dependencies and copy the three host files into place:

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

Packaged installations place `10-defaults.conf` in `/usr/lib/systemd/system/pod-.service.d/10-defaults.conf`. Reserve the `pod-*.service` prefix on the host for pods so unrelated units do not inherit `10-defaults.conf`. For multi-host clustering setup, `pod-mesh-ctl` commands, and `POD_MESH_*` settings, see [docs/clustering.md](clustering.md) and [docs/clustering-protocol.md](clustering-protocol.md).

## Image commands

### `pod-runtime init-stage1`

Bootstraps and seals a minimal Debian Stage 1 image (`mmdebstrap` when installed, with `debootstrap` as fallback):

```sh
sudo /usr/lib/systemd/pod-runtime init-stage1
```

Supported flags:

| Flag | Default | Description |
| --- | --- | --- |
| `--suite=<suite>` | `bookworm` | Debian suite to bootstrap |
| `--mirror=<url>` | `http://deb.debian.org/debian` | Package mirror URL |
| `--name=<image-name>` | `stage1-debian` | Resulting image name in `/var/lib/machines` |
| `--include=<pkg1,pkg2,...>` | none | Extra Debian packages to install into Stage 1 |
| `--arch=<arch>` | host architecture | Target Debian architecture |
| `--version=<tag>` | timestamp | Explicit store version tag |
| `--builder=<mode>` | `auto` | Bootstrap tool to use (`auto`, `mmdebstrap`, or `debootstrap`) |

When `Stage1=` (`--stage1=`) is omitted, `pod-runtime execute` looks up `stage1-default`, `stage1-debian`, or the latest versioned `stage1-<arch>-*` (or `stage1-*`) entry in `/var/lib/machines/`.

To build a Stage 1 image without `init-stage1`:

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

## Transient pod examples

`pod-runtime execute` validates arguments and emits `systemd-run` flags (`--collect`, `-p PrivateNetwork=yes` when needed, `-p SetCredential=pod.spec:...`, and `/usr/lib/systemd/pod-runtime execute`):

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

## Unified `[X-Pod]` and `pod-runtime execute` option reference

In `[X-Pod]` unit sections, pod-level keys must appear before the first `App=` line in each file (drop-in files reset section state per file). Trailing `\` continuations fold with a single space, skipping intervening `#` or `;` comment lines. In `pod-runtime execute`, separate multiple application blocks with `---`.

| `[X-Pod]` key | `pod-runtime execute` token | Scope | Default | Description |
| --- | --- | --- | --- | --- |
| `Stage1=` | `--stage1=<image>` | Pod | auto-resolved `stage1-*` | Stage 1 supervisor image name |
| `Hostname=` | `--hostname=<name>` | Pod | pod `INVOCATION_ID` | Set and preserve hostname across Stage 1 and Stage 2 |
| `Net=` | `--net=<val>`, `-n` | Pod | `host` | `host`, `private` (`-n`), or `<id>:<k=v,...>` for an 802.1Q VLAN (`kind=vlan` only) |
| `Publish=` | `--publish=<spec>` | Pod or App | none | Forward TCP ports from the host to pod loopback (`auto`/`exposed`, `<port>`, `<hport>:<cport>`, `<ip>:<hport>:<cport>`, `[<ipv6>]:<hport>:<cport>`, optional `/tcp`; implies private networking; UDP is unsupported) |
| `DNS=` | `--dns=<ip1,ip2>` | Pod | host `/etc/resolv.conf` | Comma-separated DNS servers for `/etc/resolv.conf` |
| `Sysctl=` | `--sysctl=<k=v,...>` | Pod | none | Kernel sysctls applied in the private network namespace (repeatable) |
| `Caps=` | `--caps=<cap1,cap2>` | Pod | standard nspawn set | Bounding capability set for the pod |
| `UserNS=` | `--user-ns=<mode>` | Pod | `no` | Map container UIDs to an unprivileged host range (`no`, `pick`, or `<base>[:<count>]`) |
| `Security=` | `--security=<preset>` | Pod or App | `baseline` | Security preset: `baseline` (default Stage 2 seccomp deny list), `hardened`, or `strict` |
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
| `NoSwap=` | `--no-swap` | App | off | Boolean (`yes\|true\|1\|on`) setting `MemorySwapMax=0` |
| `OOMPolicy=` | `--oom-policy=<val>` | App | none | Set `OOMPolicy=` |
| `OOMScoreAdjust=` | `--oom-score-adjust=<n>` | App | none | Set `OOMScoreAdjust=` (`-1000..1000`) |
| `CPU=` | `--cpu=<pct>` | App | none | Set `CPUQuota=` |
| `Tasks=` | `--tasks=<n>` | App | none | Set `TasksMax=` |
| `LimitNOFILE=` | `--limit-nofile=<val>` | App | none | Set `LimitNOFILE=` (`infinity` or `soft[:hard]`) |
| `User=` | `--user=<user>` | App | image default | Override `User=` |
| `Group=` | `--group=<group>` | App | image default | Override `Group=` |
| `WorkingDirectory=` | `--working-dir=<path>` | App | image default | Override `WorkingDirectory=` |
| `Exec=` | `--exec=<cmd>` or `-- <cmd> <args...>` | App | image default | Override `ExecStart=` (escape literal `$` as `$$` in `Exec=`; `--` escapes both `%` and `$`) |
| `Args=` | `--args=<arg...>` | App | none | Append arguments to `user.pod.entrypoint` (mutually exclusive with `Exec=`/`--exec=`/`--`) |
| `AppCaps=` | `--app-caps=<cap1,cap2\|none>` | App | pod capability set | Set `CapabilityBoundingSet=` and `AmbientCapabilities=` (`none` or empty clears both) |
| `Env=` | `--env=<KEY=VAL>` | App | image default | Add an `Environment=` assignment |
| `Directive=` | `--directive=<[Unit.\|Service.]Key=Value>` | App | none | Append a native `[Service]` (default) or `[Unit]` (`Unit.` prefix) directive |
| `ReadOnly=` | `--read-only` | App | off | Boolean (`yes\|true\|1\|on`) setting `ProtectSystem=strict`, `ProtectHome=read-only`, `/tmp` tmpfs, and `ReadWritePaths=` for OCI `VOLUME` targets |
| `FailPod=` | `--fail-pod` | App | off | Boolean (`yes\|true\|1\|on`) propagating Stage 2 exit failure to the host pod unit (`Restart=no`, `Unit.FailureAction=exit`, `Unit.FailureActionExitStatus=1`) |
| `IdleExitPod=` | `--idle-exit-pod` | App | off | Boolean (`yes\|true\|1\|on`) exiting the pod cleanly when the Stage 2 app exits with status `0` (`Restart=on-failure`, `Unit.SuccessAction=exit`, `Unit.SuccessActionExitStatus=0`) |
| — | `---` | Delimiter | none | Close the current application block on the CLI |

## Clustering commands

`pod-runtime` dispatches `mesh-*` subcommands directly to `/usr/lib/systemd/pod-mesh-ctl`:

| Command | Description |
| --- | --- |
| `pod-runtime mesh-bootstrap` | Generate runtime mesh `systemd` units under `/run/systemd/system/`, sync firewall rules, and start the mesh sockets and reconciler |
| `pod-runtime mesh-status [--json\|-j]` | Display cluster quorum, host headroom, pod ownership, VIP interlock state, and timer safety status |
| `pod-runtime mesh-config` | Print resolved local cluster configuration and timing safety flags as JSON |
| `pod-runtime mesh-evict [--sticky] [--reason health\|voluntary] <unit>` | Veto, flush wake routes, stop, and runtime-mask `<unit>` on the local host (default `--reason voluntary`) |
| `pod-runtime mesh-unevict <unit>` | Runtime-unmask `<unit>`, reset failed state, and clear its local veto |
| `pod-runtime mesh-notify <action> <target> [v6]` | Send a cluster or local state notification (for example `drain-node local`, `undrain-node local`, `refresh-capacity local`, `stop-cluster`, `start-cluster`, `wake`) |
| `pod-runtime mesh-reload-frr [--test]` | Compose runtime FRR configuration and validate (`--test`) or reload it inside `pod-bgp.service` |
| `pod-runtime mesh-compose-frr [--src <dir>] [--dst <dir>]` | Compose the runtime FRR configuration with mesh peering into `/run/systemd-pod-mesh-frr` (or `--dst`) |
| `pod-runtime mesh-sync-firewall` | Synchronise `ip6tables` rules for cluster BGP peers (`POD-MESH-BGP`) and sleeping-pod wake triggers (`POD-MESH-WAKE`) |
| `pod-runtime mesh-fence-watchdog [--force]` | Fence local mobile pods and flush wake routes when `mesh-bmp.service` exits uncleanly (or immediately with `--force`) |
| `pod-runtime mesh-health <unit>` | Run Stage 2 readiness and liveness probes for `<unit>` (invoked by `mesh-health@.service`) |
| `pod-runtime mesh-pre-withdraw <unit>` | Execute the configured `POD_MESH_PRE_WITHDRAW_HOOK` before ownership withdrawal |
| `pod-runtime mesh-bmp` | Run the FRR BMP event consumer and local reconciler (invoked by `mesh-bmp.service`) |
| `pod-runtime mesh-speak` | Run the local SAFI 133 BGP speaker (invoked by `mesh-node@.service`) |

For clustering workflows and `POD_MESH_*` environment variables, see [docs/clustering.md](clustering.md) and [docs/clustering-protocol.md](clustering-protocol.md).

Return to [README.md](../README.md) or read [docs/architecture.md](architecture.md) for architecture details.
