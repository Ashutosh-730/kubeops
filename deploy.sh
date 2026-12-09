#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

ENV="${ENV:-dev}"
ENV_FILE="envs/${ENV}.yaml"
NAMESPACE="${NAMESPACE:-platform}"
RELEASE_NAME="${RELEASE_NAME:-platform}"
INGRESS_PORT="${INGRESS_PORT:-}"
EXPOSE_SERVICE="${EXPOSE_SERVICE:-true}"
RUN_TUNNEL="${RUN_TUNNEL:-false}"
MINIKUBE_CPUS="${MINIKUBE_CPUS:-max}"
MINIKUBE_MEMORY="${MINIKUBE_MEMORY:-max}"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "error: environment file '${ENV_FILE}' not found (valid ENVs: dev, int, prod)" >&2
  exit 1
fi

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "error: required command '$1' not found in PATH" >&2
    exit 1
  fi
}

require_cmd kubectl
require_cmd helm

if [[ "$ENV" == "dev" ]] && command -v minikube >/dev/null 2>&1; then
  echo "==> Checking Minikube cluster..."
  if [[ "$(minikube status --format='{{.Host}}' 2>/dev/null || true)" != "Running" ]]; then
    echo "==> Starting Minikube (cpus=${MINIKUBE_CPUS}, memory=${MINIKUBE_MEMORY}MB)..."
    minikube start --cpus="$MINIKUBE_CPUS" --memory="$MINIKUBE_MEMORY"
  fi
  if command -v docker >/dev/null 2>&1 && docker image inspect quay.io/oauth2-proxy/oauth2-proxy:v7.8.1 >/dev/null 2>&1; then
    echo "==> Loading oauth2-proxy image into Minikube..."
    minikube image load quay.io/oauth2-proxy/oauth2-proxy:v7.8.1 >/dev/null 2>&1 || true
  fi
fi

if [[ ! -f charts/platform/Chart.lock ]] || [[ charts/platform/Chart.yaml -nt charts/platform/Chart.lock ]] || [[ ! -f charts/platform/charts/argo-cd-10.20.4.tgz ]]; then
  echo "==> Updating Helm chart dependencies..."
  helm dependency update ./charts/platform
fi

# Configure CoreDNS so in-cluster pods (ArgoCD + oauth2-proxy) resolve keycloak.localtest.me
# to the internal Keycloak service instead of 127.0.0.1.
reconcile_coredns() {
  local target_svc="${RELEASE_NAME}-auth-internal.${NAMESPACE}.svc.cluster.local"
  local rewrite_line="rewrite name exact keycloak.localtest.me ${target_svc}"
  local current
  current="$(kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' 2>/dev/null || true)"
  if [[ -z "$current" ]]; then
    return 0
  fi
  local desired
  desired="$(python3 - "$current" "$rewrite_line" <<'PY'
import sys
corefile, rewrite = sys.argv[1], sys.argv[2]
lines = [l for l in corefile.splitlines() if "auth-internal." not in l]
out = []
inserted = False
for l in lines:
    out.append(l)
    if not inserted and l.strip() == "ready":
        indent = l[:len(l) - len(l.lstrip())]
        out.append(f"{indent}{rewrite}")
        inserted = True
if not inserted:
    out.insert(1, f"    {rewrite}")
print("\n".join(out) + "\n")
PY
)"
  if [[ "$desired" != "$current" ]]; then
    echo "==> Updating CoreDNS rewrite for keycloak.localtest.me -> ${target_svc}..."
    kubectl -n kube-system create configmap coredns --from-literal=Corefile="$desired" --dry-run=client -o yaml | kubectl replace -f - >/dev/null
    kubectl -n kube-system rollout restart deploy/coredns >/dev/null
    kubectl -n kube-system rollout status deploy/coredns --timeout=60s >/dev/null
  fi
}

if [[ "$ENV" == "dev" ]]; then
  reconcile_coredns
fi

EFFECTIVE_PORT="${INGRESS_PORT:-8000}"
PORT_SUFFIX=""
if [[ "$EFFECTIVE_PORT" != "80" && "$EFFECTIVE_PORT" != "443" ]]; then
  PORT_SUFFIX=":${EFFECTIVE_PORT}"
fi

HELM_ARGS=(-f "$ENV_FILE")
TMP_VALUES=""
if [[ -n "$INGRESS_PORT" ]]; then
  TMP_VALUES="$(mktemp)"
  trap 'rm -f "$TMP_VALUES"' EXIT
  cat >"$TMP_VALUES" <<EOF
ingressPort: ${INGRESS_PORT}
argocd:
  configs:
    cm:
      url: http://argocd.localtest.me${PORT_SUFFIX}
      oidc.config: |
        name: Keycloak
        issuer: http://keycloak.localtest.me${PORT_SUFFIX}/realms/platform
        clientID: argocd
        clientSecret: \$oidc.keycloak.clientSecret
        requestedScopes:
          - openid
          - profile
          - email
        logoutURL: http://keycloak.localtest.me${PORT_SUFFIX}/realms/platform/protocol/openid-connect/logout?id_token_hint={{token}}&post_logout_redirect_uri={{logoutRedirectURL}}
EOF
  HELM_ARGS+=(-f "$TMP_VALUES")
fi

