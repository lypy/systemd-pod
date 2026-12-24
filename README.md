# systemd-pod

`systemd-pod` runs OCI containers and multi-container pods as native `systemd` services on top of `systemd-nspawn` (`systemd` 252+). There is no separate container daemon: start, stop, inspect, and read logs from pods with `systemctl`, `machinectl`, and `journalctl`.

## Installation

Download the `.deb` (Debian or Ubuntu) or `.rpm` (Fedora or RHEL-compatible) package from [GitHub Releases](https://github.com/lypy/systemd-pod/releases), or build the Arch Linux package from `packaging/arch/PKGBUILD`.

```sh
# Debian / Ubuntu (replace <version> with the release tag without leading 'v')
curl -fsSLO "https://github.com/lypy/systemd-pod/releases/download/v<version>/systemd-pod_<version>_all.deb"
sudo apt-get update
sudo apt-get install -y "./systemd-pod_<version>_all.deb"
```

```sh
# Fedora / RHEL-compatible
curl -fsSLO "https://github.com/lypy/systemd-pod/releases/download/v<version>/systemd-pod-<version>-1.noarch.rpm"
sudo dnf install -y "./systemd-pod-<version>-1.noarch.rpm"
```

```sh
# Arch Linux (from a git checkout)
cd packaging/arch
makepkg -si
```

Required host tools are installed automatically by the package (`systemd` / `systemd-container` 252+, `attr`, `e2fsprogs`, `iproute2`, `util-linux`, `awk`, `coreutils`, `findutils`, `sed`, and `procps`). Optional tools are listed as package recommends or optdepends: `skopeo`, `umoci`, and `jq` (for `pod-runtime import`), `mmdebstrap` or `debootstrap` (for `pod-runtime init-stage1`), and `python3` (for `pod-mesh-ctl` clustering).

Reserve the `pod-*.service` unit prefix on the host for container pods. See [docs/reference.md](docs/reference.md#manual-installation) for manual installation from git.

## Quickstart

1. Build the base Stage 1 runtime image once:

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

4. Test the service, read its logs, and stop it:

```sh
curl -fsS http://127.0.0.1:8080
sudo journalctl -M pod-nginx -f
sudo systemctl stop pod-nginx.service
```

## Persistent pods

Define long-running pods as standard `systemd` unit files named `pod-<name>.service`. Containers inside the same pod share a network namespace and any declared pod volumes.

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

Import the `redis-alpine` image if it is not yet present, then enable and start the unit:

```sh
sudo /usr/lib/systemd/pod-runtime import \
  docker://docker.io/library/redis:7-alpine redis-alpine

sudo systemctl daemon-reload
sudo systemctl enable --now pod-web.service
```

Every `[X-Pod]` key has an equivalent CLI flag on `pod-runtime execute`. See [docs/reference.md](docs/reference.md) for the complete option list.

## Everyday commands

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

# Inspect stored image metadata and prune unused image versions
sudo /usr/lib/systemd/pod-runtime inspect nginx-unpriv-alpine
sudo /usr/lib/systemd/pod-runtime gc --status
sudo /usr/lib/systemd/pod-runtime gc --dry-run
sudo /usr/lib/systemd/pod-runtime gc
```

## Further reading

| Document | Contents |
| --- | --- |
| [docs/reference.md](docs/reference.md) | Manual installation from git, image build and `seal`/`import`/`gc` commands, `[X-Pod]` and CLI reference, networking, security presets, mounts, logging, and `mesh-*` command summary |
| [docs/clustering.md](docs/clustering.md) | Multi-host failover installation, route-reflector setup, `POD_MESH_*` configuration reference, anti-affinity, sleeping pods, health probes, day-2 operations, and troubleshooting |
| [tla/v05/README.md](tla/v05/README.md) | TLA+ protocol specifications and TLC verification suite |
