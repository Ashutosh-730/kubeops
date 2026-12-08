# Platform Architecture

This repository deploys an ArgoCD-managed observability and routing platform (**Traefik**, **Keycloak**, **ArgoCD**, **Prometheus**, **Loki + Alloy**, and **Grafana**) with unified **Keycloak OIDC Single Sign-On (SSO)** across every application.

---

## 1. High-Level Request & Auth Flow

```mermaid
flowchart LR
  User["Browser (*.localtest.me:8000 / https://*.example.com)"] --> Traefik["Traefik Reverse Proxy (platform-traefik)"]

  Traefik -->|"Host: keycloak.*"| KC["Keycloak (platform-keycloakx-http:8080)"]
  Traefik -->|"Host: argocd.*"| ArgoCD["ArgoCD Server (platform-argocd-server:80)"]
  Traefik -->|"Host: grafana.*"| Grafana["Grafana (platform-grafana:80)"]
  Traefik -->|"Host: traefik.* (/dashboard, /api)"| AuthMW["ForwardAuth: keycloak-sso"]
  Traefik -->|"Host: prometheus.*"| AuthMW

  AuthMW -->|"Verify session / redirect to login"| OAuthProxy["oauth2-proxy (platform-oauth2-proxy:4180)"]
  AuthMW -->|"Authenticated"| Dashboards["Traefik Dashboard (api@internal) / Prometheus (:80)"]

  ArgoCD -.->|"OIDC (argocd client)"| KC
  Grafana -.->|"Generic OAuth (grafana client)"| KC
  OAuthProxy -.->|"OIDC (oauth2-proxy client)"| KC
  Grafana -->|"PromQL queries"| Prom["Prometheus (platform-prometheus-server:80)"]
  Grafana -->|"LogQL queries"| Loki["Loki (platform-loki:3100)"]
  Alloy["Alloy DaemonSet"] -->|"Ship pod logs"| Loki
```

### How SSO Works Per Application
- **Keycloak** (`codecentric/keycloakx`): Identity Provider running realm `platform` imported from [keycloak-configmap.yaml](../charts/platform/templates/keycloak-configmap.yaml).
- **ArgoCD** (`argo-cd`): Uses native OIDC (`configs.cm."oidc.config"`, `dex.enabled: false`) with client `argocd` and RBAC mapping Keycloak group `argocd-admins` → `role:admin`.
- **Grafana** (`grafana-community/grafana`): Uses native Generic OAuth (`auth.generic_oauth`) with client `grafana`, PKCE enabled, and `role_attribute_path` mapping Keycloak group `grafana-admins` → `Admin`.
- **Traefik Dashboard & Prometheus**: Have no built-in OIDC login, so Traefik routes them through the `keycloak-sso` `ForwardAuth` middleware backed by [oauth2-proxy.yaml](../charts/platform/templates/oauth2-proxy.yaml) (client `oauth2-proxy`, shared `.localtest.me` / environment cookie domain).

---

## 2. Network Flow Diagram (Ingress, Services & Ports)

