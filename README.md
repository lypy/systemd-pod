# systemd-pod

This repository implements an OCI-compatible, rkt-style pod runtime directly on top of `systemd` and `systemd-nspawn` (Debian 12 / `systemd` 252).

## Architecture

Each pod runs as a dedicated `systemd-nspawn --boot` machine ("Stage 1") containing its own inner `systemd` PID 1 and D-Bus daemon, supervising one or more Stage 2 application containers isolated by `RootDirectory=` and per-pod OverlayFS mounts.

The repository consists of two host files:

1. `host/etc/systemd/system/pod-.service.d/10-defaults.conf` is a host prefix drop-in that applies static supervisor defaults (`Type=notify`, `Slice=machine.slice`, `Delegate=yes`, `KillMode=mixed`, `PrivateIPC=yes`, `RuntimeDirectory=pods/%N`, and `ExecStopPost=-/usr/lib/systemd/pod-runtime stop`) automatically to every transient or persistent `pod-*.service` unit.
2. `host/usr/lib/systemd/pod-runtime` is a single self-contained POSIX shell executable that provides both the host toolchain and the Stage 1 in-container supervisor helpers:
   * `pod-runtime start` sets up host or private (`PrivateNetwork=yes`) networking, mounts the Stage 1 OverlayFS from an untouched Debian `debootstrap` image, emits the minimal Stage 1 supervisor units (`pod-idle.target`, `default.target`, `10-no-deps.conf` drop-ins, eight masked `sysinit.target` services, `pod-stdio@.service`, `pod-stage2-post@.service`, `pod-os-release-sync.{path,service}`), copies itself into Stage 1 with `/usr/bin/pod-exec` and `/usr/bin/pod-enter` symlinks, wires bounded volatile `journald` (`Storage=volatile`, `RuntimeMaxUse=64M`, `RuntimeMaxFileSize=8M`), mounts Stage 2 OverlayFS rootfs trees, reads `user.pod.unit` and `user.pod.env` extended attributes alongside verbatim INI overrides from `pod.app.<app>`, isolates rootless Stage 2 identities via `05-identity-env.conf` and `30-identity.conf`, registers UID 0 `<app>` aliases (`pw_shell=/usr/bin/pod-enter`) and `stage1` (`pw_shell=/bin/bash`), unregisters stale `systemd-machined` entries via D-Bus `UnregisterMachine`, and executes `systemd-nspawn --boot`.
   * `pod-runtime stop` unregisters the machine from `systemd-machined` and detaches Stage 1 and Stage 2 OverlayFS mounts.
   * `pod-runtime execute [options] <image> ...` translates rkt-style CLI arguments into `\x20`/`\n`-escaped `systemd-run` flags using direct INI `pod.app.<app>` credentials, outputting nothing on stderr/validation error.
   * `pod-runtime inspect <image>` displays resolved `.store/` path, active OverlayFS pinning status, version, origin URL, `user.pod.unit`, and `user.pod.env` extended attributes.
   * `pod-runtime seal <dir> <name> [options]` seals rootfs trees into immutable (`chattr +i`) `/var/lib/machines/.store/<image>_<version>` directories with `0s` base64 `user.pod.*` extended attributes, enforces the `ext4` 4 KiB xattr budget when `ea_inode` is absent, refuses to overwrite active OverlayFS lowerdirs, detects `/dev/stdout` and `/dev/stderr` logging for `pod-stdio@%N.service`, and flips `/var/lib/machines/<name>` atomically.
   * `pod-runtime import <oci-ref> <name> [options]` fetches Docker/OCI images via `skopeo` and `umoci`, generates `user.pod.unit` and `user.pod.env` outside the rootfs via `jq`, and seals them in-process via `pod-runtime seal`.
   * `pod-runtime gc [--status|--dry-run|--inspect <image>]` reports active, pinned, and unused `.store/` image versions and safely reclaims unreferenced versions.
   * Inside Stage 1, the copied `/usr/lib/systemd/pod-runtime` also handles `pod-exec` (`nsenter` into a running Stage 2 app), `pod-enter` (interactive `pw_shell` entry for `machinectl shell`), `stage2-post` (per-app UTS hostname stamping), and `os-release-sync` (`/etc/os-release` metadata synchronisation).

## Repository layout

```text
.
├── LICENSE
├── README.md
└── host
    ├── etc
    │   └── systemd
    │       └── system
    │           └── pod-.service.d
    │               └── 10-defaults.conf
    └── usr
        └── lib
            └── systemd
                └── pod-runtime
```

