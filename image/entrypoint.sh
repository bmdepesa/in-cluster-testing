#!/usr/bin/env bash
# Runs the selected Rancher backend e2e tests against RANCHER_URL / CLUSTER_NAME from inside a cluster.
#
# Required env:  RANCHER_URL, CLUSTER_NAME
# Token:         TOKEN_MODE=mint   (default) create a short-lived admin token through the Kubernetes API of the
#                                  Rancher local cluster, then delete it on exit. Needs the Job's ServiceAccount
#                                  RBAC from the chart and the Job to run in the local (management) cluster.
#                TOKEN_MODE=secret use RANCHER_TOKEN ("token-xxxxx:yyyy") that the chart mounts from a Secret.
# Optional env:  TEST_TIERS (comma list of isolated,settings,disruptive; default isolated)
#                TEST_FILTER (extended regex matched against "package test_func"), RANCHER_MINOR (e.g. 2.14),
#                TEST_TIMEOUT (go test timeout per package; default 45m), TOKEN_TTL_SECONDS (default 14400),
#                ADMIN_USER_ID, INSECURE (default true), DRY_RUN=true (select and print, run nothing),
#                RESULTS_DIR (default /results), MANIFEST (default /opt/runner/manifest.tsv)
set -euo pipefail

: "${RANCHER_URL:?RANCHER_URL is required}"
: "${CLUSTER_NAME:?CLUSTER_NAME is required}"
TOKEN_MODE="${TOKEN_MODE:-mint}"
TEST_TIERS="${TEST_TIERS:-isolated}"
TEST_FILTER="${TEST_FILTER:-}"
TEST_TIMEOUT="${TEST_TIMEOUT:-45m}"
TOKEN_TTL_SECONDS="${TOKEN_TTL_SECONDS:-14400}"
INSECURE="${INSECURE:-true}"
DRY_RUN="${DRY_RUN:-false}"
RESULTS_DIR="${RESULTS_DIR:-/results}"
MANIFEST="${MANIFEST:-/opt/runner/manifest.tsv}"
TOKEN_NAME=""

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }

cleanup() {
  if [[ -n "$TOKEN_NAME" ]]; then
    log "revoking minted token $TOKEN_NAME"
    kubectl delete tokens.management.cattle.io "$TOKEN_NAME" --ignore-not-found >/dev/null 2>&1 || log "WARNING: could not delete $TOKEN_NAME; it expires after ${TOKEN_TTL_SECONDS}s"
  fi
}
trap cleanup EXIT

HOST="${RANCHER_URL#http://}"; HOST="${HOST#https://}"; HOST="${HOST%%/*}"
CURL=(curl -fsS --max-time 30); [[ "$INSECURE" == "true" ]] && CURL+=(-k)

# --- Rancher version -> build tag ----------------------------------------------------------------------
if [[ -z "${RANCHER_MINOR:-}" ]]; then
  ver="$("${CURL[@]}" "https://${HOST}/rancherversion" | jq -r '.Version')"
  RANCHER_MINOR="$(sed -nE 's/^v?(2\.[0-9]+)\..*/\1/p' <<<"$ver")"
  [[ -n "$RANCHER_MINOR" ]] || { log "cannot derive a minor version from '$ver'; set RANCHER_MINOR (for example 2.14)"; exit 2; }
  log "Rancher version $ver -> build tag $RANCHER_MINOR"
fi

# --- token ----------------------------------------------------------------------------------------------
mint_token() {
  local uid="${ADMIN_USER_ID:-}" key ttl_ms=$((TOKEN_TTL_SECONDS * 1000))
  if [[ -z "$uid" ]]; then
    uid="$(kubectl get users.management.cattle.io -o json 2>/dev/null | jq -r '[.items[] | select(.username == "admin")][0].metadata.name // empty')" || true
  fi
  [[ -n "$uid" ]] || { log "could not find the Rancher 'admin' user. TOKEN_MODE=mint works only in the Rancher local cluster, with the chart's ClusterRole. Otherwise set ADMIN_USER_ID, or use TOKEN_MODE=secret."; exit 3; }
  key="$(head -c 27 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  TOKEN_NAME="$(jq -n --arg uid "$uid" --arg key "$key" --argjson ttl "$ttl_ms" '{
      apiVersion: "management.cattle.io/v3", kind: "Token",
      metadata: {generateName: "token-", labels: {"authn.management.cattle.io/token-userId": $uid, "authn.management.cattle.io/kind": "in-cluster-testing"}},
      token: $key, userId: $uid, authProvider: "local", ttl: $ttl, isDerived: true,
      description: "in-cluster-testing (deleted when the Job ends)",
      userPrincipal: {metadata: {name: ("local://" + $uid)}, loginName: "admin", provider: "local", principalType: "user", me: true}}' |
    kubectl create -f - -o jsonpath='{.metadata.name}')"
  RANCHER_TOKEN="${TOKEN_NAME}:${key}"
  log "minted token $TOKEN_NAME for user $uid (ttl ${TOKEN_TTL_SECONDS}s)"
}

