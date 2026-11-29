#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# dev-up.sh — Helmsman Local Platform Bootstrap & Recovery Script
# =============================================================================
#
# MODES:
#   ./scripts/dev-up.sh            Non-reset: recover after Docker Desktop restart
#   ./scripts/dev-up.sh --reset    Full rebuild: destroy clusters, recreate everything
#
# WHEN TO USE EACH MODE:
#   Non-reset: Docker Desktop restarted, clusters still exist, IPs changed
#   Reset:     Kind clusters destroyed/corrupted, need a completely fresh start
#
# STATE OUTSIDE GIT (backed up to ~/.helmsman-dev/ on every run, restored by
# Stage 10.5): Vault secret/agentforge/*, Keycloak agentforge-gateway client +
# groups + user, agentforge ghcr-pull-secret. See helmsman-sanity.sh section K.
#
# LOCATION:
#   Identical copies live at helmsman-fleet/scripts/dev-up-gemini.sh and
#   helmsman-operator/dev-up-gemini.sh — keep them in sync. Repo paths are
#   resolved below so either copy works; override with FLEET_DIR / OPERATOR_DIR.

# =============================================================================
# Configuration — every name, host port and version below is a setting (WO-1.5b):
# set it in the environment; the defaults are the long-lived local pair.
#   CLUSTER_PREFIX=rb- gives kind clusters rb-hub / rb-onprem (contexts kind-rb-hub / kind-rb-onprem)
# =============================================================================
CLUSTER_PREFIX="${CLUSTER_PREFIX:-helmsman-}"
HUB_CLUSTER_NAME="${HUB_CLUSTER_NAME:-${CLUSTER_PREFIX}hub}"
SPOKE_CLUSTER_NAME="${SPOKE_CLUSTER_NAME:-${CLUSTER_PREFIX}onprem}"
# The spoke's name inside Argo CD: destination.name in the fleet repo. It is not
# the kind cluster name and stays the same for every pair.
ARGO_SPOKE_NAME="${ARGO_SPOKE_NAME:-helmsman-onprem}"
# Host ports published by the hub control-plane (clusters/hub-cluster.yaml)
HUB_HOST_PORT_ARGOCD="${HUB_HOST_PORT_ARGOCD:-8080}"      # -> NodePort 30080 (Argo CD)
HUB_HOST_PORT_GRAFANA="${HUB_HOST_PORT_GRAFANA:-30030}"   # -> NodePort 30030 (Grafana)
# Argo CD release installed by --reset/--bootstrap (was the moving "stable" branch)
ARGOCD_VERSION="${ARGOCD_VERSION:-v3.5.2}"
HUB_CTX="kind-${HUB_CLUSTER_NAME}"
SPOKE_CTX="kind-${SPOKE_CLUSTER_NAME}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -z "${FLEET_DIR:-}" ]; then
  if [ -d "$SCRIPT_DIR/../clusters" ]; then
    FLEET_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"                  # helmsman-fleet/scripts/
  else
    FLEET_DIR="$(cd "$SCRIPT_DIR/.." && pwd)/helmsman-fleet"    # helmsman-operator/
  fi
fi
if [ -z "${OPERATOR_DIR:-}" ]; then
  if [ -f "$SCRIPT_DIR/Dockerfile" ] && [ -d "$SCRIPT_DIR/config/default" ]; then
    OPERATOR_DIR="$SCRIPT_DIR"
  else
    OPERATOR_DIR="$(dirname "$FLEET_DIR")/helmsman-operator"
  fi
fi
CLUSTERS_DIR="$FLEET_DIR/clusters"

# Persisted outside /tmp so it survives reboots. Falls back to the legacy
# /tmp location written by older versions of this script.
ARGOCD_PASS_FILE="${ARGOCD_PASS_FILE:-${HELMSMAN_STATE_DIR:-$HOME/.helmsman-dev}/argocd-admin-password}"
if [ ! -f "$ARGOCD_PASS_FILE" ] && [ -f /tmp/helmsman-argocd-pass ]; then
  mkdir -p "$(dirname "$ARGOCD_PASS_FILE")"
  tr -d '\n' < /tmp/helmsman-argocd-pass > "$ARGOCD_PASS_FILE"
  chmod 600 "$ARGOCD_PASS_FILE"
fi
if [ -z "${ARGOCD_PASS:-}" ] && [ -f "$ARGOCD_PASS_FILE" ]; then
  ARGOCD_PASS="$(cat "$ARGOCD_PASS_FILE")"
fi
ARGOCD_PASS="${ARGOCD_PASS:-}"  # env or $ARGOCD_PASS_FILE; checked after argument parsing (docs/credentials.md)
ARGOCD_USER="admin"
ARGOCD_NAMESPACE="argocd"
ARGOCD_PF_PORT="9090"               # port-forward port for argocd CLI
ARGOCD_PF_PID=""

KEYCLOAK_ADMIN_USER="${KEYCLOAK_ADMIN_USER:-admin}"
KEYCLOAK_ADMIN_PASS="${KEYCLOAK_ADMIN_PASS:-}"   # env or $HELMSMAN_STATE_DIR/keycloak-admin-password (docs/credentials.md)
VAULT_TOKEN="${VAULT_TOKEN:-}"                    # env or $HELMSMAN_STATE_DIR/vault-root-token (docs/credentials.md)
GRAFANA_ADMIN_PASS="${GRAFANA_ADMIN_PASS:-}"      # env or $HELMSMAN_STATE_DIR/grafana-admin-password (docs/credentials.md)

FLEET_REPO="https://github.com/subhankar720/helmsman-fleet.git"
CLUSTER_SECRET_NAME="cluster-${ARGO_SPOKE_NAME}"
ARGOCD_MANAGER_SA="argocd-manager"

OPERATOR_DEPLOY="helmsman-operator-controller-manager"
OPERATOR_NS="helmsman-operator-system"

# Spoke namespaces that hold platform components, never app workloads. They
# still get helmsman-platform-config (Stage 6) but must NOT be opted into the
# Kyverno app policies (Stage 8).
PLATFORM_NAMESPACES_RE="^(helmsman-operator-system|envoy-gateway-system|gateway-infra|monitoring|kyverno|external-secrets)$"

# Durable state that must outlive the clusters. Vault runs in -dev mode
# (in-memory) and Keycloak has no PVC, so anything written to them at runtime
# is gone after a Docker restart — Stage 10.5 restores it from here.
HELMSMAN_STATE_DIR="${HELMSMAN_STATE_DIR:-$HOME/.helmsman-dev}"
AF_VAULT_BACKUP="$HELMSMAN_STATE_DIR/vault-agentforge.json"
AF_GHCR_BACKUP="$HELMSMAN_STATE_DIR/ghcr-pull-secret.json"
AF_USER_PASS_FILE="$HELMSMAN_STATE_DIR/keycloak-agentforge-user-password"
AF_VAULT_PATHS="auth llm db cache confluence"
AF_KC_CLIENT="agentforge-gateway"
# Groups by full path; the groups mappers use full.path=true, so tokens (and
# X-Forwarded-Groups) carry "/teams/dev-team". Exactly one /teams/* group per
# user is AgentForge's team; /readonly is a role on top of it.
AF_KC_GROUPS="/teams/dev-team /teams/platform-team /readonly"
AF_KC_USER="subhankar"
AF_KC_USER_EMAIL="subhankar@helmsman.dev"
AF_KC_USER_FIRST="Subhankar"
AF_KC_USER_LAST="Padhy"
# user:group,group … — test users get <user>@helmsman.dev and a generated
# password in $HELMSMAN_STATE_DIR/keycloak-<user>-password.
AF_KC_USERS="subhankar:/teams/dev-team af-platform-user:/teams/platform-team af-readonly-user:/teams/dev-team,/readonly"
AF_KC_PF_PORT="18081"
# Stage 10.5: how long to wait for Argo CD's first sync of the oauth2-proxy Application.
OAUTH2_PROXY_WAIT_SECONDS="${OAUTH2_PROXY_WAIT_SECONDS:-300}"

RESET_MODE=false
BOOTSTRAP_MODE=false     # --bootstrap: create missing clusters and install everything; never deletes
PRINT_CONFIG=false

# One line per run in $HELMSMAN_STATE_DIR/dev-up.log (mode 600): UTC start and end, the flags
# given (option names only; anything else is shown as <arg>), the mode banner and the exit code.
# No secrets and no command output (WO-1.5a).
DEV_UP_LOG="$HELMSMAN_STATE_DIR/dev-up.log"
DEV_UP_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
DEV_UP_MODE="not reached"
DEV_UP_FLAGS=""
for arg in "$@"; do
  case "$arg" in
    -*) DEV_UP_FLAGS="${DEV_UP_FLAGS:+$DEV_UP_FLAGS }${arg%%=*}" ;;
    *)  DEV_UP_FLAGS="${DEV_UP_FLAGS:+$DEV_UP_FLAGS }<arg>" ;;
  esac
done
record_run() {
  local rc="$1"
  mkdir -p "$HELMSMAN_STATE_DIR" 2>/dev/null || return 0
  ( umask 077
    printf 'start=%s end=%s flags="%s" mode="%s" exit=%s\n' "$DEV_UP_START" \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${DEV_UP_FLAGS:-none}" "$DEV_UP_MODE" "$rc" >> "$DEV_UP_LOG"
  ) 2>/dev/null || true
  chmod 600 "$DEV_UP_LOG" 2>/dev/null || true
}

# =============================================================================
# Color helpers
# =============================================================================
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

log_info()  { echo -e "${BLUE}[INFO]${NC}  $1"; }
log_ok()    { echo -e "${GREEN}[OK]${NC}    $1"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_step()  { echo -e "\n${BOLD}${CYAN}── $1 ──${NC}"; }

kill_port_process() {
    local port="$1"
    if command -v fuser >/dev/null 2>&1; then
        fuser -k "${port}/tcp" 2>/dev/null || true
    elif command -v lsof >/dev/null 2>&1; then
        lsof -ti:"${port}" | xargs kill -9 2>/dev/null || true
    fi
    pkill -f "port-forward.*${port}" 2>/dev/null || true
}

cleanup() {
    if [ -n "$ARGOCD_PF_PID" ]; then
        kill "$ARGOCD_PF_PID" 2>/dev/null || true
    fi
    kill_port_process "${ARGOCD_PF_PORT}"
}
trap 'rc=$?; cleanup; record_run "$rc"' EXIT

# =============================================================================
# Argument parsing
# =============================================================================
for arg in "$@"; do
  case $arg in
    --reset|--clean|-c) RESET_MODE=true ;;
    --bootstrap) BOOTSTRAP_MODE=true ;;
    --print-config) PRINT_CONFIG=true ;;
    --help|-h)
      echo "Usage: ./scripts/dev-up-gemini.sh [OPTIONS]"
      echo "  --reset, --clean, -c    Full rebuild from scratch (DELETES the named clusters first)"
      echo "  --bootstrap             Create the named clusters if missing, then install everything;"
      echo "                          never deletes. Used by scripts/bootstrap.sh"
      echo "  --print-config          Print the resolved settings and exit (touches nothing)"
      echo "  --help, -h              Show this help"
      exit 0 ;;
  esac
done
if $RESET_MODE && $BOOTSTRAP_MODE; then
  echo "--reset and --bootstrap are mutually exclusive" >&2; exit 2
fi
if $PRINT_CONFIG; then
  for v in CLUSTER_PREFIX HUB_CLUSTER_NAME SPOKE_CLUSTER_NAME HUB_CTX SPOKE_CTX ARGO_SPOKE_NAME \
           CLUSTER_SECRET_NAME HUB_HOST_PORT_ARGOCD HUB_HOST_PORT_GRAFANA ARGOCD_VERSION ARGOCD_PF_PORT \
           AF_KC_PF_PORT OAUTH2_PROXY_WAIT_SECONDS FLEET_REPO FLEET_DIR OPERATOR_DIR CLUSTERS_DIR HELMSMAN_STATE_DIR; do
    printf '%s=%s\n' "$v" "${!v}"
  done
  trap - EXIT; exit 0
fi

echo -e "\n${BOLD}${BLUE}========================================${NC}"
echo -e "${BOLD}${BLUE}  Helmsman Platform Bootstrap           ${NC}"
if $RESET_MODE; then
  DEV_UP_MODE="FULL RESET"
  echo -e "${BOLD}${RED}  Mode: FULL RESET                      ${NC}"
elif $BOOTSTRAP_MODE; then
  DEV_UP_MODE="BOOTSTRAP"
  echo -e "${BOLD}${GREEN}  Mode: BOOTSTRAP (create if missing)   ${NC}"
else
  DEV_UP_MODE="RECOVERY (Docker restart)"
  echo -e "${BOLD}${GREEN}  Mode: RECOVERY (Docker restart)       ${NC}"
fi
echo -e "${BOLD}${BLUE}========================================${NC}\n"


