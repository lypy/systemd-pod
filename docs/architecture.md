# Architecture

`systemd-pod` runs OCI containers using a [rkt](https://github.com/rkt)-style three-stage pod model built directly on `systemd` and `systemd-nspawn` (`systemd` 252+).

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

- **Stage 0 (Host)**: `pod-<name>.service` runs `pod-runtime execute`, which resolves images, prepares overlays and networking, and launches the pod.
- **Stage 1 (Pod supervisor)**: `systemd-nspawn` boots a minimal Debian `systemd` instance (PID 1) holding the pod's shared network, volumes, and optional user namespace.
- **Stage 2 (Applications)**: each container runs as its own `<app>.service` inside Stage 1, with `RootDirectory=`, cgroup limits, and `Security=` hardening applied.

## Host components

`systemd-pod` installs three host artefacts:

- **`/usr/lib/systemd/pod-runtime`**: builds Stage 1 images, imports or seals OCI images, runs garbage collection, launches pods in Stage 0, and provides the in-pod `pod-exec` and `pod-enter` helpers.
- **`/usr/lib/systemd/pod-mesh-ctl`**: optional Python 3 helper (standard library only) for deterministic BGP-based multi-host failover (see [docs/clustering.md](clustering.md) and [docs/clustering-protocol.md](clustering-protocol.md)). All runtime state is kept ephemerally in memory and under `/run`, with no disk database.
- **`10-defaults.conf`**: installed at `/usr/lib/systemd/system/pod-.service.d/10-defaults.conf` (packages) or `/etc/systemd/system/pod-.service.d/10-defaults.conf` (manual installs). It configures every `pod-*.service` unit with `Type=notify`, `Slice=machine.slice`, `Delegate=yes`, `KillMode=mixed`, `PrivateIPC=yes`, `PrivateMounts=yes`, `RuntimeDirectory=pods/%N`, `Environment=POD_NAME=%N`, and `ExecStartPre=`/`ExecStopPost=` hooks that silently clear stale `machined` registrations via `UnregisterMachine`.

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
| `user.pod.entrypoint` | Resolved and `systemd`-escaped OCI `Entrypoint` used by `Args=` |
| `user.pod.healthcheck` | Compact JSON OCI `Healthcheck` object used as a fallback health check by `pod-mesh-ctl` |

On `ext2`/`ext3`/`ext4` filesystems without `ea_inode`, `pod-runtime seal` checks that the combined metadata fits within a 3800-byte inline extended-attribute budget before writing.

## Networking and port publishing

- **802.1Q VLAN interfaces**: `Net=<id>:<k=v,...>` (`--net=`) supports `kind=vlan` subinterfaces. Interface creation and namespace handover are event-driven (using `ip monitor link` and synchronised namespace setup under `UserNS=pick`) rather than polling with fixed sleeps, keeping startup fast and deterministic.
- **Joined host network namespaces**: when `UserNS=pick` is used without `Net=private`, `Net=<id>:...`, or `Sysctl=`, `pod-runtime` omits `--private-network` so `JoinsNamespaceOf=` continues to share another host unit's network namespace.
- **In-pod `systemd-networkd`**: Stage 1 masks `systemd-networkd` in host-network and VLAN pods. In `Net=private` pods without `Net=<id>:...`, Stage 1 enables `systemd-networkd` only when `.network` or `.netdev` files exist in `/etc/systemd/network` (baked into Stage 1 or host-bound), and shares `/etc/resolv.conf` read-only with Stage 2 apps.
- **TCP port publishing (`Publish=` / `--publish=`)**: Stage 0 binds the host port with `systemd-socket-activate` and forwards connections into the pod loopback (`127.0.0.1:<cport>`) using `systemd-socket-proxyd` (supporting both `UserNS=no` and `UserNS=pick`). Because each proxy runs inside the pod service cgroup (`KillMode=mixed`), stopping `pod-<name>.service` closes every listening socket cleanly without leaving transient host units behind. UDP publishing is unsupported.

## Stage 2 isolation and OCI alignment

- **Security presets (`Security=`)**:
  - `baseline` (default): applies `SystemCallArchitectures=native`, `SystemCallErrorNumber=EPERM`, and a seccomp deny list (`~@clock @cpu-emulation @debug @module @obsolete @raw-io @reboot @swap`).
  - `hardened`: adds `NoNewPrivileges=yes`, kernel/clock/cgroup/namespace protections (`ProtectKernelModules=`, `ProtectKernelLogs=`, `ProtectControlGroups=`, `ProtectClock=`, `RestrictSUIDSGID=`, `RestrictNamespaces=`, `LockPersonality=`), `@mount` filtering, and drops `CAP_SYS_PTRACE` (unless `AppCaps=` is set).
  - `strict`: enables `UserNS=pick` by default when set at pod level, enforces read-only root and home (`ProtectSystem=strict`, `ProtectHome=read-only`, ephemeral `/tmp`), sets `ProtectKernelTunables=yes`, restricts address families (`AF_UNIX AF_INET AF_INET6 AF_NETLINK`), enables `PrivateDevices=yes` (under `UserNS=no`), and clears capabilities unless overridden with `AppCaps=`.
- **Consistent filesystem environment (`UserNS=no` and `UserNS=pick`)**: Stage 1 generates `/etc/hosts` (including `127.0.1.1 <hostname>`) for every container, and each Stage 2 app inherits the pod's masked `/proc`, read-only `/sys`, shared `/dev/shm`, and `/dev/net/tun` when present on the host.
- **Per-application `/run` tmpfs**: each container gets a writable `/run` tmpfs initialised from the image's `/run` directory skeleton and any `tmpfiles.d` rules.
- **Explicit `Hostname=` preservation**: when `Hostname=` (`--hostname=`) is set, Stage 2 keeps `ProtectHostname=yes` and preserves that hostname rather than replacing it with the pod's `InvocationID`.
- **Writable OCI `VOLUME` paths under read-only roots**: when `ReadOnly=yes` or `Security=strict` is active, any path listed in `user.pod.volumes` not already bound by `Mount=` or `Bind=` receives `ReadWritePaths=-<path>`, allowing writes into the ephemeral Stage 2 overlay while preserving image files and ownership.

## Logging and `/dev/stdout` bridging

Each pod runs an inner `systemd-journald` instance under `/run/log/journal` with `Storage=volatile`, `RuntimeMaxUse=64M`, and `RuntimeMaxFileSize=8M` (configurable via `Journal=`, while `Storage=volatile` stays locked).

Some applications (for example, `nginx` or `httpd`) open `/dev/stdout` or `/dev/stderr` by path, which fails with `ENXIO` on a `journald` stream socket. To handle this cleanly, `pod-runtime import` wires up a per-application FIFO bridge (`pod-stdio@%N.service`) to `systemd-journald` automatically, and `pod-runtime seal` injects it whenever it detects symlinks or configuration references to `/dev/stdout`, `/dev/stderr`, or `/proc/*/fd/[12]`. Journal entries from both the application and bridge are tagged with `POD_UNIT=<pod>`.

Return to [README.md](../README.md) or view [docs/reference.md](reference.md).