if [[ "$DRY_RUN" != "true" ]]; then
  case "$TOKEN_MODE" in
    mint) mint_token ;;
    secret) : "${RANCHER_TOKEN:?TOKEN_MODE=secret needs RANCHER_TOKEN}" ;;
    *) log "unknown TOKEN_MODE '$TOKEN_MODE'"; exit 2 ;;
  esac

  CFG="$(mktemp)"; chmod 600 "$CFG"
  cat >"$CFG" <<YAML
rancher:
  host: "${HOST}"
  adminToken: "${RANCHER_TOKEN}"
  clusterName: "${CLUSTER_NAME}"
  insecure: ${INSECURE}
  cleanup: true
YAML
  export CATTLE_TEST_CONFIG="$CFG"

  # --- pre-flight: token accepted, cluster exists --------------------------------------------------------
  found="$("${CURL[@]}" -H "Authorization: Bearer ${RANCHER_TOKEN}" "https://${HOST}/v3/clusters?name=${CLUSTER_NAME}" | jq -r '.data | length')" || {
    log "pre-flight failed: Rancher did not accept the token (or ${HOST} is unreachable)"; exit 4; }
  [[ "$found" == "1" ]] || { log "pre-flight failed: ${found} clusters named '${CLUSTER_NAME}'"; exit 4; }
  log "pre-flight ok: ${HOST}, cluster ${CLUSTER_NAME}"
fi

# --- selection -----------------------------------------------------------------------------------------
declare -A BY_PKG=()
selected=0; skipped_version=0
while IFS=$'\t' read -r pkg fn tier profile versions; do
  [[ -z "$pkg" || "$pkg" == \#* ]] && continue
  [[ ",${TEST_TIERS}," == *",${tier},"* ]] || continue
  if [[ -n "$TEST_FILTER" ]] && ! grep -Eq -- "$TEST_FILTER" <<<"$pkg $fn"; then continue; fi
  if [[ ",${versions}," != *",${RANCHER_MINOR},"* ]]; then
    skipped_version=$((skipped_version + 1)); log "skip $pkg $fn (build tags exclude Rancher ${RANCHER_MINOR})"; continue
  fi
  BY_PKG["$pkg"]+="${BY_PKG[$pkg]:+|}${fn}"
  selected=$((selected + 1))
done <"$MANIFEST"
log "selected ${selected} suites in ${#BY_PKG[@]} packages (tiers: ${TEST_TIERS}; skipped for version: ${skipped_version})"
if [[ "$DRY_RUN" == "true" ]]; then
  for pkg in $(printf '%s\n' "${!BY_PKG[@]}" | sort); do echo "${pkg}: ${BY_PKG[$pkg]//|/ }"; done
  exit 0
fi
[[ "$selected" -gt 0 ]] || { log "nothing selected"; exit 5; }

# --- run -----------------------------------------------------------------------------------------------
mkdir -p "$RESULTS_DIR"
cd /src/tests
failed=()
for pkg in $(printf '%s\n' "${!BY_PKG[@]}" | sort); do
  name="${pkg//\//_}"
  log "=== ${pkg}: ${BY_PKG[$pkg]//|/ }"
  gotestsum --format testname --junitfile "${RESULTS_DIR}/${name}.xml" --jsonfile "${RESULTS_DIR}/${name}.json" -- \
    -tags="validation,${RANCHER_MINOR}" -vet=off -count=1 -p 1 -timeout "$TEST_TIMEOUT" -run "^(${BY_PKG[$pkg]})\$" "./${pkg}" \
    || failed+=("$pkg")
done

log "done: ${#BY_PKG[@]} packages, ${#failed[@]} failed. Results in ${RESULTS_DIR}"
((${#failed[@]} == 0)) || { printf 'FAILED: %s\n' "${failed[@]}" >&2; exit 1; }