# ─────────────────────────────────────────────────────────────────────────────
# Credentials (WO-1.5a). This script holds no credential defaults: each value
# comes from the environment or from a mode-600 file in $HELMSMAN_STATE_DIR.
# helmsman-fleet/docs/credentials.md says where each one originates. Checked
# here, before anything touches a cluster.
# ─────────────────────────────────────────────────────────────────────────────
MISSING_CREDENTIALS=()
load_credential() {  # VAR FILE DESCRIPTION
  local var="$1" file="$2" what="$3"
  if [ -z "${!var:-}" ] && [ -f "$file" ]; then
    if [ -n "$(find "$file" -perm /077 2>/dev/null)" ]; then
      chmod 600 "$file" && log_warn "$file was readable by group/others; set it to mode 600"
    fi
    printf -v "$var" '%s' "$(tr -d '\n' < "$file")"
  fi
  if [ -z "${!var:-}" ]; then
    MISSING_CREDENTIALS+=("$var: $what. Set it with 'export $var=...' or write it to $file (chmod 600)")
  fi
}
# --reset reads a fresh Argo CD password from argocd-initial-admin-secret.
# --bootstrap sets the Argo CD password to $ARGOCD_PASS_FILE (from the seed) when that file exists.
if $BOOTSTRAP_MODE; then
  [ -z "${ARGOCD_PASS:-}" ] && [ -f "$ARGOCD_PASS_FILE" ] && ARGOCD_PASS="$(tr -d '\n' < "$ARGOCD_PASS_FILE")"
elif ! $RESET_MODE; then
  load_credential ARGOCD_PASS "$ARGOCD_PASS_FILE" "Argo CD admin password (a --reset run writes this file)"
fi
load_credential KEYCLOAK_ADMIN_PASS "$HELMSMAN_STATE_DIR/keycloak-admin-password" "Keycloak master-realm admin password"
load_credential VAULT_TOKEN "$HELMSMAN_STATE_DIR/vault-root-token" "Vault dev-mode root token (dev-up writes it to hub Secret vault/vault-root-token, which Vault reads at start)"
load_credential GRAFANA_ADMIN_PASS "$HELMSMAN_STATE_DIR/grafana-admin-password" "Grafana admin password (hub Secret monitoring/grafana-admin-credentials)"
if [ ${#MISSING_CREDENTIALS[@]} -gt 0 ]; then
  log_error "Missing credentials; nothing has been changed. See helmsman-fleet/docs/credentials.md"
  for m in "${MISSING_CREDENTIALS[@]}"; do log_error "  $m"; done
  exit 2
fi
log_ok "Credentials loaded (environment or $HELMSMAN_STATE_DIR, values not shown)"

# Argo CD session token from the API (POST /api/v1/session). The password is passed to
# python in its environment and sent in the request body; the token is exported as
# ARGOCD_AUTH_TOKEN, which the argocd CLI reads, so no password is on any command line.
argocd_token() {  # PASSWORD -> prints a session token; non-zero on failure
  ARGOCD_LOGIN_PASS="$1" ARGOCD_LOGIN_USER="$ARGOCD_USER" python3 - "localhost:${ARGOCD_PF_PORT}" <<'PY'
import json, os, ssl, sys, urllib.error, urllib.request
body = json.dumps({"username": os.environ["ARGOCD_LOGIN_USER"],
                   "password": os.environ["ARGOCD_LOGIN_PASS"]}).encode()
for url, ctx in (("https://%s/api/v1/session" % sys.argv[1], ssl._create_unverified_context()),
                 ("http://%s/api/v1/session" % sys.argv[1], None)):
    try:
        req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=15, context=ctx) as r:
            print(json.load(r)["token"]); sys.exit(0)
    except urllib.error.HTTPError as e:
        print("HTTP %d" % e.code, file=sys.stderr); sys.exit(1)
    except Exception as e:
        err = str(e)
print(err, file=sys.stderr); sys.exit(1)
PY
}
argocd_set_password() {  # CURRENT NEW: change the admin password through the API
  local tok
  tok=$(argocd_token "$1") || return 1
  ARGOCD_TOK="$tok" ARGOCD_CUR="$1" ARGOCD_NEW="$2" python3 - "localhost:${ARGOCD_PF_PORT}" <<'PY'
import json, os, ssl, sys, urllib.request
body = json.dumps({"name": "admin", "currentPassword": os.environ["ARGOCD_CUR"],
                   "newPassword": os.environ["ARGOCD_NEW"]}).encode()
req = urllib.request.Request("https://%s/api/v1/account/password" % sys.argv[1], data=body, method="PUT",
                             headers={"Content-Type": "application/json",
                                      "Authorization": "Bearer " + os.environ["ARGOCD_TOK"]})
urllib.request.urlopen(req, timeout=15, context=ssl._create_unverified_context())
PY
}
argocd_cli_login() {  # tries N times; exports ARGOCD_AUTH_TOKEN for the argocd CLI
  local n="$1" pause="$2" i tok
  LOGIN_ERR=""
  for i in $(seq 1 "$n"); do
    if tok=$(argocd_token "$ARGOCD_PASS" 2>/tmp/argocd-login.err); then
      export ARGOCD_AUTH_TOKEN="$tok"
      return 0
    fi
    LOGIN_ERR=$(tail -1 /tmp/argocd-login.err 2>/dev/null)
    log_warn "Login attempt $i/$n failed: ${LOGIN_ERR} — waiting ${pause}s..."
    sleep "$pause"
  done
  return 1
}
render_kind_config() {  # FILE NAME -> path of a temp copy with the configured name and host ports
  local out
  out=$(mktemp "/tmp/kind-${2}.XXXXXX.yaml")
  sed -e "s/^name: .*/name: ${2}/" \
      -e "s/hostPort: 8080\$/hostPort: ${HUB_HOST_PORT_ARGOCD}/" \
      -e "s/hostPort: 30030\$/hostPort: ${HUB_HOST_PORT_GRAFANA}/" "$1" > "$out"
  echo "$out"
}
create_kind_cluster() {  # NAME CONFIG-FILE: creates it; with --bootstrap an existing cluster is kept
  local name="$1" file="$CLUSTERS_DIR/$2" cfg
  if $BOOTSTRAP_MODE && kind get clusters 2>/dev/null | grep -qx "$name"; then
    log_ok "Kind cluster $name already exists (kept)"
    return 0
  fi
  [ -f "$file" ] || { log_error "$2 not found in $CLUSTERS_DIR"; exit 1; }
  cfg=$(render_kind_config "$file" "$name")
  kind create cluster --name "$name" --config "$cfg" || { rm -f "$cfg"; log_error "kind create cluster $name failed"; exit 1; }
  rm -f "$cfg"
  log_ok "Kind cluster $name created"
}

# Vault root token Secret on the hub (platform/vault/deployment.yaml reads it). Vault -dev reads
# it only at start: a changed value takes effect on the next Vault restart, which empties Vault.
ensure_vault_root_secret() {
  kubectl --context "$HUB_CTX" get namespace vault > /dev/null 2>&1 || \
    kubectl --context "$HUB_CTX" create namespace vault > /dev/null 2>&1 || true
  kubectl --context "$HUB_CTX" create secret generic vault-root-token -n vault \
    --from-file=token=<(printf '%s' "$VAULT_TOKEN") \
    --dry-run=client -o yaml | kubectl --context "$HUB_CTX" apply -f - > /dev/null 2>&1 || true
  # Read it back: Vault starts with whatever this Secret holds, so a stale or missing value
  # would lock every reader out. Compared in the shell; the value is never printed.
  local got
  got=$(kubectl --context "$HUB_CTX" -n vault get secret vault-root-token \
        -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null) || true
  if [ "$got" != "$VAULT_TOKEN" ]; then
    log_error "hub Secret vault/vault-root-token does not hold the Vault token from the state file"
    exit 1
  fi
}

# Grafana admin Secret on the hub (chart: grafana.admin.existingSecret). The value goes in via
# --from-file on a process substitution so it never appears in a process's arguments.
ensure_grafana_admin_secret() {
  kubectl --context "$HUB_CTX" get namespace monitoring > /dev/null 2>&1 || \
    kubectl --context "$HUB_CTX" create namespace monitoring > /dev/null 2>&1 || true
  kubectl --context "$HUB_CTX" create secret generic grafana-admin-credentials -n monitoring \
    --from-literal=admin-user=admin \
    --from-file=admin-password=<(printf '%s' "$GRAFANA_ADMIN_PASS") \
    --dry-run=client -o yaml | kubectl --context "$HUB_CTX" apply -f - > /dev/null 2>&1 || true
}
# =============================================================================
# RESET MODE — destroy and recreate clusters
# =============================================================================
if $RESET_MODE || $BOOTSTRAP_MODE; then
if $RESET_MODE; then
  log_step "Stage R1: Destroying existing Kind clusters"
  kind delete cluster --name "$HUB_CLUSTER_NAME" 2>/dev/null && log_ok "Hub cluster deleted" || log_warn "Hub cluster not found"
  kind delete cluster --name "$SPOKE_CLUSTER_NAME" 2>/dev/null && log_ok "Spoke cluster deleted" || log_warn "Spoke cluster not found"

fi
  log_step "Stage R2: Creating Kind clusters"
  create_kind_cluster "$HUB_CLUSTER_NAME" hub-cluster.yaml
  create_kind_cluster "$SPOKE_CLUSTER_NAME" onprem-spoke-cluster.yaml

  log_step "Stage R3: Installing Argo CD on Hub"
  kubectl --context "$HUB_CTX" create namespace argocd --dry-run=client -o yaml | \
    kubectl --context "$HUB_CTX" apply -f -

  # Fix: Use --server-side --force-conflicts to prevent "annotation too long (>256KB)" on CRDs
  kubectl --context "$HUB_CTX" apply --server-side --force-conflicts -n argocd \
    -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

  # Fix: Increase git clone timeout for initial large repository fetches
  kubectl --context "$HUB_CTX" patch configmap argocd-cmd-params-cm \
    -n argocd --type merge \
    -p '{"data":{"reposerver.git.request.timeout":"300"}}'

  # Wait sequentially for backend dependencies before checking argocd-server
  log_info "Waiting for Argo CD backend dependencies (redis, repo-server)..."
  kubectl --context "$HUB_CTX" rollout status deployment/argocd-redis -n argocd --timeout=300s
  kubectl --context "$HUB_CTX" rollout status deployment/argocd-repo-server -n argocd --timeout=300s

  log_info "Waiting for argocd-server to be ready..."
  kubectl --context "$HUB_CTX" rollout status deployment/argocd-server -n argocd --timeout=300s

  # Ensure pods have the Ready condition set
  kubectl --context "$HUB_CTX" wait --for=condition=ready pod \
    -l app.kubernetes.io/name=argocd-server -n argocd --timeout=60s

  # Patch argocd-server to NodePort 30080 for browser/CLI access
  kubectl --context "$HUB_CTX" patch svc argocd-server -n argocd \
    -p '{"spec":{"type":"NodePort","ports":[{"port":443,"targetPort":8080,"nodePort":30080}]}}'

  # Admin password. --reset keeps Argo CD's random initial password and saves it;
  # --bootstrap with a password file (from the seed) changes it to that value in Stage R4.
  ARGOCD_INITIAL_PASS=$(kubectl --context "$HUB_CTX" \
    get secret argocd-initial-admin-secret -n argocd \
    -o jsonpath="{.data.password}" 2>/dev/null | base64 -d)
  if $BOOTSTRAP_MODE && [ -n "${ARGOCD_PASS:-}" ]; then
    log_ok "Argo CD installed. The admin password will be set from $ARGOCD_PASS_FILE"
  else
    ARGOCD_PASS="$ARGOCD_INITIAL_PASS"
    mkdir -p "$(dirname "$ARGOCD_PASS_FILE")"
    ( umask 077; printf '%s' "$ARGOCD_PASS" > "$ARGOCD_PASS_FILE" )
    chmod 600 "$ARGOCD_PASS_FILE"
    log_ok "Argo CD installed. Admin password saved to $ARGOCD_PASS_FILE"
    kubectl --context "$HUB_CTX" delete secret argocd-initial-admin-secret -n argocd --ignore-not-found
  fi

  # Restart repo-server to pick up timeout config
  kubectl --context "$HUB_CTX" rollout restart deployment/argocd-repo-server -n argocd
  kubectl --context "$HUB_CTX" rollout status deployment/argocd-repo-server \
    -n argocd --timeout=120s

  log_step "Stage R3.5: Pre-seeding Hub Platform Bootstrap Secrets"
  ensure_grafana_admin_secret
  log_ok "grafana-admin-credentials pre-seeded on Hub"
  ensure_vault_root_secret
  log_ok "vault-root-token pre-seeded on Hub (read by Vault at start)"
  # Create Keycloak namespace and secret to prevent CreateContainerConfigError
  kubectl --context "$HUB_CTX" create namespace keycloak --dry-run=client -o yaml | \
    kubectl --context "$HUB_CTX" apply -f -
  
  kubectl --context "$HUB_CTX" create secret generic keycloak-admin-credentials \
    -n keycloak \
    --from-literal=admin-user="$KEYCLOAK_ADMIN_USER" \
    --from-file=admin-password=<(printf '%s' "$KEYCLOAK_ADMIN_PASS") \
    --from-literal=username="$KEYCLOAK_ADMIN_USER" \
    --from-file=password=<(printf '%s' "$KEYCLOAK_ADMIN_PASS") \
    --dry-run=client -o yaml | kubectl --context "$HUB_CTX" apply -f -
  log_ok "Keycloak admin credentials pre-seeded on Hub"

  log_step "Stage R4: Setting up Argo CD port-forward and login"
  kill_port_process "${ARGOCD_PF_PORT}"
  sleep 2
  kubectl --context "$HUB_CTX" port-forward svc/argocd-server \
    -n argocd "${ARGOCD_PF_PORT}":80 > /tmp/argocd-pf.log 2>&1 &
  ARGOCD_PF_PID=$!
  sleep 8

  if [ -f "$ARGOCD_PASS_FILE" ]; then
    ARGOCD_PASS=$(tr -d '\n' < "$ARGOCD_PASS_FILE")
  fi

  # --bootstrap: move the admin password from Argo CD's initial one to the seed's value
  if $BOOTSTRAP_MODE && [ -n "${ARGOCD_INITIAL_PASS:-}" ] && [ "$ARGOCD_INITIAL_PASS" != "$ARGOCD_PASS" ]; then
    for attempt in 1 2 3 4 5; do
      if argocd_set_password "$ARGOCD_INITIAL_PASS" "$ARGOCD_PASS" 2>/dev/null; then
        log_ok "Argo CD admin password set from $ARGOCD_PASS_FILE"
        kubectl --context "$HUB_CTX" delete secret argocd-initial-admin-secret -n argocd --ignore-not-found
        break
      fi
      log_warn "Setting the Argo CD admin password: attempt $attempt failed, retrying..."
      sleep 10
    done
  fi

  if argocd_cli_login 3 10; then
    log_ok "Argo CD CLI logged in"
  fi

  log_step "Stage R5: Registering fleet repository"
  argocd repo add "$FLEET_REPO" --server "localhost:${ARGOCD_PF_PORT}" --insecure 2>/dev/null || true
  log_ok "Fleet repo registered: $FLEET_REPO"

  log_step "Stage R6: Registering spoke cluster"
  kubectl --context "$SPOKE_CTX" apply -f - <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: argocd-manager
  namespace: kube-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: argocd-manager-role
rules:
- apiGroups: ['*']
  resources: ['*']
  verbs: ['*']
- nonResourceURLs: ['*']
  verbs: ['*']
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: argocd-manager-role-binding
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: argocd-manager-role
subjects:
- kind: ServiceAccount
  name: argocd-manager
  namespace: kube-system
---
apiVersion: v1
kind: Secret
metadata:
  name: argocd-manager-token
  namespace: kube-system
  annotations:
    kubernetes.io/service-account.name: argocd-manager
type: kubernetes.io/service-account-token
EOF

  sleep 5
  SPOKE_TOKEN=$(kubectl --context "$SPOKE_CTX" \
    get secret argocd-manager-token -n kube-system \
    -o jsonpath='{.data.token}' | base64 -d)

  SPOKE_IP=$(docker inspect "${SPOKE_CLUSTER_NAME}-control-plane" \
    --format='{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')

  kubectl --context "$HUB_CTX" apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${CLUSTER_SECRET_NAME}
  namespace: ${ARGOCD_NAMESPACE}
  labels:
    argocd.argoproj.io/secret-type: cluster
    platform-enabled: "true"
type: Opaque
stringData:
  name: ${ARGO_SPOKE_NAME}
  server: https://${SPOKE_IP}:6443
  config: |
    {"bearerToken":"${SPOKE_TOKEN}","tlsClientConfig":{"insecure":true}}
EOF
  log_ok "Spoke cluster registered at https://${SPOKE_IP}:6443"

  log_step "Stage R6.5: Pre-seeding Spoke Platform Bootstrap Secrets"
  kubectl --context "$SPOKE_CTX" create namespace external-secrets --dry-run=client -o yaml | \
    kubectl --context "$SPOKE_CTX" apply -f -
  
  kubectl --context "$SPOKE_CTX" create secret generic vault-token \
    -n external-secrets \
    --from-file=token=<(printf '%s' "$VAULT_TOKEN") \
    --dry-run=client -o yaml | kubectl --context "$SPOKE_CTX" apply -f -
  log_ok "Vault token secret pre-seeded on Spoke for ESO"

  log_step "Stage R7: Applying platform Argo CD Applications from fleet repo"
  TMP_FLEET=$(mktemp -d)
  git clone --depth=1 "$FLEET_REPO" "$TMP_FLEET" 2>/dev/null
  
  for app_file in "$TMP_FLEET"/platform/*/argocd-application.yaml \
                  "$TMP_FLEET"/platform/kyverno/policies/argocd-application.yaml \
                  "$TMP_FLEET"/platform/envoy-gateway/spoke-application.yaml \
                  "$TMP_FLEET"/apps/*/argocd-application.yaml; do
    # The operator Application is for cloud environments only; on kind the
    # operator is deployed by Stage 4.5 and must never be Argo-managed.
    case "$app_file" in
      */platform/helmsman-operator/*) log_info "Skipped (cloud only): $app_file"; continue ;;
    esac
    if [ -f "$app_file" ]; then
      kubectl --context "$HUB_CTX" apply -f "$app_file"
      log_ok "Applied: $app_file"
    fi
  done

  # platform/observability/ doesn't follow the argocd-application.yaml naming
  # convention (loki-application.yaml, loki-nodeport.yaml, kube-prometheus-
  # stack-application.yaml, and spoke/promtail-application.yaml nested a level
  # deeper) — the glob above misses it entirely, so apply it explicitly.
  if [ -d "$TMP_FLEET/platform/observability" ]; then
    find "$TMP_FLEET/platform/observability" -name "*.yaml" -print0 | \
      while IFS= read -r -d '' obs_file; do
        kubectl --context "$HUB_CTX" apply -f "$obs_file"
        log_ok "Applied: $obs_file"
      done
  fi

  if [ -f "$TMP_FLEET/applicationsets/apps-appset.yaml" ]; then
    kubectl --context "$HUB_CTX" apply -f "$TMP_FLEET/applicationsets/apps-appset.yaml"
    log_ok "Applied: helmsman-apps ApplicationSet"
  fi

  rm -rf "$TMP_FLEET"
  log_info "Waiting 30s for platform apps to begin syncing..."
  sleep 30

fi
# =============================================================================
# END RESET MODE
# =============================================================================

# =============================================================================
# Stage 1: Container health — start any stopped containers
# =============================================================================
log_step "Stage 1: Kind Container Health"

ALL_CONTAINERS=(
  "${HUB_CLUSTER_NAME}-control-plane"
  "${HUB_CLUSTER_NAME}-worker"
  "${HUB_CLUSTER_NAME}-worker2"
  "${SPOKE_CLUSTER_NAME}-control-plane"
  "${SPOKE_CLUSTER_NAME}-worker"
)

# After a host reboot Docker Desktop can break a kind node in two ways:
#  - drop its endpoint on the `kind` network (NetworkMode is still "kind" but
#    Networks is empty). kind's entrypoint then exits at boot with
#    "have an old IPv4 address but no current IPv4 address (!)".
#  - refuse to start it because another container that came up first now owns
#    one of its published host ports (hub control-plane: 8080 → NodePort 30080).
# A failed start also rolls back a fresh `docker network connect`, so check
# the endpoint before every attempt and confirm the node really booted.
container_ip() {
  docker inspect "$1" --format='{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' 2>/dev/null || echo ""
}

start_kind_container() {
  local c=$1 attempt err port owner
  for attempt in 1 2; do
    if [ "$(docker inspect "$c" --format '{{len .NetworkSettings.Networks}}' 2>/dev/null)" = "0" ]; then
      log_warn "$c lost its endpoint on the kind network — reconnecting"
      docker network connect kind "$c" > /dev/null 2>&1 || true
    fi
    if ! err=$(docker start "$c" 2>&1 > /dev/null); then
      port=$(echo "$err" | sed -n 's/.*Bind for [^ ]*:\([0-9][0-9]*\) failed.*/\1/p')
      if [ -n "$port" ]; then
        owner=$(docker ps --format '{{.Names}}|{{.Ports}}' | grep -E ":${port}->" | cut -d'|' -f1 | head -1)
        log_error "$c cannot start: host port $port is already in use by ${owner:-a process outside Docker}"
        log_error "  Free it (e.g. 'docker stop ${owner:-<container>}', or move that app to another port) and re-run."
      else
        log_error "$c failed to start: $err"
      fi
      return 1
    fi
    # kind's entrypoint exits within seconds if it has no IP; wait to be sure
    for i in {1..10}; do
      [ "$(docker inspect "$c" --format '{{.State.Status}}' 2>/dev/null)" = "running" ] && \
        [ -n "$(container_ip "$c")" ] && return 0
      sleep 2
    done
    log_warn "$c exited during boot: $(docker logs --tail 1 "$c" 2>&1)"
  done
  log_error "$c did not come up — check: docker logs $c"
  return 1
}

