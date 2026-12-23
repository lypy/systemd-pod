# systemd-pod

`systemd-pod` runs OCI containers and multi-container pods as native `systemd` services on top of `systemd-nspawn` (`systemd` 252+). There is no separate container daemon: you start, stop, inspect, and read logs from pods with `systemctl`, `machinectl`, and `journalctl`.

## Installation

Download the `.deb` (Debian or Ubuntu) or `.rpm` (Fedora or RHEL-compatible) package from [GitHub Releases](https://github.com/lypy/systemd-pod/releases):

```sh
# Debian / Ubuntu (replace <version> with the release tag without leading 'v', for example 0.5.0)
curl -fsSLO "https://github.com/lypy/systemd-pod/releases/download/v<version>/systemd-pod_<version>_all.deb"
sudo apt-get update
sudo apt-get install -y "./systemd-pod_<version>_all.deb"
```

```sh
# Fedora / RHEL-compatible
curl -fsSLO "https://github.com/lypy/systemd-pod/releases/download/v<version>/systemd-pod-<version>-1.noarch.rpm"
sudo dnf install -y "./systemd-pod-<version>-1.noarch.rpm"
```

Optional tools (`skopeo`, `umoci`, `jq`, `mmdebstrap` or `debootstrap`, and `python3`) are listed as package `Recommends`. Reserve the `pod-*.service` unit prefix on the host for container pods. See [docs/reference.md](docs/reference.md#manual-installation) for manual installation from git.

## Quickstart

1. Build the base runtime image once:

```sh
sudo /usr/lib/systemd/pod-runtime init-stage1
```

2. Import an OCI image from a registry:

```sh
sudo /usr/lib/systemd/pod-runtime import \
  docker://docker.io/nginxinc/nginx-unprivileged:alpine nginx-unpriv-alpine
```

3. Start a transient pod and publish TCP port `8080` on the host:

```sh
sudo systemd-run -u pod-nginx $(/usr/lib/systemd/pod-runtime execute \
  --publish=8080:8080 nginx-unpriv-alpine)
```

4. Test the service, view its logs, and stop it:

```sh
curl -fsS http://127.0.0.1:8080
sudo journalctl -M pod-nginx -f
sudo systemctl stop pod-nginx.service
```

## Persistent pods

Define long-running pods as standard `systemd` unit files named `pod-<name>.service`. All containers in the same pod share a network and any declared pod volumes.

```ini
# /etc/systemd/system/pod-web.service
[Unit]
Description=Redis and Nginx web pod
After=network-online.target
Wants=network-online.target

[Service]
Restart=always
RestartSec=2s
PrivateNetwork=yes
ExecStart=/usr/lib/systemd/pod-runtime execute

[Install]
WantedBy=multi-user.target

[X-Pod]
Security=hardened
Publish=8080:8080
Volume=shared,kind=empty,mode=0775

App=redis=redis-alpine
Memory=128M
Mount=volume=shared,target=/run/shared

App=nginx=nginx-unpriv-alpine
After=redis
Memory=128M
Mount=volume=shared,target=/run/shared
```

Import the `redis-alpine` image if it is not present yet, then enable and start the unit like any other `systemd` service:

```sh
sudo /usr/lib/systemd/pod-runtime import \
  docker://docker.io/library/redis:7-alpine redis-alpine

sudo systemctl daemon-reload
sudo systemctl enable --now pod-web.service
```

Every `[X-Pod]` key has an equivalent CLI flag on `pod-runtime execute`. See [docs/reference.md](docs/reference.md) for the complete option list.

## Everyday commands

Manage running pods and local images with standard `systemd` tools and `pod-runtime` subcommands:

```sh
# List running pods and local images
machinectl list
sudo machinectl list-images

# Check service status and read logs
sudo systemctl status pod-web.service
sudo journalctl -M pod-web
sudo journalctl -M pod-web -u nginx.service -f

# Open an interactive shell inside a container (or the pod supervisor)
sudo machinectl shell nginx@pod-web
sudo machinectl shell pod-nginx
sudo machinectl shell stage1@pod-web

# Run a single command inside a running container
sudo systemd-run -M pod-web -q --collect --pipe --wait \
  pod-exec redis redis-cli ping

# Inspect stored image metadata and clean up unused image versions
sudo /usr/lib/systemd/pod-runtime inspect nginx-unpriv-alpine
sudo /usr/lib/systemd/pod-runtime gc --status
sudo /usr/lib/systemd/pod-runtime gc --dry-run
sudo /usr/lib/systemd/pod-runtime gc
```

## Capabilities and further reading

- **Networking and port publishing**: use host networking, private network namespaces with TCP `Publish=` forwarding, 802.1Q VLAN interfaces, or custom in-pod `systemd-networkd` configuration.
- **Security and isolation**: choose between `baseline`, `hardened`, and `strict` presets, read-only root filesystems (with OCI `VOLUME` directories kept writable), and unprivileged UID mapping (`UserNS=pick`).
- **Registry-free local images**: seal any local root filesystem directory straight into the image store with `pod-runtime seal`.
- **Multi-host failover**: optional deterministic BGP clustering (`pod-mesh-ctl`) provides automatic failover across three or more hosts with no external database, alongside clean planned handovers and on-demand sleeping pods that wake on incoming traffic.

| Document | When to read it |
| --- | --- |
| [docs/reference.md](docs/reference.md) | Looking up `[X-Pod]` keys, `pod-runtime` CLI commands and flags, manual installation from git, or custom Stage 1 image builds |
| [docs/architecture.md](docs/architecture.md) | Understanding the three-stage pod lifecycle, image store layout, security presets, port publishing, and container logging |
| [docs/clustering.md](docs/clustering.md) | Setting up multi-host failover across three or more hosts, moving or draining workloads, configuring sleeping pods, and running day-2 cluster operations |
| [docs/clustering-protocol.md](docs/clustering-protocol.md) | Diving into the BGP failover protocol, route reflection, fencing rules, `POD_MESH_*` environment variables, and generated cluster units |
| [tla/v05/README.md](tla/v05/README.md) | Reviewing the `0.5.0` TLA+ protocol specifications and TLC verification suite (see [tla/v04/README.md](tla/v04/README.md) for the `0.4.2` suite) |
