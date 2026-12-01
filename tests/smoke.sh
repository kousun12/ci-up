#!/bin/bash
# Offline smoke checks for ci-up. Safe to run on macOS or Linux without touching host state.
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
warn() { printf 'Warning: %s\n' "$*" >&2; }

# 1. Syntax check every shell script and zsh config.
for file in \
  "$ROOT/bootstrap.sh" \
  "$ROOT"/lib/*.sh \
  "$ROOT"/runners/*.sh \
  "$ROOT/tests/smoke.sh"; do
  /bin/bash -n "$file"
done
if command -v zsh >/dev/null 2>&1; then
  zsh -n "$ROOT/config/zshrc.zsh"
fi
/bin/bash -n "$ROOT/config/bash_aliases"

# 2. Validate JSON and sysctl configs.
if command -v jq >/dev/null 2>&1; then
  jq -e '."storage-driver" == "overlay2" and .features.buildkit == true' "$ROOT/config/docker-daemon.json" >/dev/null
elif command -v python3 >/dev/null 2>&1; then
  python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); assert d["storage-driver"] == "overlay2" and d["features"]["buildkit"] is True' "$ROOT/config/docker-daemon.json"
fi
grep -Eq '^fs\.inotify\.max_user_watches[[:space:]]*=[[:space:]]*1048576$' "$ROOT/config/99-ci-up.conf"
grep -Eq '^\* soft nofile 1048576$' "$ROOT/config/99-ci-up-limits.conf"

# 3. Exercise bootstrap.sh CLI parsing and --dry-run without modifying HOME.
scratch=$(mktemp -d "${TMPDIR:-/tmp}/ci-up-test.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
export HOME="$scratch/home with spaces"
unset NVM_DIR ZDOTDIR
mkdir -p "$HOME"

plan=$(/bin/bash "$ROOT/bootstrap.sh" --dry-run)
[[ $plan == *'Ubuntu 24.04+'* && $plan == *'Playwright'* && $plan == *'Docker Engine'* &&
   $plan == *'Tailscale'* && $plan == *'UFW firewall'* && $plan == *'/srv/ci/cache/'* &&
   $plan == *'ci-up-prune.timer'* && $plan == *"non-root user 'zo'"* &&
   $plan == *"for 'zo'"* &&
   $plan != *'k3s'* && $plan != *'Disable SSH password'* && $plan != *'Set system hostname'* ]]

plan=$(/bin/bash "$ROOT/bootstrap.sh" --dry-run --user alice --with-k3s --harden-ssh --hostname ci-lax-1 --data-dir /mnt/nvme)
[[ $plan == *"non-root user 'alice'"* && $plan == *"for 'alice'"* &&
   $plan == *'k3s'* && $plan == *'Disable SSH password'* && $plan == *'ci-lax-1'* && $plan == *'/mnt/nvme/cache/'* ]]

plan=$(/bin/bash "$ROOT/bootstrap.sh" --dry-run --skip-docker --skip-runtimes --skip-firewall --skip-prune-timer)
[[ $plan != *'Docker Engine'* && $plan != *'Install nvm'* && $plan != *'UFW firewall'* && $plan != *'ci-up-prune.timer'* ]]

[[ -z $(ls -A "$HOME") ]]

# 4. Reject invalid flag combinations and invalid users/hostnames/paths.
for bad in \
  '--doctor --dry-run' \
  '--doctor --with-k3s' \
  '--doctor --hostname ci-1' \
  '--user' \
  '--user=' \
  '--user root' \
  '--user BadUser' \
  '--user 123bad' \
  '--user bad.name' \
  '--hostname' \
  '--hostname=' \
  '--hostname -bad' \
  '--hostname bad-' \
  '--hostname bad.local' \
  '--data-dir relative/path'; do
  rc=0
  # shellcheck disable=SC2086
  /bin/bash "$ROOT/bootstrap.sh" --dry-run $bad >/dev/null 2>&1 || rc=$?
  [[ $rc == 64 ]]
done

rc=0
/bin/bash "$ROOT/bootstrap.sh" --doctor --user root >/dev/null 2>&1 || rc=$?
[[ $rc == 64 ]]

# 5. Exercise --doctor in read-only mode.
rc=0
report=$(/bin/bash "$ROOT/bootstrap.sh" --doctor --data-dir "$scratch/missing-ci") || rc=$?
[[ $rc == 1 && $report == *'ci-up doctor (local read-only checks)'* &&
   $report == *'CHECK Managed zsh config:'* &&
   $report == *'No changes made.'* ]]
[[ -z $(ls -A "$HOME") ]]

rc=0
missing_user_report=$(/bin/bash "$ROOT/bootstrap.sh" --doctor --user nonexistent_ci_up_user --data-dir "$scratch/missing-ci") || rc=$?
[[ $rc == 1 && $missing_user_report == *"CHECK User: 'nonexistent_ci_up_user' does not exist"* ]]

# 6. Unit-test lib helpers without touching the host.
# shellcheck source=../lib/system.sh
source "$ROOT/lib/system.sh"
# shellcheck source=../lib/shell.sh
source "$ROOT/lib/shell.sh"

valid_username zo
valid_username ci_user-1
for bad_user in '' 'root' 'Bad' '1user' 'a.b' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'; do
  if valid_username "$bad_user"; then
    printf 'Expected invalid username to fail: %s\n' "$bad_user" >&2
    exit 1
  fi
done

valid_hostname ci-lax-1
valid_hostname a
for bad_host in '' '-bad' 'bad-' 'bad.local'; do
  if valid_hostname "$bad_host"; then
    printf 'Expected invalid hostname to fail: %s\n' "$bad_host" >&2
    exit 1
  fi
done

# SSH key detector and merge helper must ignore comments/blanks, preserve existing lines, and avoid duplicates.
printf '# only comments\n\n' > "$scratch/empty_keys"
if has_authorized_ssh_key "$scratch/empty_keys"; then
  printf 'Expected empty authorized_keys to be rejected\n' >&2
  exit 1
fi
key1='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureKeyForSmokeTestsOnly test1@example'
key2='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAISecondFixtureKeyForSmokeTests test2@example'
printf '# comment\n%s\n\n' "$key1" > "$scratch/valid_keys"
printf '%s\n%s\n' "$key1" "$key2" > "$scratch/more_keys"
has_authorized_ssh_key "$scratch/valid_keys"
printf '# keep existing comment\n%s\n' "$key1" > "$scratch/merged_keys"
merge_authorized_keys "$scratch/merged_keys" "$scratch/empty_keys" "$scratch/valid_keys" "$scratch/more_keys"
merge_authorized_keys "$scratch/merged_keys" "$scratch/more_keys"
[[ $(grep -Fc "$key1" "$scratch/merged_keys") == 1 ]]
[[ $(grep -Fc "$key2" "$scratch/merged_keys") == 1 ]]
grep -Fqx '# keep existing comment' "$scratch/merged_keys"

# 7. Exercise install_zsh_config backup and idempotency.
printf '# Existing config\nexport CI_UP_TEST=untouched\n' > "$HOME/.zshrc"
cp "$HOME/.zshrc" "$scratch/original"
install_zsh_config
cmp "$ROOT/config/bash_aliases" "$HOME/.bash_aliases"
printf '\n# user-owned alias\n' >> "$HOME/.bash_aliases"
cp "$HOME/.bash_aliases" "$scratch/custom-aliases"
install_zsh_config
cmp "$scratch/custom-aliases" "$HOME/.bash_aliases"
backups=("$HOME/.zshrc.ci-up-backup."*)
[[ ${#backups[@]} == 1 ]]
cmp "${backups[0]}" "$scratch/original"
[[ $(grep -Fc '# ci-up' "$HOME/.zshrc") == 1 ]]

# Verify zsh config loads cleanly if zsh is installed.
if command -v zsh >/dev/null 2>&1; then
  PATH=/usr/bin:/bin:/usr/sbin:/sbin zsh -ic '
    set -e
    [[ $CI_UP_TEST == untouched && $path[1] == "$HOME/.local/bin" ]]
    [[ $aliases[gst] == "git status" && $aliases[gd] == "git diff" && $aliases[gdc] == "git diff --cached" && $aliases[gco] == "git checkout" && $aliases[dk] == "docker compose" ]]
    (( $+functions[gcm] && $+functions[ggpush] && $+functions[gcl] && $+functions[up] ))
    [[ $HISTFILE == "$HOME/.zsh_history" && $HISTSIZE == 300000 && $SAVEHIST == 250000 ]]
  '
fi

# Exercise checksum-verified binary installer offline.
# shellcheck source=../lib/install.sh
source "$ROOT/lib/install.sh"
(
  mkdir -p "$scratch/bin"
  printf '#!/bin/sh\nprintf "k9s-fixture\\n"\n' > "$scratch/asset"
  if command -v sha256sum >/dev/null 2>&1; then
    sha=$(sha256sum "$scratch/asset" | awk '{print $1}')
  else
    sha=$(shasum -a 256 "$scratch/asset" | awk '{print $1}')
  fi
  download() { cp "$scratch/asset" "$2"; }
  install_release_binary "$scratch/bin/k9s" fixture "$sha"
  [[ $("$scratch/bin/k9s") == k9s-fixture ]]
  download() { printf 'corrupted\n' > "$2"; }
  rc=0
  install_release_binary "$scratch/bin/k9s-bad" fixture "$sha" 2> "$scratch/checksum.log" || rc=$?
  [[ $rc == 1 && ! -e $scratch/bin/k9s-bad ]]
  grep -Fq 'Checksum verification failed' "$scratch/checksum.log"
)

# 8. Exercise runners/*.sh in --dry-run mode.
arc_out=$(/bin/bash "$ROOT/runners/setup-arc.sh" \
  --url https://github.com/example-org/example-repo \
  --name fast-ci \
  --max-runners 16 \
  --data-dir /srv/ci \
  --registry-mirror http://10.43.0.1:5000 \
  --dry-run)
[[ $arc_out == *'githubConfigUrl: "https://github.com/example-org/example-repo"'* &&
   $arc_out == *'maxRunners: 16'* &&
   $arc_out == *'topologySpreadConstraints:'* &&
   $arc_out == *'actions.github.com/scale-set-name: "fast-ci"'* &&
   $arc_out == *'image: docker:dind'* &&
   $arc_out == *'--registry-mirror=http://10.43.0.1:5000'* &&
   $arc_out == *'name: npm_config_store_dir'* &&
   $arc_out == *'name: pnpm_config_store_dir'* &&
   $arc_out == *'path: "/srv/ci/cache/pnpm"'* &&
   $arc_out == *'path: "/srv/ci/cache/next"'* ]]

rc=0
/bin/bash "$ROOT/runners/setup-arc.sh" --url https://example.com/bad --dry-run >/dev/null 2>&1 || rc=$?
[[ $rc == 64 ]]

nvme_out=$(/bin/bash "$ROOT/runners/mount-nvme.sh" --device /dev/nvme1n1 --mount /srv/ci)
[[ $nvme_out == *'Dry run'* && $nvme_out == *'mkfs.xfs -m reflink=1,crc=1 /dev/nvme1n1'* ]]

rc=0
/bin/bash "$ROOT/runners/mount-nvme.sh" --device not-a-dev >/dev/null 2>&1 || rc=$?
[[ $rc == 64 ]]

mkdir -p "$scratch/ci/cache/next" "$scratch/ci/work"
prune_out=$(/bin/bash "$ROOT/runners/prune-caches.sh" --data-dir "$scratch/ci" --dry-run)
[[ $prune_out == *'Disk before prune'* && $prune_out == *'Disk after prune'* ]]

health_out=$(/bin/bash "$ROOT/runners/check-health.sh" --data-dir "$scratch/ci" --disk-threshold 99 --dry-run)
[[ $health_out == *'healthy'* ]]
rc=0
health_fail=$(CI_ALERT_WEBHOOK_URL=https://example.invalid/hook /bin/bash "$ROOT/runners/check-health.sh" --data-dir "$scratch/missing" --dry-run 2>&1) || rc=$?
[[ $rc == 1 && $health_fail == *'does not exist'* && $health_fail == *'Would POST to webhook'* ]]

# Exercise state-transition alerting (healthy -> unhealthy fires once, suppresses repeat, resets on recovery, retries on failure, and sends bearer token via stdin).
(
  state_file="$scratch/state/health.state"
  alerts_env="$scratch/alerts.env"
  curl_log="$scratch/curl.log"
  curl_stdin="$scratch/curl.stdin"
  printf 'CI_ALERT_WEBHOOK_URL=https://example.invalid/hook\nCI_ALERT_WEBHOOK_TOKEN=fixture-secret-token\n' > "$alerts_env"
  mkdir -p "$scratch/healthbin"
  cat > "$scratch/healthbin/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$CURL_LOG"
cat >> "$CURL_STDIN"
[ "${CURL_FAIL:-0}" = 0 ]
EOF
  chmod +x "$scratch/healthbin/curl"

  # 1. Healthy run records healthy state and posts nothing.
  PATH="$scratch/healthbin:$PATH" CURL_LOG="$curl_log" CURL_STDIN="$curl_stdin" \
    /bin/bash "$ROOT/runners/check-health.sh" --data-dir "$scratch/ci" --disk-threshold 99 --alerts-env "$alerts_env" --state-file "$state_file" >/dev/null
  [[ $(< "$state_file") == healthy && ! -e $curl_log ]]

  # 2. Transient webhook delivery failure keeps state healthy so next run retries.
  rc=0
  PATH="$scratch/healthbin:$PATH" CURL_LOG="$curl_log" CURL_STDIN="$curl_stdin" CURL_FAIL=1 \
    /bin/bash "$ROOT/runners/check-health.sh" --data-dir "$scratch/missing" --alerts-env "$alerts_env" --state-file "$state_file" >/dev/null 2>&1 || rc=$?
  [[ $rc == 1 && $(< "$state_file") == healthy && $(wc -l < "$curl_log") -eq 1 ]]

  # 3. Successful delivery on healthy -> unhealthy transitions state to unhealthy and passes token via stdin, not argv.
  rc=0
  PATH="$scratch/healthbin:$PATH" CURL_LOG="$curl_log" CURL_STDIN="$curl_stdin" CURL_FAIL=0 \
    /bin/bash "$ROOT/runners/check-health.sh" --data-dir "$scratch/missing" --alerts-env "$alerts_env" --state-file "$state_file" >/dev/null 2>&1 || rc=$?
  [[ $rc == 1 && $(< "$state_file") == unhealthy && $(wc -l < "$curl_log") -eq 2 ]]
  if grep -Fq 'fixture-secret-token' "$curl_log"; then
    printf 'Expected bearer token to be omitted from curl argv\n' >&2
    exit 1
  fi
  grep -Fq 'header = "Authorization: Bearer fixture-secret-token"' "$curl_stdin"

  # 4. Subsequent unhealthy check suppresses repeat alert.
  rc=0
  PATH="$scratch/healthbin:$PATH" CURL_LOG="$curl_log" CURL_STDIN="$curl_stdin" \
    /bin/bash "$ROOT/runners/check-health.sh" --data-dir "$scratch/missing" --alerts-env "$alerts_env" --state-file "$state_file" >/dev/null 2>&1 || rc=$?
  [[ $rc == 1 && $(< "$state_file") == unhealthy && $(wc -l < "$curl_log") -eq 2 ]]

  # 5. Recovery resets state to healthy without alerting.
  PATH="$scratch/healthbin:$PATH" CURL_LOG="$curl_log" CURL_STDIN="$curl_stdin" \
    /bin/bash "$ROOT/runners/check-health.sh" --data-dir "$scratch/ci" --disk-threshold 99 --alerts-env "$alerts_env" --state-file "$state_file" >/dev/null
  [[ $(< "$state_file") == healthy && $(wc -l < "$curl_log") -eq 2 ]]

  # 6. Next healthy -> unhealthy transition fires a fresh alert.
  rc=0
  PATH="$scratch/healthbin:$PATH" CURL_LOG="$curl_log" CURL_STDIN="$curl_stdin" \
    /bin/bash "$ROOT/runners/check-health.sh" --data-dir "$scratch/missing" --alerts-env "$alerts_env" --state-file "$state_file" >/dev/null 2>&1 || rc=$?
  [[ $rc == 1 && $(< "$state_file") == unhealthy && $(wc -l < "$curl_log") -eq 3 ]]
)

img_out=$(/bin/bash "$ROOT/runners/build-runner-image.sh" --tag ci-runner:test --dry-run)
[[ $img_out == *'docker build'* && $img_out == *'ci-runner:test'* && $img_out == *'k3s ctr images import -'* ]]

join_out=$(/bin/bash "$ROOT/runners/join-k3s-agent.sh" --server https://100.64.0.1:6443 --node-ip 100.64.0.2 --dry-run)
[[ $join_out == *'server: https://100.64.0.1:6443'* && $join_out == *'node-ip: 100.64.0.2'* && $join_out == *'flannel-iface: tailscale0'* ]]
rc=0
/bin/bash "$ROOT/runners/join-k3s-agent.sh" --server http://insecure --dry-run >/dev/null 2>&1 || rc=$?
[[ $rc == 64 ]]

# 9. Verify GitHub credential helper logic offline.
(
  export GH_SETUP_LOG="$scratch/gh-setup.log" GH_TEST_SIGNED=0
  mkdir -p "$scratch/fakebin"
  cat > "$scratch/fakebin/gh" <<'EOF'
#!/bin/sh
case "$*" in
  'auth status --hostname github.com') [ "$GH_TEST_SIGNED" = 1 ] ;;
  'auth setup-git --hostname github.com') printf '%s\n' "$*" >> "$GH_SETUP_LOG" ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$scratch/fakebin/gh"
  msg=$(PATH="$scratch/fakebin:$PATH" configure_github_credentials)
  [[ $msg == *'gh auth login --hostname github.com --git-protocol https'* && ! -e $GH_SETUP_LOG ]]
  GH_TEST_SIGNED=1
  PATH="$scratch/fakebin:$PATH" configure_github_credentials >/dev/null
  grep -Fxq 'auth setup-git --hostname github.com' "$GH_SETUP_LOG"
)

printf 'ci-up smoke checks passed\n'