CONTAINERS_STARTED=false
CONTAINERS_FAILED=false
for CONTAINER in "${ALL_CONTAINERS[@]}"; do
  STATUS=$(docker inspect "$CONTAINER" --format='{{.State.Status}}' 2>/dev/null || echo "not_found")
  CONTAINER_IP=$(container_ip "$CONTAINER")
  case "$STATUS" in
    running)
      if [ -z "$CONTAINER_IP" ] || [ "$CONTAINER_IP" = "invalid IP" ]; then
        log_warn "$CONTAINER has no IP — restarting..."
        docker stop "$CONTAINER" > /dev/null 2>&1 || true
        if start_kind_container "$CONTAINER"; then
          log_ok "$CONTAINER restarted ($(container_ip "$CONTAINER"))"
        else
          CONTAINERS_FAILED=true
        fi
        CONTAINERS_STARTED=true
      else
        log_ok "$CONTAINER running ($CONTAINER_IP)"
      fi
      ;;
    exited|stopped|created)
      log_warn "$CONTAINER is stopped — starting..."
      if start_kind_container "$CONTAINER"; then
        log_ok "$CONTAINER started ($(container_ip "$CONTAINER"))"
      else
        CONTAINERS_FAILED=true
      fi
      CONTAINERS_STARTED=true
      ;;
    not_found)
      log_error "$CONTAINER not found. Run with --reset to recreate clusters."
      exit 1
      ;;
  esac
done

if $CONTAINERS_FAILED; then
  log_error "Not all Kind node containers are running — fix the errors above and re-run."
  exit 1
fi

# Docker Desktop restarts kind nodes on its own after a reboot (restart
# policy), so "this run started them" misses most real restarts. Any node that
# (re)started after the last successful dev-up run needs the same recovery.
LAST_RUN_FILE="$HELMSMAN_STATE_DIR/last-dev-up"
if ! $CONTAINERS_STARTED; then
  LAST_RUN=$(cat "$LAST_RUN_FILE" 2>/dev/null || echo 0)
  for CONTAINER in "${ALL_CONTAINERS[@]}"; do
    STARTED_AT=$(date -d "$(docker inspect "$CONTAINER" --format '{{.State.StartedAt}}')" +%s 2>/dev/null || echo 0)
    if [ "$STARTED_AT" -gt "$LAST_RUN" ]; then
      log_info "$CONTAINER restarted since the last dev-up run — treating as a Docker restart"
      CONTAINERS_STARTED=true
    fi
  done
fi

if $CONTAINERS_STARTED; then
  log_info "Containers started — waiting 25s for API servers..."
  sleep 25
fi

# =============================================================================
# Stage 2: Discover IPs
# =============================================================================
log_step "Stage 2: IP Discovery"

HUB_IP=$(docker inspect "${HUB_CLUSTER_NAME}-worker" \
  --format='{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' 2>/dev/null || \
  docker inspect "${HUB_CLUSTER_NAME}-control-plane" \
  --format='{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')

SPOKE_IP=$(docker inspect "${SPOKE_CLUSTER_NAME}-control-plane" \
  --format='{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')

if [ -z "$HUB_IP" ] || [ -z "$SPOKE_IP" ]; then
  log_error "Could not determine cluster IPs — are containers running?"
  exit 1
fi
log_ok "Hub worker IP: $HUB_IP"
log_ok "Spoke control-plane IP: $SPOKE_IP"

kubectl --context "$HUB_CTX" get nodes --no-headers > /dev/null 2>&1 && \
  log_ok "Hub API server reachable" || { log_error "Hub API server not responding"; exit 1; }
kubectl --context "$SPOKE_CTX" get nodes --no-headers > /dev/null 2>&1 && \
  log_ok "Spoke API server reachable" || { log_error "Spoke API server not responding"; exit 1; }

# =============================================================================
# Stage 3: Network Recovery (kube-proxy + kindnet + CoreDNS, Hub and Spoke)
# =============================================================================
# After a Docker restart kube-proxy rules and CoreDNS conntrack go stale, and
# kindnet can lose its API watch (log: "Failed to watch … NetworkPolicy … TLS
# handshake timeout"). kindnet then enforces stale NetworkPolicy rules and
# silently drops traffic into namespaces that have policies (sample-app).
log_step "Stage 3: Network Recovery"

# kind ships kindnet with a 100m CPU limit. kindnet also enforces
# NetworkPolicy by judging every new pod connection in userspace (nfqueue),
# and at 100m it was CPU-throttled in >99% of periods: API watches timed out
# and queued connections stalled (Argo CD/CoreDNS on the hub, sample-app on
# the spoke). Give it real headroom; kind re-creates it with the default on
# --reset, so this is enforced on every run.
KINDNET_RESOURCES='{"requests":{"cpu":"100m","memory":"50Mi"},"limits":{"cpu":"1","memory":"256Mi"}}'
for NET_CTX in "$HUB_CTX" "$SPOKE_CTX"; do
  KINDNET_CPU_LIMIT=$(kubectl --context "$NET_CTX" -n kube-system get ds kindnet \
    -o jsonpath='{.spec.template.spec.containers[0].resources.limits.cpu}' 2>/dev/null || echo "")
  if [ "$KINDNET_CPU_LIMIT" = "1" ]; then
    log_ok "kindnet CPU limit OK on $NET_CTX"
  elif kubectl --context "$NET_CTX" -n kube-system patch ds kindnet --type=json \
      -p="[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/resources\",\"value\":${KINDNET_RESOURCES}}]" \
      > /dev/null 2>&1; then
    kubectl --context "$NET_CTX" -n kube-system rollout status ds/kindnet --timeout=120s > /dev/null 2>&1 || true
    log_ok "kindnet CPU limit raised ${KINDNET_CPU_LIMIT:-?} → 1 on $NET_CTX"
  else
    log_warn "Could not patch kindnet resources on $NET_CTX"
  fi