if ! kubectl get crd applications.argoproj.io >/dev/null 2>&1; then
  echo "==> Installing ArgoCD CRDs..."
  helm template "$RELEASE_NAME" ./charts/platform --namespace "$NAMESPACE" "${HELM_ARGS[@]}" \
    -s charts/argocd/templates/crds/crd-application.yaml \
    -s charts/argocd/templates/crds/crd-applicationset.yaml \
    -s charts/argocd/templates/crds/crd-appproject.yaml \
    | kubectl apply --server-side -f - >/dev/null
  kubectl label crd applications.argoproj.io applicationsets.argoproj.io appprojects.argoproj.io \
    app.kubernetes.io/managed-by=Helm --overwrite >/dev/null
  kubectl annotate crd applications.argoproj.io applicationsets.argoproj.io appprojects.argoproj.io \
    "meta.helm.sh/release-name=${RELEASE_NAME}" \
    "meta.helm.sh/release-namespace=${NAMESPACE}" --overwrite >/dev/null
fi

echo "==> Deploying ${RELEASE_NAME} (env=${ENV}) into namespace ${NAMESPACE}..."
helm upgrade --install "$RELEASE_NAME" ./charts/platform \
  --namespace "$NAMESPACE" \
  --create-namespace \
  "${HELM_ARGS[@]}"

echo "==> Waiting for ArgoCD control plane..."
kubectl -n "$NAMESPACE" rollout status "deploy/${RELEASE_NAME}-argocd-server" --timeout=300s
kubectl -n "$NAMESPACE" rollout status "statefulset/${RELEASE_NAME}-argocd-application-controller" --timeout=300s
kubectl -n "$NAMESPACE" rollout status "deploy/${RELEASE_NAME}-argocd-repo-server" --timeout=180s

wait_for_resource() {
  local kind="$1"
  local name="$2"
  for _ in $(seq 1 90); do
    if kubectl -n "$NAMESPACE" get "$kind" "$name" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  echo "error: timed out waiting for ArgoCD to create ${kind}/${name}" >&2
  return 1
}

echo "==> Triggering ArgoCD sync for platform Applications..."
kubectl -n "$NAMESPACE" annotate application.argoproj.io -l app.kubernetes.io/part-of=platform-sso argocd.argoproj.io/refresh=hard --overwrite >/dev/null 2>&1 || true

echo "==> Waiting for ArgoCD-managed Applications (Keycloak, Traefik, Prometheus)..."
wait_for_resource statefulset "${RELEASE_NAME}-keycloakx"
kubectl -n "$NAMESPACE" rollout status "statefulset/${RELEASE_NAME}-keycloakx" --timeout=600s
kubectl -n "$NAMESPACE" rollout status "deploy/${RELEASE_NAME}-oauth2-proxy" --timeout=300s
wait_for_resource deployment "${RELEASE_NAME}-traefik"
kubectl -n "$NAMESPACE" rollout status "deploy/${RELEASE_NAME}-traefik" --timeout=180s
wait_for_resource deployment "${RELEASE_NAME}-prometheus-server"
kubectl -n "$NAMESPACE" rollout status "deploy/${RELEASE_NAME}-prometheus-server" --timeout=600s
wait_for_resource statefulset "${RELEASE_NAME}-loki"
kubectl -n "$NAMESPACE" rollout status "statefulset/${RELEASE_NAME}-loki" --timeout=300s
wait_for_resource daemonset "${RELEASE_NAME}-alloy"
kubectl -n "$NAMESPACE" rollout status "daemonset/${RELEASE_NAME}-alloy" --timeout=180s
wait_for_resource deployment "${RELEASE_NAME}-grafana"
kubectl -n "$NAMESPACE" rollout status "deploy/${RELEASE_NAME}-grafana" --timeout=300s

ARGOCD_PASS="$(kubectl -n "$NAMESPACE" get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true)"

cat <<EOF

Platform deployed in namespace '${NAMESPACE}'!

All apps behind Traefik (http://*.localtest.me${PORT_SUFFIX}):
  - ArgoCD UI (Keycloak SSO):      http://argocd.localtest.me${PORT_SUFFIX}        (SSO: admin / admin, local: admin / ${ARGOCD_PASS:-see secret})
  - Traefik Dashboard (SSO):       http://traefik.localtest.me${PORT_SUFFIX}/dashboard/  (SSO: admin / admin)
  - Prometheus UI (Keycloak SSO):  http://prometheus.localtest.me${PORT_SUFFIX}    (SSO: admin / admin)
  - Grafana UI (Keycloak SSO):     http://grafana.localtest.me${PORT_SUFFIX}       (SSO: admin / admin)
  - Keycloak (SSO / Admin):        http://keycloak.localtest.me${PORT_SUFFIX}/admin       (admin / admin)

EOF

if [[ "$EXPOSE_SERVICE" == "true" && "$ENV" == "dev" ]]; then
  PIDS=()
  cleanup_forwards() {
    [[ -n "${TMP_VALUES:-}" ]] && rm -f "$TMP_VALUES" 2>/dev/null || true
    for p in "${PIDS[@]:-}"; do
      kill "$p" 2>/dev/null || true
    done
  }
  trap cleanup_forwards EXIT INT TERM

  pkill -9 -f "^[k]ubectl -n ${NAMESPACE} port-forward" >/dev/null 2>&1 || true
  sleep 0.5

  if [[ "$RUN_TUNNEL" == "true" ]] && command -v minikube >/dev/null 2>&1; then
    echo "==> Starting minikube tunnel (port 80)..."
    minikube tunnel
  else
    echo "==> Exposing Traefik on 127.0.0.1:${EFFECTIVE_PORT} (press Ctrl+C to stop)..."
    kubectl -n "$NAMESPACE" port-forward "svc/${RELEASE_NAME}-traefik" "${EFFECTIVE_PORT}:80" >/tmp/platform-traefik-pf.log 2>&1 &
    PIDS+=($!)
    wait
  fi
fi