```mermaid
flowchart TB
  subgraph Host["Host / External Network"]
    Browser["Browser / Client"]
    HostDNS["DNS: *.localtest.me -> 127.0.0.1 (dev) / LB IP (int, prod)"]
  end

  subgraph Entry["Cluster Entrypoint"]
    PF["dev: kubectl port-forward 127.0.0.1:8000 -> svc/platform-traefik:80"]
    LB["int/prod: Cloud LoadBalancer :443 (TLS) -> svc/platform-traefik:443"]
  end

  subgraph Cluster["Kubernetes Cluster (namespace: platform)"]
    Traefik["Traefik Pod (platform-traefik, web :8000 / websecure :8443)"]
    CoreDNS["CoreDNS (kube-system) rewrite keycloak.localtest.me -> platform-auth-internal"]

    subgraph Services["ClusterIP Services & Workloads"]
      ArgoSvc["svc/platform-argocd-server :80 -> :8080"]
      GrafanaSvc["svc/platform-grafana :80 -> :3000"]
      PromSvc["svc/platform-prometheus-server :80 -> :9090"]
      OAuthSvc["svc/platform-oauth2-proxy :4180 -> :4180"]
      KCSvc["svc/platform-keycloakx-http :8080 -> :8080"]
      AuthIntSvc["svc/platform-auth-internal :80,:8000,:8080 -> keycloakx :8080"]
    end

    subgraph Scrape["Prometheus Scrape Targets"]
      KSM["kube-state-metrics"]
      NodeExp["prometheus-node-exporter"]
      AppMetrics["Traefik / ArgoCD / Keycloak /metrics"]
    end
  end

  Browser -.-> HostDNS
  Browser -->|"dev HTTP :8000"| PF
  Browser -->|"int/prod HTTPS :443"| LB
  PF --> Traefik
  LB --> Traefik

  Traefik -->|"Host: argocd.*"| ArgoSvc
  Traefik -->|"Host: grafana.*"| GrafanaSvc
  Traefik -->|"Host: keycloak.*"| KCSvc
  Traefik -->|"ForwardAuth / /oauth2/*"| OAuthSvc
  Traefik -->|"Host: prometheus.* (authed)"| PromSvc

  ArgoSvc -->|"Backchannel OIDC (discovery/token/JWKS)"| CoreDNS
  GrafanaSvc -->|"Backchannel OAuth (token/userinfo)"| CoreDNS
  OAuthSvc -->|"Backchannel OIDC (discovery/token/JWKS)"| CoreDNS
  CoreDNS --> AuthIntSvc

  GrafanaSvc -->|"PromQL :80"| PromSvc
  PromSvc -->|"Scrape"| KSM
  PromSvc -->|"Scrape"| NodeExp
  PromSvc -->|"Scrape"| AppMetrics
```

### Front-Channel vs. Back-Channel SSO Traffic

```mermaid
sequenceDiagram
  participant B as Browser
  participant T as Traefik (:8000 / :443)
  participant A as App (ArgoCD / Grafana / oauth2-proxy)
  participant D as CoreDNS + platform-auth-internal
  participant K as Keycloak (:8080)

  B->>T: 1. GET app URL (unauthenticated)
  T->>A: Forward request
  A-->>B: 302 Redirect to keycloak issuer /auth
  B->>T: 2. GET keycloak.*/realms/platform/protocol/openid-connect/auth
  T->>K: Proxy to platform-keycloakx-http:8080
  K-->>B: Render Keycloak login page (user signs in)
  B->>T: 3. GET app callback (?code=...&state=...)
  T->>A: Forward callback
  A->>D: 4. POST /token & GET /certs (backchannel inside cluster)
  D->>K: Route to keycloakx:8080 with public Host header
  K-->>A: Access + ID + UserInfo tokens
  A-->>B: Set session cookie & redirect to app UI
```

---

## 3. GitOps / App-of-Apps Deployment Model

`charts/platform` uses an **App-of-Apps** layout:

1. **Bootstrap Helm Release (`platform`)** installs:
   - **ArgoCD** (direct subchart dependency in [Chart.yaml](../charts/platform/Chart.yaml)).
   - **Shared Platform Resources**:
     - [sso-secret.yaml](../charts/platform/templates/sso-secret.yaml) (`platform-sso-secrets`)
     - [keycloak-configmap.yaml](../charts/platform/templates/keycloak-configmap.yaml) (`platform-keycloak-realm`)
     - [auth-internal-service.yaml](../charts/platform/templates/auth-internal-service.yaml) (`platform-auth-internal`)
     - [oauth2-proxy.yaml](../charts/platform/templates/oauth2-proxy.yaml) (`platform-oauth2-proxy`)
   - **ArgoCD `Application` CRs** in [argocd-apps.yaml](../charts/platform/templates/argocd-apps.yaml).