done

for NET_CTX in "$HUB_CTX" "$SPOKE_CTX"; do
  NET_LABEL=$([ "$NET_CTX" = "$HUB_CTX" ] && echo Hub || echo Spoke)
  COREDNS_READY=$(kubectl --context "$NET_CTX" get pods -n kube-system \
    -l k8s-app=kube-dns --no-headers 2>/dev/null | grep -c "Running" || true)
  KINDNET_WATCH_ERRORS=$(kubectl --context "$NET_CTX" logs -n kube-system -l app=kindnet \
    --since=10m --tail=-1 2>/dev/null | grep -c "Failed to watch" || true)

  NET_REASON=""
  $CONTAINERS_STARTED && NET_REASON="containers restarted"
  [ "${COREDNS_READY:-0}" -lt 1 ] && NET_REASON="CoreDNS not Running"
  [ "${KINDNET_WATCH_ERRORS:-0}" -gt 0 ] && NET_REASON="kindnet lost its API watch (${KINDNET_WATCH_ERRORS} errors in 10m)"

  if [ -n "$NET_REASON" ]; then
    log_info "$NET_LABEL network recovery: $NET_REASON"
    for NET_RES in daemonset/kube-proxy daemonset/kindnet deployment/coredns; do
      kubectl --context "$NET_CTX" rollout restart "$NET_RES" -n kube-system > /dev/null 2>&1 || true
      if kubectl --context "$NET_CTX" rollout status "$NET_RES" -n kube-system --timeout=90s > /dev/null 2>&1; then
        log_ok "${NET_RES#*/} restarted on $NET_LABEL"
      else
        log_warn "${NET_RES#*/} restart on $NET_LABEL did not finish within 90s"
      fi
    done
    NETWORK_RECOVERED=true
  else
    log_ok "$NET_LABEL network healthy — skipping recovery"
  fi
done

if ${NETWORK_RECOVERED:-false}; then
  log_info "Waiting 15s for DNS to stabilise..."
  sleep 15
fi

# =============================================================================
# Stage 4: Argo CD Component Recovery
# =============================================================================
log_step "Stage 4: Argo CD Recovery"

if $CONTAINERS_STARTED; then
  for COMPONENT in argocd-redis argocd-server argocd-applicationset-controller; do
    kubectl --context "$HUB_CTX" rollout restart "deployment/$COMPONENT" \
      -n argocd > /dev/null 2>&1
    kubectl --context "$HUB_CTX" rollout status "deployment/$COMPONENT" \
      -n argocd --timeout=90s > /dev/null 2>&1
    log_ok "$COMPONENT restarted"
  done
  log_info "Waiting 15s for Argo CD to initialise..."
  sleep 15
else
  log_ok "Argo CD recovery not needed"
fi

# =============================================================================
# Stage 4.5: Helmsman Operator Deployment (Spoke)
# =============================================================================
# Runs after Stages 1–3 so the spoke API server and node networking are up.
# Builds from OPERATOR_DIR; skipped (with a warning) if that repo isn't present.
log_step "Stage 4.5: Helmsman Operator Deployment"

if [ -f "$OPERATOR_DIR/Dockerfile" ] && [ -d "$OPERATOR_DIR/config/default" ]; then
  log_info "Building operator image from $OPERATOR_DIR..."
  if docker build -t helmsman-operator:dev \
      --build-arg TARGETOS=linux \
      --build-arg TARGETARCH=amd64 \
      -f "$OPERATOR_DIR/Dockerfile" "$OPERATOR_DIR" > /dev/null 2>&1; then
    kind load docker-image helmsman-operator:dev --name "$SPOKE_CLUSTER_NAME" > /dev/null 2>&1 && \
      log_ok "Operator image loaded into Spoke cluster" || \
      log_warn "kind load docker-image failed"
  else
    log_warn "Operator image build failed, will use the image already on the Spoke"
  fi

  OPERATOR_MANIFESTS="$(mktemp /tmp/helmsman-operator-manifests.XXXXXX.yaml)"

  log_info "Generating operator manifests..."
  (cd "$OPERATOR_DIR" && make manifests > /dev/null 2>&1) && \
    log_ok "CRDs and RBAC generated" || log_warn "make manifests failed"

  if [ -x "$OPERATOR_DIR/bin/kustomize" ]; then
    # config/overlays/kind sets image helmsman-operator:dev and imagePullPolicy: Never
    # (no sed rewriting, no post-apply patch)
    if (cd "$OPERATOR_DIR" && ./bin/kustomize build config/overlays/kind) > "$OPERATOR_MANIFESTS" 2>/dev/null; then
      log_ok "Manifests built via kustomize ($(wc -l < "$OPERATOR_MANIFESTS") lines)"
    else
      log_warn "kustomize build failed"
    fi
  else
    log_warn "$OPERATOR_DIR/bin/kustomize not found — run 'make kustomize' in the operator repo"
  fi

  if [ -s "$OPERATOR_MANIFESTS" ]; then
    kubectl --context "$SPOKE_CTX" apply -f "$OPERATOR_MANIFESTS" > /dev/null 2>&1 && \
      log_ok "Operator manifests applied to Spoke" || log_warn "Operator manifest apply failed"
  fi
  rm -f "$OPERATOR_MANIFESTS"

  if kubectl --context "$SPOKE_CTX" get deployment "$OPERATOR_DEPLOY" -n "$OPERATOR_NS" >/dev/null 2>&1; then
    # Pick up a freshly loaded :dev image even if the pod spec didn't change
    kubectl --context "$SPOKE_CTX" rollout restart "deployment/$OPERATOR_DEPLOY" -n "$OPERATOR_NS" > /dev/null 2>&1 || true
    log_info "Waiting for operator deployment to be ready..."
    kubectl --context "$SPOKE_CTX" rollout status "deployment/$OPERATOR_DEPLOY" \
      -n "$OPERATOR_NS" --timeout=180s > /dev/null 2>&1 && \
      log_ok "Helmsman operator is running on Spoke" || \
      log_warn "Operator rollout not complete — check: kubectl --context $SPOKE_CTX -n $OPERATOR_NS get pods"
  fi
else
  log_warn "Operator repo not found at $OPERATOR_DIR — skipping (set OPERATOR_DIR to override)"
fi

# =============================================================================
# Stage 5: Update Spoke Cluster Secret
# =============================================================================
log_step "Stage 5: Spoke Cluster IP Sync"

STORED_SERVER=$(kubectl --context "$HUB_CTX" \
  get secret "$CLUSTER_SECRET_NAME" -n argocd \
  -o jsonpath='{.data.server}' 2>/dev/null | base64 -d 2>/dev/null || echo "")
EXPECTED_SERVER="https://${SPOKE_IP}:6443"

if [ "$STORED_SERVER" != "$EXPECTED_SERVER" ]; then
  log_warn "Spoke IP drift detected: $STORED_SERVER → $EXPECTED_SERVER"
  OLD_SPOKE_IP=$(echo "$STORED_SERVER" | sed 's|https://||' | cut -d: -f1)

  SPOKE_TOKEN=$(kubectl --context "$SPOKE_CTX" \
    get secret argocd-manager-token -n kube-system \
    -o jsonpath='{.data.token}' 2>/dev/null | base64 -d)

  kubectl --context "$HUB_CTX" delete secret "$CLUSTER_SECRET_NAME" \
    -n argocd > /dev/null 2>&1 || true

  kubectl --context "$HUB_CTX" apply -f - <<EOF > /dev/null
apiVersion: v1
kind: Secret
metadata:
  name: ${CLUSTER_SECRET_NAME}
  namespace: ${ARGOCD_NAMESPACE}
  labels:
    argocd.argoproj.io/secret-type: cluster
    platform-enabled: "true"
type: Opaque
stringData:
  name: ${ARGO_SPOKE_NAME}
  server: https://${SPOKE_IP}:6443
  config: |
    {"bearerToken":"${SPOKE_TOKEN}","tlsClientConfig":{"insecure":true}}
EOF
  log_ok "Cluster Secret updated → https://${SPOKE_IP}:6443"

  if [ -n "${OLD_SPOKE_IP:-}" ]; then
    STALE_APPS=$(kubectl --context "$HUB_CTX" get applications -n argocd \
      -o jsonpath="{range .items[?(@.spec.destination.server=='https://${OLD_SPOKE_IP}:6443')]}{.metadata.name}{'\n'}{end}" \
      2>/dev/null || echo "")
    if [ -n "$STALE_APPS" ]; then
      while IFS= read -r APP; do
        [ -z "$APP" ] && continue
        kubectl --context "$HUB_CTX" patch application "$APP" -n argocd \
          --type=merge \
          -p "{\"spec\":{\"destination\":{\"server\":\"https://${SPOKE_IP}:6443\"}}}" \
          > /dev/null 2>&1 && log_ok "Patched Application: $APP" || true
      done <<< "$STALE_APPS"
    fi
  fi

  kubectl --context "$HUB_CTX" annotate applicationset helmsman-apps \
    -n argocd argocd.argoproj.io/refresh=normal \
    --overwrite > /dev/null 2>&1 || true
  sleep 10
else
  log_ok "Spoke cluster IP current ($SPOKE_IP)"
fi

# =============================================================================
# Stage 6: Update helmsman-platform-config & hub secrets
# =============================================================================
log_step "Stage 6: Platform Secrets Sync"

# Ensure Keycloak admin credentials exist on Hub during recovery mode
kubectl --context "$HUB_CTX" create namespace keycloak --dry-run=client -o yaml | \
  kubectl --context "$HUB_CTX" apply -f - > /dev/null 2>&1 || true

kubectl --context "$HUB_CTX" create secret generic keycloak-admin-credentials \
  -n keycloak \
  --from-literal=admin-user="$KEYCLOAK_ADMIN_USER" \
  --from-file=admin-password=<(printf '%s' "$KEYCLOAK_ADMIN_PASS") \
  --from-literal=username="$KEYCLOAK_ADMIN_USER" \
  --from-file=password=<(printf '%s' "$KEYCLOAK_ADMIN_PASS") \
  --dry-run=client -o yaml | \
  kubectl --context "$HUB_CTX" apply -f - > /dev/null 2>&1 || true
log_ok "keycloak-admin-credentials verified on Hub"
ensure_grafana_admin_secret
log_ok "grafana-admin-credentials verified on Hub"
ensure_vault_root_secret
log_ok "vault-root-token verified on Hub"

APP_NAMESPACES=$(kubectl --context "$SPOKE_CTX" get namespaces \
  --no-headers -o custom-columns=":metadata.name" 2>/dev/null \
  | grep -v "^kube-\|^default\|^local-path\|^external-secrets\|^kyverno" || echo "sample-app")

for NS in $APP_NAMESPACES; do
  # Create the namespace only if it is missing (the list above normally comes
  # from existing namespaces). Never `kubectl apply` a bare Namespace over an
  # existing one: client-side apply's three-way merge drops every label kept in
  # its last-applied annotation, which stripped helmsman-operator-system's
  # labels on every run (WO-1.1b finding; fixed in WO-1.1c).
  kubectl --context "$SPOKE_CTX" get namespace "$NS" > /dev/null 2>&1 || \
    kubectl --context "$SPOKE_CTX" create namespace "$NS" > /dev/null 2>&1 || true

  kubectl --context "$SPOKE_CTX" create secret generic helmsman-platform-config \
    -n "$NS" \
    --from-literal=keycloak-url="http://${HUB_IP}:30081" \
    --from-literal=keycloak-oidc-url="http://host.docker.internal:8081" \
    --from-literal=keycloak-admin-user="$KEYCLOAK_ADMIN_USER" \
    --from-file=keycloak-admin-password=<(printf '%s' "$KEYCLOAK_ADMIN_PASS") \
    --from-literal=keycloak-realm="helmsman" \
    --from-literal=vault-url="http://${HUB_IP}:30082" \
    --from-file=vault-token=<(printf '%s' "$VAULT_TOKEN") \
    --from-literal=cluster-name="$SPOKE_CLUSTER_NAME" \
    --dry-run=client -o yaml | \
    kubectl --context "$SPOKE_CTX" apply -f - > /dev/null 2>&1 || true
  log_ok "helmsman-platform-config updated in namespace: $NS"
done

kubectl --context "$SPOKE_CTX" create namespace external-secrets --dry-run=client -o yaml | \
  kubectl --context "$SPOKE_CTX" apply -f - > /dev/null 2>&1 || true

kubectl --context "$SPOKE_CTX" create secret generic vault-token \
  -n external-secrets \
  --from-file=token=<(printf '%s' "$VAULT_TOKEN") \
  --dry-run=client -o yaml | \
  kubectl --context "$SPOKE_CTX" apply -f - > /dev/null 2>&1 || true
