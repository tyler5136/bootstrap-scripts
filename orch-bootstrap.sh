#!/usr/bin/env bash
# orch-bootstrap.sh: bring a fresh Ubuntu cloud-init VM up to the point where the
# private orchestrator-config repo can configure it with ansible.
#
# Public repo: this script contains NO secrets and no internal addresses. Secrets
# come in two ways only:
#   - the 1Password service-account token, read from STDIN (--op-token-stdin)
#   - everything else, read from 1Password with that token at run time
#
# Idempotent: every step checks the current state first and skips if already done.
# Safe default: with no mode flag it only prints the plan.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: orch-bootstrap.sh [MODE] [OPTIONS]

Bootstrap a rebuilt orchestrator VM (run as the normal admin user, with sudo).

Modes (pick one; default = --plan):
  --plan               Print what would be done, change nothing.
  --prepare            Steps 1-6: packages, op token, deploy key, GitHub host key,
                       clone the config repo, ansible collections.
  --check              --prepare, then an ansible --check --diff run (changes nothing
                       on the host beyond --prepare).
  --apply              --prepare, then the real ansible run.

Options:
  --op-token-stdin     Read the 1Password service-account token from stdin and place it.
                       Without this, an already-placed token is reused.
  --enable-self-pull   After a successful --apply, enable orch-self-pull.timer.
  --repo URL           Config repo (default: git@github.com:tyler5136/orchestrator-config.git)
  --dest DIR           Checkout dir (default: $HOME/work/orchestrator-config)
  --inventory FILE     Inventory, relative to the repo (default: inventory/orch-01.yml)
  --playbook FILE      Playbook, relative to the repo (default: site.yml)
  --limit HOST         ansible --limit (default: orch-01)
  --op-token-path P    Token file (default: /etc/orch/op-token-svc2)
  --op-vault V         Vault for the token smoke test + deploy key (default: HomeLab)
  --deploy-key-ref R   1Password ref of the repo deploy key
                       (default: op://HomeLab/tkjghhfb3mevohimex33ja7fe4/private key,
                       = item "github/orch-deploy-key"; the "/" in its title forces the id)
  --deploy-key-path P  Where to write it (default: $HOME/.ssh/orch-01-github-deploy)
  -h, --help           Show this help and exit (runs nothing).

Example (token pasted from 1Password, never echoed):
  read -rs OPT && printf '%s' "$OPT" | ./orch-bootstrap.sh --apply --op-token-stdin; unset OPT
EOF
}

MODE=plan
TOKEN_STDIN=0
ENABLE_SELF_PULL=0
REPO="git@github.com:tyler5136/orchestrator-config.git"
DEST="$HOME/work/orchestrator-config"
INVENTORY="inventory/orch-01.yml"
PLAYBOOK="site.yml"
LIMIT="orch-01"
OP_TOKEN_PATH="/etc/orch/op-token-svc2"
OP_VAULT="HomeLab"
DEPLOY_KEY_REF="op://HomeLab/tkjghhfb3mevohimex33ja7fe4/private key"
DEPLOY_KEY_PATH="$HOME/.ssh/orch-01-github-deploy"
RUNNER_USER="ansible-runner"
RUNNER_HOME="/opt/orch"
# GitHub's published ed25519 host key fingerprint
# (https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints)
GITHUB_ED25519_FP="SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU"

while [ $# -gt 0 ]; do
  case "$1" in
    --plan) MODE=plan ;;
    --prepare) MODE=prepare ;;
    --check) MODE=check ;;
    --apply) MODE=apply ;;
    --op-token-stdin) TOKEN_STDIN=1 ;;
    --enable-self-pull) ENABLE_SELF_PULL=1 ;;
    --repo) REPO="$2"; shift ;;
    --dest) DEST="$2"; shift ;;
    --inventory) INVENTORY="$2"; shift ;;
    --playbook) PLAYBOOK="$2"; shift ;;
    --limit) LIMIT="$2"; shift ;;
    --op-token-path) OP_TOKEN_PATH="$2"; shift ;;
    --op-vault) OP_VAULT="$2"; shift ;;
    --deploy-key-ref) DEPLOY_KEY_REF="$2"; shift ;;
    --deploy-key-path) DEPLOY_KEY_PATH="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done