2. **ArgoCD Syncs & Manages 4 Upstream Helm Charts** (`syncPolicy.automated` with `prune: true` and `selfHeal: true`):
   - `platform-traefik` (`traefik` `43.1.0`, `ServerSideApply=true`, manages Traefik CRDs and `IngressRoute`/`Middleware` `extraObjects`)
   - `platform-keycloakx` (`keycloakx` `7.4.0`, automatically restarts when `keycloak-configmap.yaml` changes via `checksum/realm`)
   - `platform-prometheus` (`prometheus` `31.0.2`, `ServerSideApply=true`, scrapes Kubernetes, Traefik, Keycloak, ArgoCD, Grafana, `oauth2-proxy`, and Loki)
   - `platform-loki` (`grafana-community/loki` `21.6.6`, `SingleBinary` mode, `ServerSideApply=true`)
   - `platform-alloy` (`grafana/alloy` `1.16.0`, DaemonSet shipping container logs to Loki, `ServerSideApply=true`)
   - `platform-grafana` (`grafana-community/grafana` `14.8.0`, pre-provisioned with Prometheus + Loki datasources and community dashboards)

---

## 4. In-Cluster OIDC DNS (Minikube / `dev`)

ArgoCD, Grafana, and `oauth2-proxy` require the OIDC `issuer` URL (`http://keycloak.localtest.me:8000/realms/platform`) to be reachable **both** from the user's browser and from inside cluster pods. Because `*.localtest.me` resolves to `127.0.0.1` via public DNS:

- [deploy.sh](../deploy.sh) adds a CoreDNS rewrite rule (`rewrite name exact keycloak.localtest.me platform-auth-internal.<namespace>.svc.cluster.local`) in `kube-system/coredns`.
- [auth-internal-service.yaml](../charts/platform/templates/auth-internal-service.yaml) exposes ports `80`, `8000`, and `8080` targeting Keycloak pods (`8080`), so pod-to-Keycloak discovery, token exchange, and JWKS fetches stay inside the cluster.
- In `int` and `prod`, `reconcile_coredns` is skipped because real DNS resolves the public Ingress hostname.

---

## 5. Secrets & Credentials Layout

| Secret | Keys | Consumers |
| --- | --- | --- |
| `platform-sso-secrets` ([sso-secret.yaml](../charts/platform/templates/sso-secret.yaml)) | `KEYCLOAK_ADMIN_USER`, `KEYCLOAK_ADMIN_PASSWORD`, `GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET`, `OAUTH2_PROXY_CLIENT_ID`, `OAUTH2_PROXY_CLIENT_SECRET`, `OAUTH2_PROXY_COOKIE_SECRET` | `keycloakx` (`extraEnv`), `grafana` (`admin.existingSecret` + `envValueFrom`), `oauth2-proxy` (`env`) |
| `argocd-secret` (managed by `argo-cd` subchart) | `oidc.keycloak.clientSecret`, `server.secretkey`, `admin.password` | `argocd-server` (`$oidc.keycloak.clientSecret` in `argocd-cm`) |

---

## 6. Multi-Environment Configuration (`dev`, `int`, `prod`)

Base defaults live in [values.yaml](../charts/platform/values.yaml), overridden per environment:

| File | Protocol / Port | Domain | Persistence & HA |
| --- | --- | --- | --- |
| [envs/dev.yaml](../envs/dev.yaml) | `http` / `8000` | `*.localtest.me` | 1 replica, `start-dev` (H2), no PVCs |
| [envs/int.yaml](../envs/int.yaml) | `https` / `443` (TLS) | `*.int.example.com` | 1 replica, `start` (Postgres), 10Gi Prom / 5Gi Grafana PVCs |
| [envs/prod.yaml](../envs/prod.yaml) | `https` / `443` (TLS) | `*.example.com` | 2 replicas, Alertmanager enabled, 50Gi Prom / 10Gi Grafana PVCs |