## Host installation

Install prerequisites (`systemd-container`, `attr`, `e2fsprogs`, plus `skopeo`, `umoci`, and `jq` for OCI imports) and deploy the two host files:

```sh
sudo install -m 0755 host/usr/lib/systemd/pod-runtime /usr/lib/systemd/pod-runtime
sudo install -d -m 0755 /etc/systemd/system/pod-.service.d
sudo install -m 0644 host/etc/systemd/system/pod-.service.d/10-defaults.conf \
  /etc/systemd/system/pod-.service.d/10-defaults.conf
sudo systemctl daemon-reload
```

Reserve the `pod-*.service` host unit prefix strictly for container pods so host maintenance services or timers do not inherit `10-defaults.conf`.

## Building a Stage 1 image

Stage 1 requires no repository files or post-install patching. Bootstrap a minimal Debian Bookworm tree with `systemd`, `systemd-sysv`, `dbus`, and `iproute2`, then seal it:

```sh
STAGE_ROOT="$(mktemp -d)"

sudo debootstrap \
  --variant=minbase \
  --include=systemd,systemd-sysv,dbus,iproute2 \
  bookworm "${STAGE_ROOT}" http://deb.debian.org/debian

sudo /usr/lib/systemd/pod-runtime seal "${STAGE_ROOT}" stage1-debian
```

When `pod.stage1` is omitted on a pod, `pod-runtime start` resolves `stage1-default`, `stage1-debian`, or the latest versioned `stage1-<arch>-*` image in `/var/lib/machines/`.

## Managing Stage 2 images

### Sealing a rootfs tree

```sh
sudo /usr/lib/systemd/pod-runtime seal "${TMP_ROOT}" test-ping \
  --exec="/bin/ping -c 4 127.0.0.1" \
  --version=v1
```

### Importing Docker and OCI images

```sh
sudo /usr/lib/systemd/pod-runtime import \
  docker://docker.io/library/redis:7-alpine redis-alpine

sudo /usr/lib/systemd/pod-runtime import \
  docker://docker.io/nginxinc/nginx-unprivileged:alpine nginx-unpriv-alpine
```

Supported flags: `--arch=<arch>`, `--os=<os>`, `--variant=<variant>`, `--creds=<user:pass>`, `--tls-verify=<bool>`, and `--version=<ver>`.

### Inspecting and garbage-collecting sealed images

```sh
sudo /usr/lib/systemd/pod-runtime inspect redis-alpine
sudo /usr/lib/systemd/pod-runtime gc --status
sudo /usr/lib/systemd/pod-runtime gc --dry-run
sudo /usr/lib/systemd/pod-runtime gc
```

## Running transient pods (`pod-runtime execute`)

`pod-runtime execute` emits `--collect`, optional `-p PrivateNetwork=yes`, direct-INI `-p SetCredential=...` arguments, and `/usr/lib/systemd/pod-runtime start`:

```sh
# Single image using sealed defaults
sudo systemd-run -u pod-ping $(/usr/lib/systemd/pod-runtime execute test-ping)

# Multiple images using sealed defaults in a private network namespace
sudo systemd-run -u pod-stack $(/usr/lib/systemd/pod-runtime execute \
  -n postgres-alpine redis-alpine api-v2 nginx-alpine)

# Multi-container pod with shared volumes, ordering, and command overrides
sudo systemd-run -u pod-webstack $(/usr/lib/systemd/pod-runtime execute \
  -n \
  --volume=run,kind=empty,mode=0775 \
  redis=redis-alpine --mount=volume=run,target=/run/redis --memory=128M \
    -- /usr/local/bin/docker-entrypoint.sh redis-server --port 6380 --- \
  nginx=nginx-unpriv-alpine --after=redis --mount=volume=run,target=/run/redis --memory=128M)

# Private VLAN pod with DNS and gateway
sudo systemd-run -u pod-vlan-ping $(/usr/lib/systemd/pod-runtime execute \
  --dns=1.1.1.1,8.8.8.8 \
  --net=vlan100:ifname=eth0,master=enp1s0,kind=vlan,vlan_id=100,addr=192.0.2.10/24,gw=192.0.2.1 \
  ping=test-ping -- /bin/ping 192.0.2.1)
```

### Supported `pod-runtime execute` options