say()  { printf '==> %s\n' "$*"; }
skip() { printf '    ok: %s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

plan() {
  cat <<EOF
Plan (mode=$MODE):
  1. apt: git curl jq ansible ca-certificates gnupg + 1password-cli (1Password apt repo)
  2. system user $RUNNER_USER (home $RUNNER_HOME, nologin); same as the common role
  3. op token -> $OP_TOKEN_PATH ($RUNNER_USER:root 0600)$([ "$TOKEN_STDIN" = 1 ] && echo ' from stdin' || echo ' (reuse existing)'); smoke test vault $OP_VAULT
  4. deploy key: $DEPLOY_KEY_REF -> $DEPLOY_KEY_PATH (0600)
  5. pin github.com ed25519 host key (fingerprint $GITHUB_ED25519_FP)
  6. clone/fetch $REPO -> $DEST; ansible-galaxy collection install -r requirements.yml
  7. ansible-playbook -i $INVENTORY $PLAYBOOK --limit $LIMIT $( [ "$MODE" = check ] && echo '--check --diff' || echo '--diff' ) (only with --check/--apply)
  8. enable orch-self-pull.timer (only with --apply --enable-self-pull)
EOF
}

need_sudo() {
  [ "$(id -u)" -ne 0 ] || die "run as the admin user (e.g. tyler), not root; the script uses sudo"
  sudo -v || die "sudo is required"
}

step_packages() {
  say "1. packages"
  local missing=()
  for p in git curl jq ansible ca-certificates gnupg; do
    dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p")
  done
  if [ ${#missing[@]} -gt 0 ]; then
    sudo apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}"
  else
    skip "base packages present"
  fi
  if ! command -v op >/dev/null 2>&1; then
    sudo install -d -m 0755 /etc/apt/keyrings
    # Same key path, repo line and file name as the op_cli role, so its later apply
    # is a no-op instead of a conflicting second Signed-By source.
    curl -fsSL https://downloads.1password.com/linux/keys/1password.asc \
      | sudo tee /etc/apt/keyrings/1password.asc >/dev/null
    echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/1password.asc] https://downloads.1password.com/linux/debian/amd64 stable main" \
      | sudo tee /etc/apt/sources.list.d/1password.list >/dev/null
    sudo apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq 1password-cli
  else
    skip "op $(op --version) present"
  fi
}

step_runner_user() {
  say "2. $RUNNER_USER user"
  if id "$RUNNER_USER" >/dev/null 2>&1; then
    skip "$RUNNER_USER exists"
  else
    sudo useradd --system --home-dir "$RUNNER_HOME" --create-home --shell /usr/sbin/nologin "$RUNNER_USER"
  fi
}

step_op_token() {
  say "3. 1Password token"
  sudo install -d -m 0750 -o root -g root "$(dirname "$OP_TOKEN_PATH")"
  if [ "$TOKEN_STDIN" = 1 ]; then
    local tok
    IFS= read -r tok || true
    [ -n "$tok" ] || die "--op-token-stdin given but stdin was empty"
    # uutils install on 26.04 fails when the destination exists: write via sh/cat.
    printf '%s' "$tok" | sudo sh -c "umask 077; cat > '$OP_TOKEN_PATH'"
    unset tok
  fi
  sudo test -s "$OP_TOKEN_PATH" || die "no token at $OP_TOKEN_PATH; rerun with --op-token-stdin"
  sudo chown "$RUNNER_USER:root" "$OP_TOKEN_PATH"
  sudo chmod 0600 "$OP_TOKEN_PATH"
  if OP_SERVICE_ACCOUNT_TOKEN="$(sudo cat "$OP_TOKEN_PATH")" op vault get "$OP_VAULT" >/dev/null 2>&1; then
    skip "token can read vault $OP_VAULT"
  else
    die "token at $OP_TOKEN_PATH cannot read vault $OP_VAULT (expired? wrong token?)"
  fi
}

step_deploy_key() {
  say "4. repo deploy key"
  install -d -m 0700 "$HOME/.ssh"
  if [ -s "$DEPLOY_KEY_PATH" ]; then
    skip "$DEPLOY_KEY_PATH exists"
    return
  fi
  local tmp
  tmp="$(mktemp "$HOME/.ssh/.deploy.XXXXXX")"
  chmod 0600 "$tmp"
  OP_SERVICE_ACCOUNT_TOKEN="$(sudo cat "$OP_TOKEN_PATH")" \
    op read "${DEPLOY_KEY_REF}?ssh-format=openssh" > "$tmp" \
    || { rm -f "$tmp"; die "could not read $DEPLOY_KEY_REF"; }
  mv "$tmp" "$DEPLOY_KEY_PATH"
  ssh-keygen -y -f "$DEPLOY_KEY_PATH" > "$DEPLOY_KEY_PATH.pub"
  skip "deploy key written ($(ssh-keygen -lf "$DEPLOY_KEY_PATH.pub" | awk '{print $2}'))"
}

step_github_hostkey() {
  say "5. github.com host key"
  local kh="$HOME/.ssh/known_hosts"
  if [ -f "$kh" ] && ssh-keygen -F github.com -f "$kh" >/dev/null 2>&1; then
    skip "github.com already in $kh"
    return
  fi
  local tmp fp
  tmp="$(mktemp)"
  ssh-keyscan -t ed25519 github.com 2>/dev/null > "$tmp"
  fp="$(ssh-keygen -lf "$tmp" | awk '{print $2}')"
  if [ "$fp" != "$GITHUB_ED25519_FP" ]; then
    rm -f "$tmp"
    die "github.com host key fingerprint $fp != published $GITHUB_ED25519_FP"
  fi
  cat "$tmp" >> "$kh"
  chmod 0600 "$kh"
  rm -f "$tmp"
  skip "pinned github.com ($fp)"
}

step_clone() {
  say "6. config repo"
  export GIT_SSH_COMMAND="ssh -i $DEPLOY_KEY_PATH -o IdentitiesOnly=yes"
  if [ -d "$DEST/.git" ]; then
    git -C "$DEST" fetch -q origin
    if [ -z "$(git -C "$DEST" status --porcelain)" ] && [ "$(git -C "$DEST" rev-parse --abbrev-ref HEAD)" = main ]; then
      git -C "$DEST" merge -q --ff-only origin/main
      skip "fetched + fast-forwarded $DEST"
    else
      skip "fetched $DEST (local changes or not on main: left as is)"
    fi
  else
    install -d -m 0755 "$(dirname "$DEST")"
    git clone -q "$REPO" "$DEST"
  fi
  ( cd "$DEST" && ansible-galaxy collection install -r requirements.yml >/dev/null )
  skip "collections installed"
}

step_ansible() {
  say "7. ansible ($MODE)"
  local args=(-i "$INVENTORY" "$PLAYBOOK" --limit "$LIMIT" --diff)
  [ "$MODE" = check ] && args+=(--check)
  ( cd "$DEST" && ansible-playbook "${args[@]}" )
}

step_self_pull() {
  say "8. self-pull timer"
  if systemctl is-enabled --quiet orch-self-pull.timer 2>/dev/null; then
    skip "orch-self-pull.timer already enabled"
  else
    sudo systemctl enable --now orch-self-pull.timer
  fi
}

plan
[ "$MODE" = plan ] && exit 0

need_sudo
step_packages
step_runner_user
step_op_token
step_deploy_key
step_github_hostkey
step_clone
case "$MODE" in
  check|apply) step_ansible ;;
esac
if [ "$MODE" = apply ] && [ "$ENABLE_SELF_PULL" = 1 ]; then
  step_self_pull
fi
say "done (mode=$MODE)"
