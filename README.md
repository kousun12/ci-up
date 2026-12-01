# ci-up

Bootstrap a fresh Ubuntu 24.04+ bare-metal Linux machine as a fast, trusted CI and build node—with container runtimes, modern JS/TS and Python toolchains, kernel tuning, Tailscale, local NVMe cache directories, and optional single-node k3s for ephemeral GitHub Actions runners (ARC).

## Quick start

SSH into the new Ubuntu 24.04 server, clone this repo (or download the archive), and preview before running:

```sh
git clone https://github.com/kousun12/ci-up.git
cd ci-up
./bootstrap.sh --dry-run
./bootstrap.sh --hostname ci-1 --with-k3s
```

Run as `root` or as a `sudo` user. System packages, kernel tuning, Docker, and services are installed as root, while user-space tools (`zsh` config, `nvm`/Node, `pnpm`, Bun, `uv`/Python, `fx`, `k9s`, `~/.kube/config`) are installed under a non-root user—**`zo` by default** (override with `--user NAME` or `CI_USER`). If that user does not exist yet, `bootstrap.sh` creates it with passwordless `sudo`, `docker` group access, and SSH keys synced from `/root/.ssh/authorized_keys` (and the invoking user's `~/.ssh/authorized_keys`).

> **Tip for dual-NVMe servers:** If your machine has an unmounted second NVMe drive (check with `lsblk`), mount it at `/srv/ci` with XFS reflinks *before* running `bootstrap.sh` so caches and workspaces land on the dedicated drive:
>
> ```sh
> ./runners/mount-nvme.sh --device /dev/nvme1n1 --mount /srv/ci          # dry run
> ./runners/mount-nvme.sh --device /dev/nvme1n1 --mount /srv/ci --apply  # format & mount
> ```

### Post-bootstrap steps

1. **Join your tailnet:**
   ```sh
   sudo tailscale up --ssh --hostname ci-1
   ```
2. **Add your SSH key and lock down password auth** (once your key is in `~/.ssh/authorized_keys`):
   ```sh
   ./bootstrap.sh --harden-ssh
   ```
   `--harden-ssh` refuses to disable password login unless it detects a valid public key in `authorized_keys`.
3. **Switch to `zo` (or SSH in as `zo@<host>`) and run diagnostics:**
   ```sh
   su - zo
   ./bootstrap.sh --doctor    # or from root: ./bootstrap.sh --doctor --user zo
   ```

## Ephemeral GitHub Actions runners (k3s + ARC)

Running each GitHub Actions job in its own ephemeral container pod avoids port collisions (such as parallel Postgres service containers all binding `localhost:5432`) and keeps every job clean while sharing fast host-NVMe caches.

### 1. Optional: start a host-local Docker Hub pull-through mirror

Avoids Docker Hub pull rate limits and serves container images (`postgres`, etc.) from local NVMe:

```sh
CI_DATA_DIR=/srv/ci docker compose -f runners/cache-services.compose.yml up -d registry-mirror
```

### 2. Optional: build the pre-baked runner image

Pre-installs Node, pnpm, Bun, Python, `uv`, `libmagic1`, `postgresql-client`, and Playwright Chromium system libraries so jobs skip OS dependency installs, and imports the image into k3s containerd:

```sh
./runners/build-runner-image.sh
```

### 3. Deploy ARC and a runner scale set

No repository URLs or tokens live in this repo—pass them at deploy time (supports `GITHUB_PAT` or GitHub App credentials):

```sh
# Preview generated Helm values first:
./runners/setup-arc.sh \
  --url https://github.com/OWNER/REPO \
  --name ci-runners \
  --max-runners 12 \
  --image ci-runner:local \
  --dry-run

# Deploy (pass --min-runners 1 if you use GitHub API health/spillover probes so /actions/runners sees a warm online runner):
export GITHUB_PAT=ghp_...
./runners/setup-arc.sh \
  --url https://github.com/OWNER/REPO \
  --name ci-runners \
  --min-runners 1 \
  --max-runners 12 \
  --image ci-runner:local
```

### 4. Point workflows at your runner (with a 1-click fallback)

In your repository workflows, set a GitHub Actions Repository Variable (`CI_RUNNER=ci-runners`) and use:

```yaml
runs-on: ${{ vars.CI_RUNNER || 'ubuntu-latest' }}
```

Delete or change `CI_RUNNER` in repository settings to fall back to GitHub-hosted runners immediately without editing workflow files.

## Adding a second machine (multi-node k3s cluster)

You can scale capacity behind the same `runs-on:` label by joining additional bare-metal machines as k3s worker nodes over Tailscale—no workflow changes or separate ARC scale sets needed. `runners/setup-arc.sh` attaches `topologySpreadConstraints` across `kubernetes.io/hostname`, so ARC balances pods automatically once a new node joins.

### On the primary server node (`ci-1`)

1. Ensure k3s advertises its Tailscale IP (`/etc/rancher/k3s/config.yaml` — `bootstrap.sh --with-k3s` writes this automatically if Tailscale is already up before k3s installs; otherwise add it and restart `k3s`):
   ```yaml
   disable:
     - traefik
   write-kubeconfig-mode: "0644"
   node-ip: <node1-tailscale-ip>
   flannel-iface: tailscale0
   tls-san:
     - <node1-tailscale-ip>
   ```
2. If you run the local Docker pull-through mirror, bind it on Node 1's Tailscale IP so worker nodes can reach it too (`REGISTRY_BIND_ADDR=<node1-tailscale-ip>`), and pass `--registry-mirror http://<node1-tailscale-ip>:5000` to `setup-arc.sh`.
3. Print the server IP and join token:
   ```sh
   tailscale ip -4
   sudo cat /var/lib/rancher/k3s/server/node-token
   ```

### On the new worker node (`ci-2`)

1. Mount the dedicated NVMe drive (if present):
   ```sh
   git clone https://github.com/kousun12/ci-up.git && cd ci-up
   ./runners/mount-nvme.sh --device /dev/nvme1n1 --mount /srv/ci --apply
   ```
2. Bootstrap the OS, caches, Docker, runtimes, and weekly prune timer (omit `--with-k3s`), then join Tailscale:
   ```sh
   ./bootstrap.sh --hostname ci-2
   sudo tailscale up --ssh --hostname ci-2
   ./bootstrap.sh --harden-ssh
   ```
3. Join the k3s cluster over Tailscale as a worker node:
   ```sh
   K3S_TOKEN=<node-token> ./runners/join-k3s-agent.sh --server https://<node1-tailscale-ip>:6443
   ```
4. Build and import `ci-runner:local` into this node's k3s containerd so pods scheduled here find the local image immediately:
   ```sh
   ./runners/build-runner-image.sh
   ./bootstrap.sh --doctor
   ```

### Back on the primary server node (`ci-1`)

Verify the new worker is `Ready` and raise `--max-runners` (e.g. `12` → `24`):

```sh
kubectl get nodes -o wide
export GITHUB_PAT=ghp_...
./runners/setup-arc.sh \
  --url https://github.com/OWNER/REPO \
  --name ci-runners \
  --max-runners 24 \
  --image ci-runner:local
```

## Weekly cache pruning and health checks

`bootstrap.sh` installs `/usr/local/sbin/ci-up-prune` + `ci-up-prune.timer` (weekly Sunday 04:00 UTC with 15m jitter) and `/usr/local/sbin/ci-up-health` + `ci-up-health.timer` (every 15 minutes with 60s jitter) to keep `/srv/ci` clean without deleting pre-baked `ci-runner:local` images and alert on host issues:

- Prunes `pnpm` store, `uv` cache, stale `.next/cache` tarballs (>14 days) and `.partial.*` files (>1 day), stale `/srv/ci/work` entries (>7 days), unused Docker images/build cache (>7 days), and untagged `<none>` k3s containerd layers.
- Preview or run pruning manually anytime:
  ```sh
  ./runners/prune-caches.sh --dry-run
  sudo systemctl start ci-up-prune.service
  ```
- Health checks exit `1` if `/srv/ci` >= 75% or Docker/Tailscale/k3s is inactive. With `--state-file /var/lib/ci-up/health.state` (used by `ci-up-health.timer`), alerts fire only on **healthy → unhealthy** transitions and retry if webhook delivery fails:
  ```sh
  # Optional webhook config (chmod 600):
  #   CI_ALERT_WEBHOOK_URL=https://...
  #   CI_ALERT_WEBHOOK_TOKEN=...   # optional Bearer token
  ./runners/check-health.sh --dry-run
  ```

## What it sets up

| Area | Configuration |
| --- | --- |
| Non-root user | Creates a non-root user (`zo` by default, configurable via `--user` / `CI_USER`) with passwordless `sudo`, `docker` group membership, systemd user lingering, and SSH `authorized_keys` synced from `root`/invoker; runs all user-space installs (`zsh`, `nvm`, `pnpm`, Bun, `uv`, `fx`, `k9s`, kubeconfig) as that user. |
| System & kernel | Ubuntu 24.04+ base build tools (`build-essential`, `cmake`, `git-lfs`, `zstd`, `xfsprogs`, `nvme-cli`), unattended security upgrades, `sysctl` tuning (`fs.inotify.max_user_watches=1048576`, `vm.max_map_count=1048576`, `vm.swappiness=1`), and high `nofile`/`nproc` limits. |
| Native CI libs | `libmagic1`, `libpq-dev`, `postgresql-client`, `ffmpeg`, Cairo/Pango/image libs, fonts, and headless Chromium / Playwright shared libraries. |
| Containers & ARC | Official Docker Engine + Buildx + Compose plugin with tuned `/etc/docker/daemon.json` (`overlay2`, log rotation, BuildKit, high `nofile`). Optional `--with-k3s` installs k3s server (without Traefik, Tailscale-aware) + Helm 3; `runners/join-k3s-agent.sh` joins worker nodes over Tailscale. |
| Runtimes | `nvm` + Node (`22` and `26.13.1` by default, configurable via `CI_NODE_VERSIONS` / `CI_NODE_DEFAULT`), `pnpm` (`CI_PNPM_VERSION`), `Bun` (`CI_BUN_VERSION`), and `uv`/`uvx` + Python (`3.12` and `3.13`, configurable via `CI_PYTHON_VERSIONS`). |
| Cache & hygiene | Shared directories under `/srv/ci/cache/{pnpm,uv,pip,bun,npm,next,playwright,toolcache,actions,registry}` (configurable via `--data-dir`), weekly `ci-up-prune.timer` systemd cleanup, and `ci-up-health` disk/service check. |
| Shell & CLI | `zsh` login shell with persistent history (250k saved / 300k in memory), `fzf` Ctrl-R search, syntax highlighting, compact `host:path (branch)` prompt, `~/.bash_aliases` (`gst`, `gd`, `gdc`, `gco`, `gcl`, `gcm`, `ggpush`, `glog`, `up`, `grhh`, `gg`, `c`, `ca`, `dk`), plus `gh`, `k9s`, `rg`, `jq`, `fx`, `tmux`, `btop`, `neofetch`. |
| Networking & security | Official Tailscale APT repo, UFW firewall (`OpenSSH` + `tailscale0` allowed, unsolicited inbound denied), `fail2ban`, and optional key-verified `--harden-ssh`. |

## Check an existing host

```sh
./bootstrap.sh --doctor
```

Doctor runs read-only local checks and exits `0` if everything matches or `1` if any item needs review.

To test the scripts locally (works on macOS or Linux without modifying your machine):

```sh
/bin/bash tests/smoke.sh
```
