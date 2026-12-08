# Platform SSO Stack (ArgoCD + Keycloak + Traefik)

Clean Helm + ArgoCD GitOps deployment on Minikube with **Traefik** as the single reverse proxy and **Keycloak SSO** protecting every app login page. ArgoCD manages **Keycloak**, **Traefik**, and **Prometheus** as live ArgoCD `Application`s visible in the ArgoCD UI:

- **Keycloak** (`codecentric/keycloakx`): Declaratively imports the `platform` realm (`--import-realm`) with `argocd` and `oauth2-proxy` OIDC clients, `argocd-admins` / `traefik-admins` groups, and operator user `admin` / `admin`.
- **ArgoCD** (`argo-cd`): Native OIDC SSO enabled (`LOG IN VIA KEYCLOAK` on login page) with RBAC mapping `argocd-admins` → `role:admin`.
- **Traefik** (`traefik`) + **oauth2-proxy**: Traefik routes all apps and protects the Traefik Dashboard and Prometheus UI via `ForwardAuth` (`keycloak-sso` middleware) backed by `oauth2-proxy` + Keycloak.
- **Prometheus** (`prometheus`): Scrapes Kubernetes, Traefik, Keycloak, ArgoCD, Grafana, `oauth2-proxy`, and Loki metrics behind Traefik ForwardAuth.
- **Loki + Alloy** (`grafana-community/loki`, `grafana/alloy`): Collects Kubernetes pod logs from nodes for querying in Grafana.
- **Grafana** (`grafana-community/grafana`): Pre-wired to both Prometheus and Loki with community dashboards (`gnetId`) and native Keycloak OAuth SSO (**Sign in with Keycloak**).

## Quick Start

```bash
./deploy.sh
```

Once ready, open:
- **ArgoCD UI (Keycloak SSO):** `http://argocd.localtest.me:8000` (`admin` / `admin`)
- **Traefik Dashboard (Keycloak SSO):** `http://traefik.localtest.me:8000/dashboard/` (`admin` / `admin`)
- **Prometheus UI (Keycloak SSO):** `http://prometheus.localtest.me:8000` (`admin` / `admin`)
- **Grafana UI (Keycloak SSO):** `http://grafana.localtest.me:8000` (`admin` / `admin`)
- **Keycloak Admin Console:** `http://keycloak.localtest.me:8000/admin` (`admin` / `admin`)

### Standard Port 80 (with `minikube tunnel`)
```bash
# Terminal 1:
INGRESS_PORT=80 EXPOSE_SERVICE=false ./deploy.sh
# Terminal 2 (prompts for sudo):
minikube tunnel
```
Then open `http://argocd.localtest.me`, `http://traefik.localtest.me/dashboard/`, `http://prometheus.localtest.me`, and `http://keycloak.localtest.me/admin`.

## Environments (`dev`, `int`, `prod`)

Environment-specific overrides live in `envs/`:
- `envs/dev.yaml` — Minikube (`*.localtest.me`, HTTP, port `8000`, `start-dev`, no PVCs)
- `envs/int.yaml` — Integration (`*.int.example.com`, HTTPS/TLS, `LoadBalancer`, PVCs)
- `envs/prod.yaml` — Production (`*.example.com`, HTTPS/TLS, HA replicas, Alertmanager, PVCs)

Deploy a specific environment:
```bash
ENV=dev ./deploy.sh
ENV=int ./deploy.sh
ENV=prod ./deploy.sh
```
*(In `int` and `prod`, inject real secrets via `--set` / ExternalSecrets rather than storing them in git.)*

## Documentation

- [Architecture Overview](docs/architecture.md)
- [Application Upgrade SOP](docs/upgrade-sop.md)
