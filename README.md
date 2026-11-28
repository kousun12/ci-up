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

Run as a normal `sudo` user or as `root`.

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
3. **Reload your shell and run diagnostics:**
   ```sh
   exec zsh
   ./bootstrap.sh --doctor
   ```

## Ephemeral GitHub Actions runners (k3s + ARC)

Running each GitHub Actions job in its own ephemeral container pod avoids port collisions (such as parallel Postgres service containers all binding `localhost:5432`) and keeps every job clean while sharing fast host-NVMe caches.

### 1. Optional: start a host-local Docker Hub pull-through mirror

Avoids Docker Hub pull rate limits and serves container images (`postgres`, etc.) from local NVMe:

```sh
CI_DATA_DIR=/srv/ci docker compose -f runners/cache-services.compose.yml up -d registry-mirror
```

### 2. Optional: build the pre-baked runner image

Pre-installs Node, pnpm, Bun, Python, `uv`, `libmagic1`, `postgresql-client`, and Playwright Chromium system libraries so jobs skip OS dependency installs:

```sh
docker build -f runners/Dockerfile.runner -t ci-runner:local runners/
docker save ci-runner:local | sudo k3s ctr images import -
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

# Deploy:
export GITHUB_PAT=ghp_...
./runners/setup-arc.sh \
  --url https://github.com/OWNER/REPO \
  --name ci-runners \
  --max-runners 12 \
  --image ci-runner:local
```

### 4. Point workflows at your runner (with a 1-click fallback)

In your repository workflows, set a GitHub Actions Repository Variable (`CI_RUNNER=ci-runners`) and use:

```yaml
runs-on: ${{ vars.CI_RUNNER || 'ubuntu-latest' }}
```

Delete or change `CI_RUNNER` in repository settings to fall back to GitHub-hosted runners immediately without editing workflow files.

## What it sets up

| Area | Configuration |
| --- | --- |
| System & kernel | Ubuntu 24.04+ base build tools (`build-essential`, `cmake`, `git-lfs`, `zstd`, `xfsprogs`, `nvme-cli`), unattended security upgrades, `sysctl` tuning (`fs.inotify.max_user_watches=1048576`, `vm.max_map_count=1048576`, `vm.swappiness=1`), and high `nofile`/`nproc` limits. |
| Native CI libs | `libmagic1`, `libpq-dev`, `postgresql-client`, `ffmpeg`, Cairo/Pango/image libs, fonts, and headless Chromium / Playwright shared libraries. |
| Containers & ARC | Official Docker Engine + Buildx + Compose plugin with tuned `/etc/docker/daemon.json` (`overlay2`, log rotation, BuildKit, high `nofile`). Optional `--with-k3s` installs single-node k3s (without Traefik) + Helm 3. |
| Runtimes | `nvm` + Node (`22` and `26.13.1` by default, configurable via `CI_NODE_VERSIONS` / `CI_NODE_DEFAULT`), `pnpm` (`CI_PNPM_VERSION`), `Bun` (`CI_BUN_VERSION`), and `uv`/`uvx` + Python (`3.12` and `3.13`, configurable via `CI_PYTHON_VERSIONS`). |
| Cache layout | Shared directories under `/srv/ci/cache/{pnpm,uv,pip,bun,npm,playwright,toolcache,actions,registry}` (configurable via `--data-dir`). |
| Shell & CLI | `zsh` login shell with persistent history (250k saved / 300k in memory), `fzf` Ctrl-R search, syntax highlighting, compact `host:path (branch)` prompt, `~/.bash_aliases` (`gst`, `gd`, `gdc`, `gco`, `gcl`, `gcm`, `ggpush`, `glog`, `up`, `grhh`, `gg`, `c`, `ca`, `dk`), plus `gh`, `k9s`, `rg`, `jq`, `fx`, `tmux`, `btop`. |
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