| Option | Scope | Effect |
| --- | --- | --- |
| `--net=host` | Pod | Keep host network namespace (default) |
| `--net=private`, `-n` | Pod | Emit `-p PrivateNetwork=yes` |
| `--net=<id>:<k=v,...>` | Pod | Emit `-p PrivateNetwork=yes` and `net.if.<id>` |
| `--dns=<ip1,ip2>` | Pod | Emit `net.dns` |
| `--hostname=<name>` | Pod | Emit `pod.hostname` |
| `--stage1=<image>` | Pod | Emit `pod.stage1` |
| `--caps=<cap1,cap2>` | Pod | Emit `pod.caps` |
| `--journal=<k=v,...>` | Pod | Emit `pod.journal` (`RuntimeMaxUse`, `RuntimeMaxFileSize`) |
| `--volume=<name>,kind=empty[,mode=...,uid=...,gid=...]` | Pod | Emit `vol.<name>` |
| `--volume=<name>,kind=host,source=<path>[,target=...,ro=true]` | Pod | Emit `host.bind.<name>` |
| `<image>` or `<app>=<image>` | App | Open a Stage 2 application block |
| `--name=<app>` | App | Override Stage 2 application name |
| `--exec=<cmd>` or `-- <cmd> <args...>` | App | Emit `ExecStart=` reset + `ExecStart=<cmd>` |
| `--mount=volume=<name>,target=<dst>[,ro=true]` | App | Add `BindPaths=` or `BindReadOnlyPaths=` |
| `--bind=<src>:<dst>`, `--bind-ro=<src>:<dst>` | App | Add raw `BindPaths=` or `BindReadOnlyPaths=` |
| `--after=<app>`, `--before=<app>`, `--requires=<app>` | App | Add `[Unit]` ordering/dependency directive |
| `--memory=`, `--cpu=`, `--tasks=`, `--user=`, `--group=`, `--working-dir=` | App | Add corresponding `[Service]` directive |
| `--app-caps=<cap1,cap2>` | App | Add `CapabilityBoundingSet=` |
| `--env=<KEY=VAL>` | App | Add escaped `Environment=` |
| `--directive=<Key=Value>` | App | Route any native `[Unit]` or `[Service]` directive |
| `---` | Delimiter | Close the current application block |

## Persistent systemd unit format

Every `pod.app.<app>` credential uses line 1 for the image name and lines 2 onward (separated by `\n` escapes in unit files) as verbatim `[Unit]` and `[Service]` INI written directly to `20-credential.conf`:

```ini
[Unit]
Description=FRR BGP Routing Pod
After=network-online.target
Wants=network-online.target

[Service]
Restart=always
RestartSec=2s
PrivateNetwork=no

SetCredential=pod.stage1:stage1-amd64-v3
SetCredential=pod.caps:CAP_NET_ADMIN,CAP_NET_RAW,CAP_NET_BIND_SERVICE,CAP_SYS_ADMIN
SetCredential=vol.run:mode=0775,uid=106,gid=107
SetCredential=host.bind.conf:src=/etc/lypy-pod/frr,dst=/vol/conf,ro=true
SetCredential=pod.app.zebra:frr-amd64-v3\n[Service]\nExecStart=\nExecStart=/usr/lib/frr/zebra -A 127.0.0.1 -f /dev/null\nBindPaths=/vol/run:/run/frr\nBindReadOnlyPaths=/vol/conf:/etc/frr
SetCredential=pod.app.bgpd:frr-amd64-v3\n[Unit]\nAfter=zebra.service\n[Service]\nExecStart=\nExecStart=/usr/lib/frr/bgpd -A 127.0.0.1 -f /dev/null\nBindPaths=/vol/run:/run/frr\nBindReadOnlyPaths=/vol/conf:/etc/frr

ExecStart=/usr/lib/systemd/pod-runtime start

[Install]
WantedBy=multi-user.target
```

## Day-2 inspection and shell access

```sh
# Enter a specific Stage 2 container (or auto-enter on single-app pods via machinectl shell <pod>)
sudo machinectl shell bgpd@pod-bgp

# Enter Stage 1 supervisor bash directly
sudo machinectl shell stage1@pod-bgp

# Run a non-interactive command inside a running Stage 2 container
sudo systemd-run -M pod-bgp -q --collect --pipe --wait \
  pod-exec bgpd vtysh -c "show bgp summary"

# Tail logs for a specific Stage 2 service
sudo journalctl -M pod-bgp -u bgpd.service -f
```
