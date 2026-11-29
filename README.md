# systemd-pod

This repository implements an OCI-compatible, [rkt](https://github.com/rkt)-style pod runtime directly on top of `systemd` and `systemd-nspawn` (`systemd` 252+).

Images live sym linked under `/var/lib/machines` with a CAS under `/var/lib/machines/.store/<image>_<version>` as read-only directory trees. Image configuration is stored in extended attributes on the directory inode in the CAS.

## Installation

The repository contains two files for the host:

* `host/usr/lib/systemd/pod-runtime` manages image import, sealing, garbage collection, command-line compilation, pod lifecycle, and in-container helper actions (stage 0).
* `host/etc/systemd/system/pod-.service.d/10-defaults.conf` applies unit settings (`Type=notify`, `Slice=machine.slice`, `Delegate=yes`, `KillMode=mixed`, `PrivateIPC=yes`, `PrivateMounts=yes`, `RuntimeDirectory=pods/%N`, `Environment=POD_NAME=%N`, and silent `UnregisterMachine` `ExecStartPre=`/`ExecStopPost=` hooks) to every `pod-*.service` unit.

Install the host packages and copy both files into place:

```sh
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  systemd-container attr e2fsprogs skopeo umoci jq

sudo install -m 0755 host/usr/lib/systemd/pod-runtime /usr/lib/systemd/pod-runtime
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
SetCredential=host.bind.conf:src=/etc/lypy-pod/frr,dst=/vol/conf,ro=true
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

 |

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
