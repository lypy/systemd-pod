# Architecture and runtime internals

`systemd-pod` implements an OCI-compatible, [rkt](https://github.com/rkt)-style three-stage pod model on `systemd` and `systemd-nspawn` (`systemd` 252+).

## Three-stage lifecycle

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

## Host components

`systemd-pod` installs three host artefacts:

- `/usr/lib/systemd/pod-runtime` handles image bootstrap, OCI import, sealing, garbage collection, command-line compilation, Stage 0 pod startup, and in-pod helper subcommands (`pod-exec` and `pod-enter`).
- `/usr/lib/systemd/pod-mesh-ctl` is a Python 3 standard-library helper for optional stateless causal MP-BGP SAFI 133 clustering (see [docs/clustering.md](clustering.md) and [docs/clustering-protocol.md](clustering-protocol.md)). All runtime state (including `owned-epoch/`, `grants/`, `split-voids/`, and per-boot anchor cooldown markers `anchor-boot-start` and `anchor-boot-ready`) lives strictly under `/run/systemd-pod-mesh/` with no persistent disk database, and the `pod-wake0` dummy interface handles same-host lazy-pod wakeups.
- `10-defaults.conf` (`/usr/lib/systemd/system/pod-.service.d/10-defaults.conf` for packages, or `/etc/systemd/system/pod-.service.d/10-defaults.conf` for manual installs) applies `Type=notify`, `Slice=machine.slice`, `Delegate=yes`, `KillMode=mixed`, `PrivateIPC=yes`, `PrivateMounts=yes`, `RuntimeDirectory=pods/%N`, `Environment=POD_NAME=%N`, and silent `UnregisterMachine` `ExecStartPre=`/`ExecStopPost=` hooks to every `pod-*.service` unit.

## Image store and extended attributes

Images live as immutable directory trees under `/var/lib/machines/.store/<image>_<version>` (`chattr +i`) with symlinks at `/var/lib/machines/<image>`. Image metadata is stored in extended attributes on the store directory inode rather than sidecar files:

| Extended attribute | Contents |
| --- | --- |
| `user.pod.version` | Store version tag |
| `user.pod.unit` | Sealed Stage 2 unit drop-in (`10-image.conf`), including `ExecStart=`, `WorkingDirectory=`, `User=`, `Group=`, `KillSignal=`, non-default `Limit*=`, and `OOMScoreAdjust=` |
| `user.pod.env` | Sealed environment file loaded into the Stage 2 unit |
| `user.xdg.origin.url` | Source registry reference or origin URL |
| `user.pod.arch` | OCI image architecture (and optional variant) |
| `user.pod.digest` | Full 64-character `sha256:...` OCI manifest digest |
| `user.pod.label.version` | `org.opencontainers.image.version` label when present |
| `user.pod.label.revision` | `org.opencontainers.image.revision` label when present |
| `user.pod.expose` | Comma-separated TCP ports from OCI `ExposedPorts` |
| `user.pod.volumes` | Comma-separated paths from OCI `Volumes` |
| `user.pod.entrypoint` | Resolved and systemd-escaped OCI `Entrypoint` used by `Args=` |
| `user.pod.healthcheck` | Compact JSON OCI `Healthcheck` object used as fallback by `pod-mesh-ctl` |

On ext2/ext3/ext4 filesystems without `ea_inode`, `pod-runtime seal` checks that the combined attribute metadata stays within a 3800-byte inline xattr budget before writing.

## Networking and port publishing

- VLAN-only interfaces and event-driven netns setup: `Net=` / `--net=<id>:<k=v,...>` accepts `kind=vlan` only. Stage 0 and Stage 1 wait for netlink `ip monitor link` events rather than polling `/sys/class/net` with `sleep`, and `UserNS=pick` coordinates interface movement and `Publish=` proxy attachment through a dual-FIFO netns rendezvous (`/run/pod-netns-sync/ready.fifo` and `done.fifo`).
- `JoinsNamespaceOf=` under `UserNS=pick`: when `UserNS=pick` runs without `Net=private`, `Net=<id>:...`, or `Sysctl=`, `pod-runtime` does not pass `--private-network` to `systemd-nspawn`, preserving joined host unit network namespaces.
- Stage 1 `systemd-networkd` gating: Stage 1 masks `systemd-networkd.service` and `systemd-networkd.socket` in host-network or `Net=<id>:...` pods. In private-network pods without `Net=<id>:...`, Stage 1 enables `systemd-networkd` with `DefaultDependencies=no` drop-ins and bind-mounts `/etc/resolv.conf` read-only into Stage 2 only when `.network` or `.netdev` files exist in `/etc/systemd/network` (baked into Stage 1 or host-bound).
- TCP port publishing (`Publish=` / `--publish=`): Stage 0 launches `/usr/bin/systemd-socket-activate` in the host network namespace (`/proc/1/ns/net`), which invokes `/lib/systemd/systemd-socket-proxyd` inside the pod network namespace targeting `127.0.0.1:<cport>`. Under `UserNS=pick`, a Stage 0 watcher locates the Stage 1 network namespace before spawning the proxy. Because proxies run inside the pod service cgroup (`KillMode=mixed`), stopping `pod-<name>.service` closes every listening socket without transient host unit files. UDP publishing is unsupported.

## Stage 2 isolation and OCI alignment

- Baseline seccomp filtering: `Security=baseline` applies `SystemCallArchitectures=native`, `SystemCallFilter=~@clock @cpu-emulation @debug @module @obsolete @raw-io @reboot @swap`, and `SystemCallErrorNumber=EPERM` to Stage 2 services. `hardened` adds `NoNewPrivileges=yes`, kernel/clock/control-group/namespace protections, `@mount` filtering, and `~CAP_SYS_PTRACE`. `strict` enables `UserNS=pick` by default, `ProtectSystem=strict`, `ProtectHome=read-only`, `ProtectKernelTunables=yes`, address family restrictions, and an empty capability bounding set unless overridden with `AppCaps=`.
- Filesystem parity across `UserNS=no` and `UserNS=pick`: Stage 1 generates `/etc/hosts` (including `127.0.1.1 <hostname>`) and copies it into every Stage 2 rootfs. Stage 2 containers inherit Stage 1's masked `/proc`, read-only `/sys`, shared `/dev/shm`, and `/dev/net/tun` when present on the host. Each application receives a per-app `/run` tmpfs seeded from the image's `/run` directory skeleton and `systemd-tmpfiles --create` when `tmpfiles.d` files exist.
- Explicit `Hostname=`: when `Hostname=` (`--hostname=`) is set, Stage 2 keeps `ProtectHostname=yes` and skips `pod-stage2-post@<app>.service` so the explicit hostname is not overwritten with the Stage 2 `InvocationID`.
- OCI `VOLUME` paths under read-only roots: when `ReadOnly=yes` or `Security=strict` is active, any path in `user.pod.volumes` not bound by a user `Mount=` or `Bind=` receives `ReadWritePaths=-<path>`, allowing writes into the ephemeral Stage 2 overlay upper layer while preserving image ownership and initial files.

## Logging and `/dev/stdout` bridging

Each pod runs an inner `systemd-journald` instance configured with `Storage=volatile`, `RuntimeMaxUse=64M`, and `RuntimeMaxFileSize=8M` under `/run/log/journal`.

Some OCI images (for example, `nginx` or `httpd`) open `/dev/stdout` or `/dev/stderr` by path, which fails with `ENXIO` on a `journald` stream socket. During `pod-runtime seal` and `pod-runtime import`, `pod-runtime` scans symlinks and configuration files for references to `/dev/stdout`, `/dev/stderr`, or `/proc/*/fd/[12]` and injects `pod-stdio@%N.service` into `user.pod.unit`, creating a per-application FIFO bridge to `systemd-journald` tagged with `POD_UNIT=<pod>`.

Return to [README.md](../README.md) or view [docs/reference.md](reference.md).