log_ok "vault-token Secret ensured in external-secrets namespace"

# =============================================================================
# Stage 7: Update ESO ClusterSecretStore Vault URL
# =============================================================================
log_step "Stage 7: ESO ClusterSecretStore Sync"

# ESO CRDs come from platform-eso; on a fresh --reset they may not exist yet
# (Stage 10 re-applies the store after ESO syncs).
log_info "Waiting for External Secrets CRDs on Spoke cluster..."
CRD_READY=false
for i in {1..30}; do
  if kubectl --context "$SPOKE_CTX" get crd clustersecretstores.external-secrets.io >/dev/null 2>&1; then
    CRD_READY=true
    break
  fi
  sleep 3
done

if $CRD_READY; then
# Ensure resource is applied on Spoke immediately with current HUB_IP
kubectl --context "$SPOKE_CTX" apply -f - <<EOF > /dev/null 2>&1 || log_warn "ClusterSecretStore apply failed"
apiVersion: external-secrets.io/v1beta1
kind: ClusterSecretStore
metadata:
  name: vault-backend
spec:
  provider:
    vault:
      server: "http://${HUB_IP}:30082"
      path: "secret"
      version: "v2"
      auth:
        tokenSecretRef:
          name: vault-token
          namespace: external-secrets
          key: token
EOF

kubectl --context "$SPOKE_CTX" patch clustersecretstore vault-backend \
  --type='json' \
  -p="[{\"op\":\"replace\",\"path\":\"/spec/provider/vault/server\",\"value\":\"http://${HUB_IP}:30082\"}]" \
  > /dev/null 2>&1 || true

log_ok "ClusterSecretStore vault-backend configured → http://${HUB_IP}:30082"
else
  log_warn "External Secrets CRDs not available on Spoke yet — Stage 10 will retry after platform-eso syncs"
fi

# =============================================================================
# Stage 7.5: Update Promtail (Spoke) Loki client + destination IPs
# =============================================================================
log_step "Stage 7.5: Promtail Loki IP Sync"

# platform-spoke-promtail is applied directly (not via an app-of-apps), so a
# plain `git push` never reaches the live Application object — re-apply the
# manifest with the current HUB_IP/SPOKE_IP baked in, then trigger a sync.
kubectl --context "$HUB_CTX" apply -f - <<EOF > /dev/null 2>&1 || true
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: platform-spoke-promtail
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://grafana.github.io/helm-charts
    chart: promtail
    targetRevision: "6.16.6"
    helm:
      values: |
        config:
          clients:
            - url: http://${HUB_IP}:30031/loki/api/v1/push
          snippets:
            pipelineStages:
              - docker: {}
        # hostNetwork puts Promtail in the node network namespace
        # — the only namespace from which Hub Docker bridge IPs are reachable
        # without a cross-cluster routing setup
        hostNetwork: true
        dnsPolicy: ClusterFirstWithHostNet
        tolerations:
          - operator: Exists
        resources:
          requests:
            cpu: 50m
            memory: 64Mi
          limits:
            cpu: 200m
            memory: 128Mi
  destination:
    server: https://${SPOKE_IP}:6443
    namespace: monitoring
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
EOF

kubectl --context "$HUB_CTX" annotate application platform-spoke-promtail \
  -n argocd argocd.argoproj.io/refresh=hard --overwrite > /dev/null 2>&1 || true

log_ok "Promtail Application synced → clients.url=http://${HUB_IP}:30031, destination=https://${SPOKE_IP}:6443"
log_warn "NOTE: keep this manifest's HUB_IP/SPOKE_IP in sync with platform/observability/spoke/promtail-application.yaml if you edit the chart values there — this stage overwrites the live object from the same source of truth."

# =============================================================================
# Stage 8: Label app namespaces for Kyverno
# =============================================================================
log_step "Stage 8: Kyverno Namespace Labels"

# helmsman.dev/managed=true opts a namespace into the Kyverno app policies
# (managed-by label, non-root, limits, signed images). Platform components
# don't meet them — Promtail runs as root on hostNetwork, the operator and
# Envoy Gateway pods lack app labels — so labelling their namespaces makes
# Kyverno reject their next pod (seen: helmsman-operator rollout stuck).
for NS in $APP_NAMESPACES; do
  if echo "$NS" | grep -qE "$PLATFORM_NAMESPACES_RE"; then
    if [ -n "$(kubectl --context "$SPOKE_CTX" get namespace "$NS" \
        -o jsonpath='{.metadata.labels.helmsman\.dev/managed}' 2>/dev/null)" ]; then
      kubectl --context "$SPOKE_CTX" label namespace "$NS" helmsman.dev/managed- > /dev/null 2>&1 || true
      log_ok "Kyverno label removed from platform namespace: $NS"
    fi
  else
    kubectl --context "$SPOKE_CTX" label namespace "$NS" \
      helmsman.dev/managed=true \
      --overwrite > /dev/null 2>&1 || true
    log_ok "Kyverno label applied: $NS"
  fi
done

# =============================================================================
# Stage 9: Argo CD Login
# =============================================================================
log_step "Stage 9: Argo CD CLI Login"

if [ -f "$ARGOCD_PASS_FILE" ]; then
  ARGOCD_PASS=$(tr -d '\n' < "$ARGOCD_PASS_FILE")
fi

kill_port_process "${ARGOCD_PF_PORT}"
sleep 1

kubectl --context "$HUB_CTX" port-forward svc/argocd-server \
  -n argocd "${ARGOCD_PF_PORT}":80 > /tmp/argocd-pf.log 2>&1 &
ARGOCD_PF_PID=$!

for i in {1..15}; do
  if nc -z localhost "${ARGOCD_PF_PORT}" 2>/dev/null; then break; fi
  sleep 1
done

LOGIN_OK=false
LOGIN_ERR=""
if argocd_cli_login 5 3; then
  log_ok "Argo CD CLI logged in via port-forward :${ARGOCD_PF_PORT}"
  LOGIN_OK=true
fi

if ! $LOGIN_OK; then
  log_error "Argo CD CLI login failed after 5 attempts. If the password file is stale, reset it:"
  log_error "  argocd account bcrypt --password '<new-pass>' | xargs -I{} kubectl --context $HUB_CTX -n argocd patch secret argocd-secret -p '{\"stringData\":{\"admin.password\":\"{}\"}}'"
  log_error "  echo -n '<new-pass>' > $ARGOCD_PASS_FILE && kubectl --context $HUB_CTX -n argocd rollout restart deployment/argocd-server"
fi

# =============================================================================
# Stage 10: Sync platform and application ArgoCD apps
# =============================================================================
log_step "Stage 10: ArgoCD App Sync"

if $LOGIN_OK; then
  PLATFORM_APPS=("platform-eso" "platform-vault" "platform-keycloak" "platform-kyverno" "platform-kyverno-policies")

  for app in "${PLATFORM_APPS[@]}"; do
    if argocd app get "$app" --server "localhost:${ARGOCD_PF_PORT}" \
        --insecure > /dev/null 2>&1; then
      argocd app sync "$app" --async \
        --server "localhost:${ARGOCD_PF_PORT}" --insecure > /dev/null 2>&1 || true
      log_ok "Sync triggered: $app"
    else
      log_warn "$app not found in Argo CD (will appear after fleet repo sync)"
    fi
  done

  log_info "Waiting for Keycloak deployment on Hub to be ready..."
  kubectl --context "$HUB_CTX" rollout status deployment/keycloak -n keycloak \
    --timeout=300s > /dev/null 2>&1 && log_ok "Keycloak ready" || \
    log_warn "Keycloak rollout wait timed out"

  log_info "Waiting for platform-eso deployment to settle on Spoke..."
  sleep 15

  # Stage 7 skips the store when ESO CRDs weren't installed yet (fresh --reset)
  if ! kubectl --context "$SPOKE_CTX" get clustersecretstore vault-backend >/dev/null 2>&1; then
    log_info "Re-applying ClusterSecretStore vault-backend post ESO sync..."
    kubectl --context "$SPOKE_CTX" apply -f - <<EOF > /dev/null 2>&1 || log_warn "ClusterSecretStore apply failed"
apiVersion: external-secrets.io/v1beta1
kind: ClusterSecretStore
metadata:
  name: vault-backend
spec:
  provider:
    vault:
      server: "http://${HUB_IP}:30082"
      path: "secret"
      version: "v2"
      auth:
        tokenSecretRef:
          name: vault-token
          namespace: external-secrets
          key: token
EOF
  fi

  kubectl --context "$SPOKE_CTX" delete job \
    -n sample-app -l argocd.argoproj.io/hook=PreSync \
    --ignore-not-found > /dev/null 2>&1 || true
  log_ok "Stale PreSync hook jobs cleaned up"

  if argocd app get sample-app-helmsman-onprem \
      --server "localhost:${ARGOCD_PF_PORT}" --insecure > /dev/null 2>&1; then
    # No --force: the app uses ServerSideApply=true (Kyverno digest pinning) and Argo rejects
    # force with server-side apply. The stale hook Job is deleted above and the hooks use
    # BeforeHookCreation, so a plain sync re-runs them.
    if argocd app sync sample-app-helmsman-onprem --timeout 120 \
        --server "localhost:${ARGOCD_PF_PORT}" --insecure > /dev/null 2>&1; then
      log_ok "Sync triggered: sample-app-helmsman-onprem"
    else
      log_warn "sample-app-helmsman-onprem sync did not complete within 120s — check: argocd app get sample-app-helmsman-onprem --server localhost:${ARGOCD_PF_PORT} --insecure"
    fi
  fi

  # The sample-app-oidc-register PreSync hook writes a fresh issuer-url (with
  # the current HUB_IP) into Vault every sync, but the already-running `adc`
  # (oauth2-proxy) container has the OLD issuer-url baked into its process
  # env from pod start — it will not pick up the new Secret value without an
  # actual restart, and keeps CrashLoopBackOff-ing on stale-IP OIDC discovery
  # until it does. Detect that and force a restart.
  sleep 5
  ADC_READY=$(kubectl --context "$SPOKE_CTX" get pod sample-app-0 -n sample-app \
    -o jsonpath='{.status.containerStatuses[?(@.name=="adc")].ready}' 2>/dev/null || echo "")
  if [ "$ADC_READY" != "true" ]; then
    log_warn "sample-app-0 'adc' container not ready — likely stale OIDC issuer-url, restarting pod"
    kubectl --context "$SPOKE_CTX" delete pod sample-app-0 -n sample-app --ignore-not-found > /dev/null 2>&1 || true
    kubectl --context "$SPOKE_CTX" wait --for=condition=ready pod/sample-app-0 \
      -n sample-app --timeout=60s > /dev/null 2>&1 && \
      log_ok "sample-app-0 restarted and ready" || \
      log_warn "sample-app-0 still not ready after restart — check: kubectl logs sample-app-0 -n sample-app -c adc --context $SPOKE_CTX"
  else
    log_ok "sample-app-0 'adc' container already ready"
  fi
fi

# AppDeployments (appdeployments/) are delivered by Argo CD: platform-appdeployments (WO-1.5b).

# =============================================================================
# Stage 10.5: AgentForge Platform State
# =============================================================================
# Envoy Gateway, oauth2-proxy and the Kyverno policy live in git, but several
# AgentForge pieces only exist at runtime and do NOT survive a Docker restart:
#   - Vault runs `server -dev` (in-memory)  → secret/agentforge/* is wiped
#   - Keycloak has no PVC                   → realm re-imported bare: the
#     agentforge-gateway client, its groups mapper, the groups and users vanish
#   - auth.keycloak_url and oauth2-proxy's issuer embed HUB_IP → stale on drift
# This stage backs that state up to $HELMSMAN_STATE_DIR on every run and
# restores it from there when it's missing. helmsman-sanity.sh section K
# checks the same items read-only.
log_step "Stage 10.5: AgentForge Platform State"

mkdir -p "$HELMSMAN_STATE_DIR" && chmod 700 "$HELMSMAN_STATE_DIR"

# Python helpers below print "OK: …" / "WARN: …" / "ERR: …" lines
# (streamed, so progress shows while kubectl exec / API calls run)
af_log_lines() {
  while IFS= read -r line; do
    case "$line" in
      "") ;;
      OK:*)   log_ok   "${line#OK: }" ;;
      WARN:*) log_warn "${line#WARN: }" ;;
      *)      log_error "${line#ERR: }" ;;
    esac
  done
}

# --- Argo CD Applications ----------------------------------------------------
# These are kubectl-applied (no app-of-apps), so re-create any that are missing
# from fleet main. Existing ones are left alone.
AF_APP_FILES="platform/envoy-gateway/argocd-application.yaml
platform/envoy-gateway/spoke-application.yaml
platform/oauth2-proxy-agentforge/argocd-application.yaml
platform/kyverno/policies/argocd-application.yaml
apps/agentforge/argocd-application.yaml"
AF_FLEET_TMP=$(mktemp -d)
if git clone -q --depth=1 "$FLEET_REPO" "$AF_FLEET_TMP" 2>/dev/null; then
  while IFS= read -r f; do
    if [ ! -f "$AF_FLEET_TMP/$f" ]; then
      log_warn "$f not found in fleet main"
      continue
    fi
    APP_NAME=$(awk '/^metadata:/{m=1} m && /^  name:/{print $2; exit}' "$AF_FLEET_TMP/$f")
    if kubectl --context "$HUB_CTX" get application "$APP_NAME" -n argocd >/dev/null 2>&1; then
      log_ok "Application $APP_NAME present"
    elif kubectl --context "$HUB_CTX" apply -f "$AF_FLEET_TMP/$f" >/dev/null 2>&1; then
      log_ok "Application $APP_NAME was missing — applied from fleet main"
    else
      log_warn "Application $APP_NAME missing and apply failed ($f)"
    fi
  done <<< "$AF_APP_FILES"
else
  log_warn "Could not clone $FLEET_REPO — skipping Application presence check"
fi
rm -rf "$AF_FLEET_TMP"

# --- agentforge namespace: label + GHCR pull secret --------------------------
kubectl --context "$SPOKE_CTX" create namespace agentforge --dry-run=client -o yaml | \
  kubectl --context "$SPOKE_CTX" apply -f - > /dev/null 2>&1 || true
kubectl --context "$SPOKE_CTX" label namespace agentforge helmsman.dev/managed=true \
  --overwrite > /dev/null 2>&1 && log_ok "agentforge namespace labelled helmsman.dev/managed=true" || \
  log_warn "Could not label agentforge namespace"

# The GHCR token isn't in git, so keep a local copy to survive a --reset.
if kubectl --context "$SPOKE_CTX" get secret ghcr-pull-secret -n agentforge >/dev/null 2>&1; then
  if kubectl --context "$SPOKE_CTX" get secret ghcr-pull-secret -n agentforge \
      -o jsonpath='{.data.\.dockerconfigjson}' 2>/dev/null | base64 -d > "$AF_GHCR_BACKUP.tmp" 2>/dev/null && \
      [ -s "$AF_GHCR_BACKUP.tmp" ]; then
    chmod 600 "$AF_GHCR_BACKUP.tmp" && mv "$AF_GHCR_BACKUP.tmp" "$AF_GHCR_BACKUP"
    log_ok "ghcr-pull-secret present in agentforge (backed up to $AF_GHCR_BACKUP)"
  else
    rm -f "$AF_GHCR_BACKUP.tmp"
    log_warn "ghcr-pull-secret present but could not be backed up"
  fi
elif [ -s "$AF_GHCR_BACKUP" ]; then
  kubectl --context "$SPOKE_CTX" create secret generic ghcr-pull-secret -n agentforge \
    --type=kubernetes.io/dockerconfigjson \
    --from-file=.dockerconfigjson="$AF_GHCR_BACKUP" > /dev/null 2>&1 && \
    log_ok "ghcr-pull-secret was missing — restored from $AF_GHCR_BACKUP" || \
    log_warn "ghcr-pull-secret restore failed"
else
  log_warn "ghcr-pull-secret missing in agentforge and no backup at $AF_GHCR_BACKUP — recreate it:"
  log_warn "  kubectl --context $SPOKE_CTX -n agentforge create secret docker-registry ghcr-pull-secret --docker-server=ghcr.io --docker-username=<user> --docker-password=<PAT>"
fi

# Kyverno's verify-agentforge-signatures reads the private image and its
# signature with this secret, from its own namespace.
if [ -s "$AF_GHCR_BACKUP" ]; then
  kubectl --context "$SPOKE_CTX" -n kyverno create secret generic ghcr-pull-secret \
    --type=kubernetes.io/dockerconfigjson --from-file=.dockerconfigjson="$AF_GHCR_BACKUP" \
    --dry-run=client -o yaml | kubectl --context "$SPOKE_CTX" apply -f - > /dev/null 2>&1 && \
    log_ok "ghcr-pull-secret mirrored to kyverno namespace (image signature checks)" || \
    log_warn "Could not mirror ghcr-pull-secret to kyverno namespace"
fi

# --- Vault: secret/agentforge/* ------------------------------------------------
# Live Vault wins (so values the AgentForge team writes are kept and backed
# up); the backup only fills paths Vault lost. auth.keycloak_url always tracks
# the current HUB_IP.
kubectl --context "$HUB_CTX" rollout status deployment/vault -n vault --timeout=120s > /dev/null 2>&1 || true
VAULT_POD=$(kubectl --context "$HUB_CTX" get pods -n vault --field-selector=status.phase=Running \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
AF_VAULT_OK=false
if [ -z "$VAULT_POD" ]; then
  log_error "No running Vault pod on Hub — cannot check secret/agentforge/*"
else
  log_info "Checking secret/agentforge/* in Vault..."
  if HUB_CTX="$HUB_CTX" VAULT_POD="$VAULT_POD" VAULT_TOKEN="$VAULT_TOKEN" HUB_IP="$HUB_IP" \
    AF_VAULT_PATHS="$AF_VAULT_PATHS" AF_VAULT_BACKUP="$AF_VAULT_BACKUP" AF_KC_CLIENT="$AF_KC_CLIENT" \
    python3 -u - 2>&1 <<'PY' | af_log_lines
import json, os, secrets, subprocess, sys

ctx, pod, tok = os.environ["HUB_CTX"], os.environ["VAULT_POD"], os.environ["VAULT_TOKEN"]
paths = os.environ["AF_VAULT_PATHS"].split()
backup_file = os.environ["AF_VAULT_BACKUP"]
keycloak_url = "http://%s:30081" % os.environ["HUB_IP"]
PLACEHOLDER = {"placeholder": "AgentForge team must populate this path"}

# Keys the AgentForge chart's ExternalSecret (apps/agentforge/templates/
# external-secret.yaml) reads. ESO syncs all-or-nothing, so a missing key
# leaves agentforge-secrets uncreated and Postgres/Flower can't start.
# db/cache point at the chart's own in-cluster Postgres/Redis, so the platform
# generates them; llm/confluence are the AgentForge team's credentials and
# start empty. Existing values are never overwritten.
PG_PASSWORD = secrets.token_urlsafe(18)
REQUIRED = {
    "llm":        {"groq_api_key": ""},
    "db":         {"postgres_password": PG_PASSWORD,
                   "database_url": "postgresql://agentforge:%s@agentforge-postgres.agentforge.svc.cluster.local:5432/agentforge" % PG_PASSWORD},
    "cache":      {"redis_url": "redis://agentforge-redis.agentforge.svc.cluster.local:6379/0"},
    "confluence": {"confluence_url": "", "confluence_email": "", "confluence_api_token": ""},
}

def vault(*args, stdin=None):
    # Token on stdin (first line, read by `read -r`), never in the exec arguments. kubectl exec -i
    # does not pass end-of-input on, so a payload is cut with `head -c <bytes>`.
    payload = stdin or ""
    n = len(payload.encode())
    tail = ('head -c %d | vault "$@"' % n) if n else 'exec vault "$@" </dev/null'
    return subprocess.run(
        ["kubectl", "--context", ctx, "exec", "-i", "-n", "vault", pod, "--", "sh", "-c",
         "read -r VAULT_TOKEN; export VAULT_TOKEN VAULT_ADDR=http://127.0.0.1:8200; " + tail,
         "sh", *args],
        input=tok + "\n" + payload, capture_output=True, text=True)

def get(p):
    r = vault("kv", "get", "-format=json", "secret/agentforge/" + p)
    return json.loads(r.stdout)["data"]["data"] if r.returncode == 0 else None

try:
    with open(backup_file) as f:
        backup = json.load(f)
except (OSError, ValueError):
    backup = {}

desired, failed = {}, False
for p in paths:
    live = get(p)
    data = dict(live or backup.get(p) or ({} if p == "auth" else PLACEHOLDER))
    source = "live" if live else ("backup" if p in backup else "new")
    if p == "auth":
        data["keycloak_client_id"] = os.environ["AF_KC_CLIENT"]
        data["keycloak_realm"] = "helmsman"
        data["keycloak_url"] = keycloak_url
        if not data.get("keycloak_client_secret"):
            data["keycloak_client_secret"] = secrets.token_urlsafe(24)
            print("WARN: auth.keycloak_client_secret generated (no live value or backup)")
        if not data.get("cookie_secret"):
            data["cookie_secret"] = secrets.token_urlsafe(24)   # 32 chars, valid for oauth2-proxy
            print("WARN: auth.cookie_secret generated (no live value or backup)")
    added = []
    req = REQUIRED.get(p, {})
    if p == "db" and "postgres_password" in data and "database_url" not in data:
        # keep the URL consistent with an existing password
        req = dict(req, database_url=req["database_url"].replace(PG_PASSWORD, data["postgres_password"]))
    for k, v in req.items():
        if k not in data:
            data[k] = v
            added.append(k)
    if added:
        print("OK: secret/agentforge/%s: added %s" % (p, ", ".join(added)))
    desired[p] = data
    if data == live:
        print("OK: secret/agentforge/%s present" % p)
        continue
    r = vault("kv", "put", "secret/agentforge/" + p, "-", stdin=json.dumps(data))
    if r.returncode != 0:
        failed = True
        print("ERR: writing secret/agentforge/%s failed: %s" % (p, r.stderr.strip()))
    elif source == "live":
        print("OK: secret/agentforge/%s updated" % p)
    elif source == "backup":
        print("OK: secret/agentforge/%s was missing — restored from backup" % p)
    else:
        print("WARN: secret/agentforge/%s was missing with no backup — created %s" %
              (p, "with fresh credentials" if p == "auth" else "placeholder"))

if not failed:
    tmp = backup_file + ".tmp"
    with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump(desired, f, indent=1, sort_keys=True)
    os.replace(tmp, backup_file)
    print("OK: secret/agentforge/* backed up to %s" % backup_file)
sys.exit(1 if failed else 0)
PY
  then
    AF_VAULT_OK=true
  fi
fi

# --- Keycloak: agentforge-gateway client, groups, user ------------------------
# Client secret comes from the Vault backup above so Keycloak, Vault and
# oauth2-proxy always agree. The user's password is only set when the user has
# to be (re)created — from $AF_USER_PASS_FILE, or generated and saved there.
AF_KC_OK=false
if ! $AF_VAULT_OK; then
  log_warn "Skipping Keycloak AgentForge setup — Vault state above is not healthy"
elif ! kubectl --context "$HUB_CTX" rollout status deployment/keycloak -n keycloak --timeout=300s > /dev/null 2>&1; then
  log_error "Keycloak not ready on Hub — cannot check AgentForge client/groups/users"
else
  kill_port_process "$AF_KC_PF_PORT"
  kubectl --context "$HUB_CTX" port-forward svc/keycloak -n keycloak "${AF_KC_PF_PORT}:80" \
    > /tmp/helmsman-keycloak-pf.log 2>&1 &
  AF_KC_PF_PID=$!
  for i in {1..15}; do nc -z localhost "$AF_KC_PF_PORT" 2>/dev/null && break; sleep 1; done

  log_info "Checking Keycloak client, groups and user..."
  if KC_URL="http://localhost:${AF_KC_PF_PORT}" KC_ADMIN_USER="$KEYCLOAK_ADMIN_USER" \
    KC_ADMIN_PASS="$KEYCLOAK_ADMIN_PASS" AF_VAULT_BACKUP="$AF_VAULT_BACKUP" \
    AF_KC_CLIENT="$AF_KC_CLIENT" AF_KC_GROUPS="$AF_KC_GROUPS" AF_KC_USER="$AF_KC_USER" \
    AF_KC_USER_EMAIL="$AF_KC_USER_EMAIL" AF_KC_USERS="$AF_KC_USERS" \
    AF_KC_USER_FIRST="$AF_KC_USER_FIRST" AF_KC_USER_LAST="$AF_KC_USER_LAST" \
    AF_USER_PASS_FILE="$AF_USER_PASS_FILE" AF_KC_USER_PASS="${AF_KC_USER_PASS:-}" \
    HELMSMAN_STATE_DIR="$HELMSMAN_STATE_DIR" \
    python3 -u - 2>&1 <<'PY' | af_log_lines
import json, os, secrets, sys, urllib.error, urllib.parse, urllib.request

E = os.environ
base = E["KC_URL"]
realm = base + "/admin/realms/helmsman"

def req(method, url, body=None, form=None, token=None):
    data, headers = None, {}
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
    elif body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    if token:
        headers["Authorization"] = "Bearer " + token
    r = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(r, timeout=20) as resp:
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace")

try:
    st, tok = req("POST", base + "/realms/master/protocol/openid-connect/token",
                  form={"grant_type": "password", "client_id": "admin-cli",
                        "username": E["KC_ADMIN_USER"], "password": E["KC_ADMIN_PASS"]})
    if st != 200:
        print("ERR: Keycloak admin login failed (%s)" % st); sys.exit(1)
    T = tok["access_token"]
    with open(E["AF_VAULT_BACKUP"]) as f:
        client_secret = json.load(f)["auth"]["keycloak_client_secret"]
    failed = False

    # Groups, by full path. A top-level group with a nested group's name (the
    # flat dev-team/platform-team from before 2026-10-31) is moved under its
    # parent, keeping its members.
    def ensure_group(path):
        st, g = req("GET", realm + "/group-by-path" + urllib.parse.quote(path), token=T)
        if st == 200:
            return g["id"]
        parent, name = path.rsplit("/", 1)
        if not parent:
            st, _ = req("POST", realm + "/groups", {"name": name}, token=T)
            what = "created"
        else:
            pid = ensure_group(parent)
            st, flat = req("GET", realm + "/group-by-path/" + urllib.parse.quote(name), token=T)
            body, what = ({"id": flat["id"], "name": name}, "moved from /" + name) if st == 200 \
                else ({"name": name}, "created")
            st, _ = req("POST", "%s/groups/%s/children" % (realm, pid), body, token=T)
        if st not in (201, 204):
            raise RuntimeError("group %s: %s failed (%s)" % (path, what, st))
        print("OK: Keycloak group %s was missing — %s" % (path, what))
        return req("GET", realm + "/group-by-path" + urllib.parse.quote(path), token=T)[1]["id"]

    groups = {}
    for g in E["AF_KC_GROUPS"].split():
        groups[g] = ensure_group(g)
        print("OK: Keycloak group %s present" % g)

    # Client + groups mapper + secret
    mapper = {"name": "groups", "protocol": "openid-connect",
              "protocolMapper": "oidc-group-membership-mapper", "consentRequired": False,
              "config": {"full.path": "true", "id.token.claim": "true",
                         "access.token.claim": "true", "claim.name": "groups",
                         "userinfo.token.claim": "true"}}

    def ensure_mappers(c, wanted):
        """Add missing mappers and re-align drifted config. Returns True on failure."""
        have = {m.get("protocolMapper"): m for m in c.get("protocolMappers", [])}
        bad = False
        for m in wanted:
            cur = have.get(m["protocolMapper"])
            if cur is None:
                st, _ = req("POST", "%s/clients/%s/protocol-mappers/models" % (realm, c["id"]), m, token=T)
                print("OK: %s %s mapper was missing — added" % (c["clientId"], m["name"]) if st == 201
                      else "ERR: %s %s mapper add failed (%s)" % (c["clientId"], m["name"], st))
                bad |= st != 201
            elif any(cur["config"].get(k) != v for k, v in m["config"].items()):
                cur["config"].update(m["config"])
                st, _ = req("PUT", "%s/clients/%s/protocol-mappers/models/%s" % (realm, c["id"], cur["id"]),
                            cur, token=T)
                print("OK: %s %s mapper config re-aligned" % (c["clientId"], m["name"]) if st == 204
                      else "ERR: %s %s mapper update failed (%s)" % (c["clientId"], m["name"], st))
                bad |= st != 204
        return bad

    cid = E["AF_KC_CLIENT"]
    found = req("GET", realm + "/clients?clientId=" + urllib.parse.quote(cid), token=T)[1]
    if not found:
        st, _ = req("POST", realm + "/clients", {
            "clientId": cid, "enabled": True, "protocol": "openid-connect",
            "publicClient": False, "secret": client_secret, "redirectUris": ["*"],
            "standardFlowEnabled": True, "implicitFlowEnabled": False,
            "directAccessGrantsEnabled": True, "serviceAccountsEnabled": False,
            "protocolMappers": [mapper]}, token=T)
        print(("OK: Keycloak client %s was missing — created with the Vault client secret" if st == 201
               else "ERR: Keycloak client %s create failed (" + str(st) + ")") % cid)
        failed |= st != 201
    else:
        c = found[0]
        print("OK: Keycloak client %s present" % cid)
        failed |= ensure_mappers(c, [mapper])
        print("OK: Keycloak client %s has groups mapper (full.path=true)" % cid)
        cur = req("GET", "%s/clients/%s/client-secret" % (realm, c["id"]), token=T)[1] or {}
        if cur.get("value") != client_secret:
            c["secret"] = client_secret
            st, _ = req("PUT", "%s/clients/%s" % (realm, c["id"]), c, token=T)
            print("OK: client secret re-aligned with Vault auth.keycloak_client_secret" if st == 204
                  else "ERR: client secret update failed (%s)" % st)
            failed |= st != 204
        else:
            print("OK: Keycloak client secret matches Vault")

    # agentforge-cli: public client for the CLI/SDK. Password grant gives a
    # token oauth2-proxy accepts as "Authorization: Bearer"
    # (--skip-jwt-bearer-tokens): groups claim + aud must include
    # agentforge-gateway (oauth2-proxy's client-id).
    aud_mapper = {"name": "audience-agentforge-gateway", "protocol": "openid-connect",
                  "protocolMapper": "oidc-audience-mapper", "consentRequired": False,
                  "config": {"included.client.audience": cid, "id.token.claim": "true",
                             "access.token.claim": "true"}}
    cli = req("GET", realm + "/clients?clientId=agentforge-cli", token=T)[1]
    if not cli:
        st, _ = req("POST", realm + "/clients", {
            "clientId": "agentforge-cli", "name": "AgentForge CLI / SDK", "enabled": True,
            "protocol": "openid-connect", "publicClient": True, "standardFlowEnabled": False,
            "implicitFlowEnabled": False, "directAccessGrantsEnabled": True,
            "serviceAccountsEnabled": False, "protocolMappers": [mapper, aud_mapper]}, token=T)
        print("OK: Keycloak client agentforge-cli was missing — created" if st == 201
              else "ERR: Keycloak client agentforge-cli create failed (%s)" % st)
        failed |= st != 201
    else:
        failed |= ensure_mappers(cli[0], [mapper, aud_mapper])
        print("OK: Keycloak client agentforge-cli present with groups + audience mappers")

    # Users + group membership
    for spec in E["AF_KC_USERS"].split():
        uname, _, want = spec.partition(":")
        main = uname == E["AF_KC_USER"]
        pf = E["AF_USER_PASS_FILE"] if main else "%s/keycloak-%s-password" % (E["HELMSMAN_STATE_DIR"], uname)
        users = req("GET", realm + "/users?exact=true&username=" + urllib.parse.quote(uname), token=T)[1]
        if users:
            uid = users[0]["id"]
            print("OK: Keycloak user %s present" % uname)
        else:
            pw = (E.get("AF_KC_USER_PASS") or "") if main else ""
            if not pw and os.path.exists(pf):
                pw = open(pf).read().strip()
            generated = not pw
            if generated:
                pw = secrets.token_urlsafe(12)
            # first/last name + verified email: Keycloak's user profile otherwise
            # marks the account "not fully set up" and refuses logins
            st, _ = req("POST", realm + "/users", {
                "username": uname, "email": E["AF_KC_USER_EMAIL"] if main else uname + "@helmsman.dev",
                "emailVerified": True, "enabled": True,
                "firstName": E["AF_KC_USER_FIRST"] if main else "AgentForge",
                "lastName": E["AF_KC_USER_LAST"] if main else uname,
                "credentials": [{"type": "password", "value": pw, "temporary": False}]}, token=T)
            if st != 201:
                print("ERR: Keycloak user %s create failed (%s)" % (uname, st)); sys.exit(1)
            if generated or not os.path.exists(pf):
                with open(os.open(pf, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
                    f.write(pw)
            print(("%s: Keycloak user %s was missing — created with a NEW password saved in %s" if generated else
                   "%s: Keycloak user %s was missing — recreated with the password from %s")
                  % ("WARN" if generated and main else "OK", uname, pf))
            uid = req("GET", realm + "/users?exact=true&username=" + urllib.parse.quote(uname), token=T)[1][0]["id"]
        member_of = {g["path"] for g in req("GET", "%s/users/%s/groups" % (realm, uid), token=T)[1]}
        for g in want.split(","):
            if g in member_of:
                continue
            st, _ = req("PUT", "%s/users/%s/groups/%s" % (realm, uid, groups[g]), token=T)
            print(("OK: %s added to %s" if st == 204 else "ERR: adding %s to %s failed (" + str(st) + ")") % (uname, g))
            failed |= st != 204
        print("OK: %s is in %s" % (uname, want))
        extra = member_of - set(want.split(","))
        if extra:
            print("WARN: %s is also in %s (not in AF_KC_USERS)" % (uname, ",".join(sorted(extra))))
    sys.exit(1 if failed else 0)
except Exception as e:
    print("ERR: Keycloak AgentForge setup failed: %s" % e)
    sys.exit(1)
PY
  then
    AF_KC_OK=true
  fi
  kill "$AF_KC_PF_PID" 2>/dev/null || true
fi

# --- oauth2-proxy: wait for Argo CD's first sync (fresh builds) ---------------
# On a fresh pair this stage can run before Argo CD has created the oauth2-proxy
# ExternalSecret and Deployment (its first sync is retried while the Keycloak
# client is being created above). Without them the block below records no
# config fingerprint and sanity warns. Wait a bounded time for both (WO-1.6).
oauth2_proxy_objects_present() {
  kubectl --context "$SPOKE_CTX" get externalsecret agentforge-oauth2-proxy-secret -n gateway-infra >/dev/null 2>&1 &&
    kubectl --context "$SPOKE_CTX" get deployment agentforge-oauth2-proxy -n gateway-infra >/dev/null 2>&1
}
if ! oauth2_proxy_objects_present; then
  log_info "Waiting up to ${OAUTH2_PROXY_WAIT_SECONDS}s for Argo CD's first sync of platform-agentforge-oauth2proxy (ExternalSecret + Deployment in gateway-infra)..."
  OAUTH_WAIT_START=$(date +%s)
  until oauth2_proxy_objects_present; do
    if [ $(( $(date +%s) - OAUTH_WAIT_START )) -ge "$OAUTH2_PROXY_WAIT_SECONDS" ]; then
      OAUTH_APP_STATE=$(kubectl --context "$HUB_CTX" get application platform-agentforge-oauth2proxy -n argocd \
        -o jsonpath='{.status.sync.status}/{.status.health.status} op={.status.operationState.phase}' 2>/dev/null || echo "not found")
      log_warn "platform-agentforge-oauth2proxy has not created its ExternalSecret and Deployment after ${OAUTH2_PROXY_WAIT_SECONDS}s (Application: ${OAUTH_APP_STATE}); the oauth2-proxy checks below will warn — re-run dev-up once the Application is Synced, or raise OAUTH2_PROXY_WAIT_SECONDS"
      break
    fi
    sleep 5
  done
  oauth2_proxy_objects_present && log_ok "platform-agentforge-oauth2proxy synced: ExternalSecret and Deployment present after $(( $(date +%s) - OAUTH_WAIT_START ))s"
fi

# --- oauth2-proxy: credentials + issuer must match the above ------------------
# ExternalSecret refreshes hourly; force it now so a restored/realigned Vault
# value lands immediately. oauth2-proxy only reads its env at start-up, so
# restart it whenever the Keycloak URL or credentials it was started with
# change (tracked in a Deployment annotation Argo CD doesn't manage).
if kubectl --context "$SPOKE_CTX" get externalsecret agentforge-oauth2-proxy-secret -n gateway-infra >/dev/null 2>&1; then
  kubectl --context "$SPOKE_CTX" annotate externalsecret agentforge-oauth2-proxy-secret -n gateway-infra \
    force-sync="$(date +%s)" --overwrite > /dev/null 2>&1 || true
  EXPECTED_CS=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["auth"]["keycloak_client_secret"])' \
    "$AF_VAULT_BACKUP" 2>/dev/null || echo "")
  for i in {1..20}; do
    LIVE_CS=$(kubectl --context "$SPOKE_CTX" get secret agentforge-oauth2-proxy-secret -n gateway-infra \
      -o jsonpath='{.data.client-secret}' 2>/dev/null | base64 -d 2>/dev/null || echo "")
    [ -n "$EXPECTED_CS" ] && [ "$LIVE_CS" = "$EXPECTED_CS" ] && break
    sleep 3
  done
  if [ -n "$EXPECTED_CS" ] && [ "$LIVE_CS" = "$EXPECTED_CS" ]; then
    log_ok "ExternalSecret agentforge-oauth2-proxy-secret synced from Vault"
  else
    log_warn "agentforge-oauth2-proxy-secret does not match Vault yet — check: kubectl --context $SPOKE_CTX -n gateway-infra describe externalsecret agentforge-oauth2-proxy-secret"
  fi
else
  log_warn "ExternalSecret agentforge-oauth2-proxy-secret not found in gateway-infra (platform-agentforge-oauth2proxy not synced?)"
fi

if kubectl --context "$SPOKE_CTX" get deployment agentforge-oauth2-proxy -n gateway-infra >/dev/null 2>&1; then
  OAUTH_FP=$( {
      kubectl --context "$SPOKE_CTX" get secret helmsman-platform-config -n gateway-infra -o jsonpath='{.data.keycloak-url}' 2>/dev/null
      kubectl --context "$SPOKE_CTX" get secret agentforge-oauth2-proxy-secret -n gateway-infra -o jsonpath='{.data}' 2>/dev/null
    } | sha256sum | cut -c1-16)
  RUNNING_FP=$(kubectl --context "$SPOKE_CTX" get deployment agentforge-oauth2-proxy -n gateway-infra \
    -o jsonpath='{.metadata.annotations.helmsman\.dev/config-fingerprint}' 2>/dev/null || echo "")
  OAUTH_AVAILABLE=$(kubectl --context "$SPOKE_CTX" get deployment agentforge-oauth2-proxy -n gateway-infra \
    -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || echo "")
  if [ "$OAUTH_FP" != "$RUNNING_FP" ] || [ "$OAUTH_AVAILABLE" != "True" ]; then
    log_info "oauth2-proxy config changed or not available — restarting"
    kubectl --context "$SPOKE_CTX" rollout restart deployment/agentforge-oauth2-proxy -n gateway-infra > /dev/null 2>&1 || true
    if kubectl --context "$SPOKE_CTX" rollout status deployment/agentforge-oauth2-proxy -n gateway-infra \
        --timeout=120s > /dev/null 2>&1; then
      kubectl --context "$SPOKE_CTX" annotate deployment agentforge-oauth2-proxy -n gateway-infra \
        helmsman.dev/config-fingerprint="$OAUTH_FP" --overwrite > /dev/null 2>&1 || true
      log_ok "oauth2-proxy restarted with current Keycloak URL and credentials"
    else
      log_error "oauth2-proxy did not become ready — check: kubectl --context $SPOKE_CTX -n gateway-infra logs deploy/agentforge-oauth2-proxy"
    fi
  else
    log_ok "oauth2-proxy running with current Keycloak URL and credentials"
  fi
else
  log_warn "Deployment agentforge-oauth2-proxy not found in gateway-infra"
fi

# --- Kyverno: verify-agentforge-signatures on Spoke ----------------------------
AF_POLICY_READY=$(kubectl --context "$SPOKE_CTX" get clusterpolicy verify-agentforge-signatures \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
if [ "$AF_POLICY_READY" != "True" ]; then
  log_info "verify-agentforge-signatures not Ready on Spoke — hard-refreshing platform-kyverno-policies"
  kubectl --context "$HUB_CTX" annotate application platform-kyverno-policies -n argocd \
    argocd.argoproj.io/refresh=hard --overwrite > /dev/null 2>&1 || true
  for i in {1..20}; do
    AF_POLICY_READY=$(kubectl --context "$SPOKE_CTX" get clusterpolicy verify-agentforge-signatures \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
    [ "$AF_POLICY_READY" = "True" ] && break
    sleep 3
  done
fi
[ "$AF_POLICY_READY" = "True" ] && log_ok "Kyverno policy verify-agentforge-signatures Ready on Spoke" || \
  log_warn "Kyverno policy verify-agentforge-signatures still not Ready on Spoke"

# --- Envoy Gateway: GatewayClass accepted, helmsman-gateway programmed ---------
gw_programmed() {
  kubectl --context "$SPOKE_CTX" get gateway helmsman-gateway -n gateway-infra \
    -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null || echo ""
}
if [ "$(gw_programmed)" != "True" ]; then
  log_info "helmsman-gateway not Programmed — refreshing Envoy Gateway apps and restarting the controller"
  for app in platform-envoy-gateway platform-envoy-gateway-infra; do
    kubectl --context "$HUB_CTX" annotate application "$app" -n argocd \
      argocd.argoproj.io/refresh=hard --overwrite > /dev/null 2>&1 || true
  done
  kubectl --context "$SPOKE_CTX" rollout restart deployment/envoy-gateway -n envoy-gateway-system > /dev/null 2>&1 || true
  kubectl --context "$SPOKE_CTX" rollout status deployment/envoy-gateway -n envoy-gateway-system \
    --timeout=120s > /dev/null 2>&1 || true
  for i in {1..20}; do [ "$(gw_programmed)" = "True" ] && break; sleep 3; done
fi
if [ "$(gw_programmed)" = "True" ]; then
  log_ok "helmsman-gateway Programmed ($(kubectl --context "$SPOKE_CTX" get gateway helmsman-gateway -n gateway-infra -o jsonpath='{.status.addresses[0].value}' 2>/dev/null))"
else
  log_error "helmsman-gateway still not Programmed — check: kubectl --context $SPOKE_CTX -n gateway-infra describe gateway helmsman-gateway"
fi

# --- End to end: gateway → oauth2-proxy → Keycloak ----------------------------
# /ping is answered by oauth2-proxy itself; /oauth2/start must redirect to the
# current Keycloak, which proves the issuer oauth2-proxy discovered is fresh.
AF_E2E_OK=false
AF_GW_SVC=$(kubectl --context "$SPOKE_CTX" get svc -n envoy-gateway-system \
  -l gateway.envoyproxy.io/owning-gateway-name=helmsman-gateway,gateway.envoyproxy.io/owning-gateway-namespace=gateway-infra \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
if [ -n "$AF_GW_SVC" ]; then
  AF_GW_URL="http://${AF_GW_SVC}.envoy-gateway-system.svc.cluster.local"
  for attempt in 1 2 3; do   # a throwaway probe pod can fail on its own; don't report that as an outage
    kubectl --context "$SPOKE_CTX" -n default delete pod agentforge-e2e-check --ignore-not-found > /dev/null 2>&1 || true
    AF_E2E=$(kubectl --context "$SPOKE_CTX" -n default run --quiet --rm -i --restart=Never agentforge-e2e-check \
      --image=curlimages/curl:latest -- sh -c "
        curl -s -o /dev/null -w 'ping=%{http_code}\n' --max-time 5 -H 'Host: agentforge.helmsman.local' '${AF_GW_URL}/ping'
        curl -s -o /dev/null -w 'start=%{http_code} %{redirect_url}\n' --max-time 5 -H 'Host: agentforge.helmsman.local' '${AF_GW_URL}/oauth2/start'
      " 2>/dev/null || echo "")
    echo "$AF_E2E" | grep -q '^ping=200' && echo "$AF_E2E" | grep -q "^start=302 http://${HUB_IP}:30081/" && break
    sleep 5
  done
  if echo "$AF_E2E" | grep -q '^ping=200'; then
    log_ok "Gateway routes agentforge.helmsman.local → oauth2-proxy (/ping 200)"
  else
    log_error "Gateway → oauth2-proxy /ping failed (${AF_E2E:-no response})"
  fi
  if echo "$AF_E2E" | grep -q "^start=302 http://${HUB_IP}:30081/realms/helmsman/"; then
    echo "$AF_E2E" | grep -q '^ping=200' && AF_E2E_OK=true
    log_ok "oauth2-proxy redirects to Keycloak at http://${HUB_IP}:30081/realms/helmsman"
  else
    log_error "oauth2-proxy login redirect is not the current Keycloak ($(echo "$AF_E2E" | grep '^start=' || echo 'no response'))"
  fi
else
  log_error "No Envoy proxy Service found for helmsman-gateway"
fi

# --- AgentForge workloads (apps/agentforge chart) ------------------------------
kubectl --context "$SPOKE_CTX" -n agentforge annotate externalsecret agentforge-secrets \
  force-sync="$(date +%s)" --overwrite > /dev/null 2>&1 || true
AF_ES_READY=""
for i in {1..10}; do
  AF_ES_READY=$(kubectl --context "$SPOKE_CTX" -n agentforge get externalsecret agentforge-secrets \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
  [ "$AF_ES_READY" = "True" ] && break
  sleep 3
done
[ "$AF_ES_READY" = "True" ] && log_ok "ExternalSecret agentforge/agentforge-secrets synced from Vault" || \
  log_warn "ExternalSecret agentforge/agentforge-secrets not Ready (${AF_ES_READY:-not found})"
for W in statefulset/agentforge-postgres statefulset/agentforge-redis deployment/agentforge-flower \
         deployment/agentforge-gateway deployment/agentforge-worker; do
  WANT=$(kubectl --context "$SPOKE_CTX" -n agentforge get "$W" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "")
  HAVE=$(kubectl --context "$SPOKE_CTX" -n agentforge get "$W" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "")
  if [ -z "$WANT" ]; then
    # Kyverno rejects the Deployment itself when the image can't be verified
    REASON=$(kubectl --context "$HUB_CTX" -n argocd get application agentforge \
      -o jsonpath='{.status.operationState.syncResult.resources[?(@.name=="'"${W#*/}"'")].message}' 2>/dev/null \
      | grep -o "failed to verify image[^']*" | head -1 | cut -c1-160 || true)  # no match is normal; must not end the run under pipefail
    log_warn "AgentForge ${W#*/} not deployed${REASON:+ — Kyverno: $REASON}"
  elif [ "${HAVE:-0}" -ge "$WANT" ] 2>/dev/null; then
    log_ok "AgentForge ${W#*/} ready (${HAVE}/${WANT})"
  else
    log_warn "AgentForge ${W#*/} not ready (${HAVE:-0}/${WANT})"
  fi
done

# =============================================================================
# Stage 11: Health Verification
# =============================================================================
log_step "Stage 11: Health Verification & Sanity Checks"

SANITY_PASS=true

log_info "Waiting up to 60s for spoke workloads..."
if kubectl --context "$SPOKE_CTX" rollout status statefulset/sample-app \
    -n sample-app --timeout=60s > /dev/null 2>&1; then
  log_ok "sample-app StatefulSet rollout complete"
else
  log_warn "sample-app still reconciling"
  SANITY_PASS=false
fi

if $AF_VAULT_OK && $AF_KC_OK && $AF_E2E_OK; then
  log_ok "AgentForge platform state healthy (Vault, Keycloak, gateway → oauth2-proxy → Keycloak)"
else
  log_warn "AgentForge platform state has problems — see Stage 10.5 above"
  SANITY_PASS=false
fi

OPERATOR_PODS=$(kubectl --context "$SPOKE_CTX" get pods -n "$OPERATOR_NS" \
  -l app.kubernetes.io/name=helmsman-operator --no-headers 2>/dev/null | grep -c "Running" || true)
if [ "${OPERATOR_PODS:-0}" -gt 0 ] 2>/dev/null; then
  log_ok "Helmsman operator: $OPERATOR_PODS pod(s) Running in $OPERATOR_NS"
else
  log_error "Helmsman operator: NOT running in $OPERATOR_NS"
  SANITY_PASS=false
fi

if kubectl --context "$SPOKE_CTX" get clustersecretstore vault-backend >/dev/null 2>&1; then
  log_ok "ClusterSecretStore vault-backend present on Spoke"
else
  log_error "ClusterSecretStore vault-backend missing on Spoke"
  SANITY_PASS=false
fi

echo ""
log_info "Cluster status:"
argocd cluster list --server "localhost:${ARGOCD_PF_PORT}" --insecure 2>/dev/null || true

echo ""
log_info "Application status:"
argocd app list --server "localhost:${ARGOCD_PF_PORT}" --insecure 2>/dev/null || true

echo ""
log_info "Spoke workloads:"
kubectl --context "$SPOKE_CTX" get pods,externalsecret \
  -n sample-app 2>/dev/null || true

echo ""
log_info "Observability: Loki, Grafana, and log shipping..."

LOKI_READY=$(kubectl --context "$HUB_CTX" get pod platform-loki-0 -n monitoring \
  -o jsonpath='{.status.containerStatuses[?(@.name=="loki")].ready}' 2>/dev/null || echo "")
if [ "$LOKI_READY" = "true" ]; then
  log_ok "Loki is Ready"
else
  log_warn "Loki is not Ready (got: ${LOKI_READY:-<not found>})"
  SANITY_PASS=false
fi

GRAFANA_READY=$(kubectl --context "$HUB_CTX" get pods -n monitoring \
  -l app.kubernetes.io/name=grafana \
  -o jsonpath='{.items[0].status.containerStatuses[?(@.name=="grafana")].ready}' 2>/dev/null || echo "")
if [ "$GRAFANA_READY" = "true" ]; then
  log_ok "Grafana is Ready"
else
  log_warn "Grafana is not Ready (got: ${GRAFANA_READY:-<not found>})"
  SANITY_PASS=false
fi

# The only check that proves Promtail is shipping right now, not just that
# everything is configured correctly — query Loki for recent sample-app logs.
kubectl --context "$HUB_CTX" -n monitoring delete pod loki-shipping-check --ignore-not-found > /dev/null 2>&1 || true
NOW_NS=$(date +%s%N)
FROM_NS=$((NOW_NS - 5*60*1000000000))
SHIPPING_QUERY_URL="http://platform-loki.monitoring.svc.cluster.local:3100/loki/api/v1/query_range?query=%7Bnamespace%3D%22sample-app%22%7D&start=${FROM_NS}&end=${NOW_NS}&limit=1"
SHIPPING_RESULT=$(kubectl --context "$HUB_CTX" -n monitoring run --quiet --rm -i --restart=Never loki-shipping-check \
  --image=curlimages/curl:latest -- sh -c "curl -fsS --max-time 5 '${SHIPPING_QUERY_URL}'" 2>/dev/null || echo "")
if echo "$SHIPPING_RESULT" | grep -q '"resultType":"streams"' && echo "$SHIPPING_RESULT" | grep -q '"values":\[\['; then
  log_ok "Loki has sample-app log entries from the last 5 minutes — Promtail is shipping live"
else
  log_warn "No recent sample-app log entries in Loki — check platform-spoke-promtail (hostNetwork, clients.url) with ./scripts/helmsman-sanity.sh"
  SANITY_PASS=false
fi

if $SANITY_PASS; then
  mkdir -p "$HELMSMAN_STATE_DIR" && date +%s > "$LAST_RUN_FILE"
  echo -e "\n${BOLD}${GREEN}========================================${NC}"
  echo -e "${BOLD}${GREEN}  BOOTSTRAP COMPLETED SUCCESSFULLY      ${NC}"
  echo -e "${BOLD}${GREEN}========================================${NC}"
else
  echo -e "\n${BOLD}${YELLOW}========================================${NC}"
  echo -e "${BOLD}${YELLOW}  SANITY CHECK COMPLETED WITH WARNINGS  ${NC}"
  echo -e "${BOLD}${YELLOW}========================================${NC}"
fi

log_info "Argo CD login: ${ARGOCD_USER} / password in ${ARGOCD_PASS_FILE}"
log_info "The script's port-forward on :${ARGOCD_PF_PORT} closes on exit; re-open with:"
log_info "  kubectl --context $HUB_CTX port-forward svc/argocd-server -n argocd ${ARGOCD_PF_PORT}:80"
