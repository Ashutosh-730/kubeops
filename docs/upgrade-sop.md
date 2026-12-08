# Application Upgrade SOP

Standard Operating Procedure for upgrading applications (`Traefik`, `Keycloak`, `Prometheus`, `Grafana`, `ArgoCD`) and configuration in `charts/platform`.

> **Important:** All ArgoCD `Application`s have `syncPolicy.automated.selfHeal: true`. Never make persistent edits directly in the ArgoCD UI or via `kubectl edit`—ArgoCD will revert them. Always apply changes through `charts/platform/` and `envs/*.yaml`.

---

## 1. Pre-Upgrade Checklist

1. **Verify current cluster & ArgoCD status:**
   ```bash
   helm history platform -n platform --max 5
   kubectl -n platform get application.argoproj.io
   kubectl -n platform get pods
   ```
   Confirm all `Application`s are `Synced` and `Healthy` before starting.
2. **Back up stateful data (`int` / `prod`):**
   - Snapshot Keycloak's external PostgreSQL database.
   - Snapshot Prometheus and Grafana PVCs if upgrading major chart/app versions.
   - Back up `argocd-secret` (`kubectl -n platform get secret argocd-secret -o yaml`).
3. **Inspect upstream release notes & chart diffs:**
   ```bash
   helm repo update
   helm show values <repo>/<chart> --version <NEW_VERSION>
   ```
   Check for breaking value renames, CRD changes, or Kubernetes version requirements.

---

## 2. Upgrading an ArgoCD-Managed App (`Traefik`, `Keycloak`, `Prometheus`, `Grafana`)

1. **Update the chart version** under `versions:` in [values.yaml](../charts/platform/values.yaml):
   ```yaml
   versions:
     traefik: "43.1.0"
     keycloakx: "7.4.0"
     prometheus: "31.0.2"
     grafana: "14.8.0"
     loki: "21.6.6"
     alloy: "1.16.0"
   ```
2. **Update chart values (if needed)** in [values.yaml](../charts/platform/values.yaml) or environment overrides (`envs/dev.yaml`, `envs/int.yaml`, `envs/prod.yaml`).
3. **Dry-run and validate rendered manifests** for every environment:
   ```bash
   for env in dev int prod; do
     helm template platform ./charts/platform -n platform -f "envs/${env}.yaml" >/dev/null && echo "${env}: OK"
   done
   ```
   *(Optional)* Inspect the exact ArgoCD `Application` diff:
   ```bash
   helm template platform ./charts/platform -n platform -f envs/dev.yaml -s templates/argocd-apps.yaml
   ```
4. **Promote sequentially (`dev` → `int` → `prod`):**
   - **Dev (Minikube):**
     ```bash
     ENV=dev ./deploy.sh
     ```
   - **Int / Prod (CI/CD or operator):**
     ```bash
     helm upgrade platform ./charts/platform \
       --namespace platform \
       -f envs/${ENV}.yaml \
       --set sso.adminPassword="${ADMIN_PASS}" \
       --set sso.argocdClientSecret="${ARGOCD_SECRET}" \
       --set sso.grafanaClientSecret="${GRAFANA_SECRET}" \
       --set sso.oauth2ProxyClientSecret="${OAUTH2_SECRET}" \
       --set sso.oauth2ProxyCookieSecret="${COOKIE_SECRET}" \
       --set argocd.configs.secret.extra."oidc\.keycloak\.clientSecret"="${ARGOCD_SECRET}"
     ```
5. **Watch ArgoCD sync & workload rollout:**
   ```bash
   kubectl -n platform annotate application.argoproj.io -l app.kubernetes.io/part-of=platform-sso argocd.argoproj.io/refresh=hard --overwrite
   kubectl -n platform get application.argoproj.io -w
   kubectl -n platform get pods -w
   ```

---

## 3. Upgrading ArgoCD Itself (Bootstrap Dependency)

ArgoCD is a direct subchart dependency in [Chart.yaml](../charts/platform/Chart.yaml):

1. Update the `argo-cd` `version:` in [Chart.yaml](../charts/platform/Chart.yaml).
2. Refresh `Chart.lock` and packaged subchart archive:
   ```bash
   helm dependency update ./charts/platform
   ```
3. Review `argo-cd` release notes for `argocd-cm` / RBAC / CRD changes.
4. Validate templates (`helm template platform ./charts/platform -n platform -f envs/${ENV}.yaml >/dev/null`).
5. Apply with `ENV=${ENV} ./deploy.sh` (or `helm upgrade` in `int`/`prod`) and wait for `deploy/platform-argocd-server`, `deploy/platform-argocd-repo-server`, and `statefulset/platform-argocd-application-controller`.

---

## 4. Updating Keycloak Realm (`keycloak-configmap.yaml`)

- In **`dev`** (ephemeral H2 + `--import-realm`): updating [keycloak-configmap.yaml](../charts/platform/templates/keycloak-configmap.yaml) updates the `checksum/realm` pod annotation in [argocd-apps.yaml](../charts/platform/templates/argocd-apps.yaml), automatically restarting `platform-keycloakx` to re-import `platform-realm.json`.
- In **`int` / `prod`** (persistent PostgreSQL): Keycloak's `--import-realm` skips realms that already exist in the database. Apply incremental client/group changes to existing realms via Keycloak Admin API, Terraform Keycloak provider, or the Keycloak Admin UI in addition to updating `keycloak-configmap.yaml`.

---

## 5. Post-Upgrade Verification

1. **ArgoCD Applications & Pods:**
   ```bash
   kubectl -n platform get application.argoproj.io
   kubectl -n platform get pods
   ```
   All 4 Applications (`platform-traefik`, `platform-keycloakx`, `platform-prometheus`, `platform-grafana`) must be `Synced` and `Healthy`.
2. **SSO & Functional Smoke Checks:**
   - **ArgoCD:** Log in via **LOG IN VIA KEYCLOAK**; confirm `argocd-admins` sees all 4 Applications.
   - **Grafana:** Log in via **Sign in with Keycloak**; confirm `Admin` role and test the **Prometheus** datasource (**Connections → Data sources → Prometheus → Save & test**).
   - **Traefik Dashboard & Prometheus:** Open in an Incognito window; confirm redirect to Keycloak login and successful load afterward.
   - **Prometheus Targets:** Confirm `/targets` shows active scrape targets `UP`.

---

## 6. Rollback Procedure

If an upgrade fails or introduces regressions:

1. **Check previous Helm revisions:**
   ```bash
   helm history platform -n platform --max 10
   ```
2. **Roll back the Helm release:**
   ```bash
   helm rollback platform <PREVIOUS_REVISION> -n platform
   ```
   Because ArgoCD `selfHeal: true` is enabled, rolling back the Helm release restores the previous `Application` `targetRevision` and `valuesObject`, and ArgoCD automatically reconciles Traefik, Keycloak, Prometheus, and Grafana back to the previous revision.
3. **Force immediate ArgoCD refresh & verify:**
   ```bash
   kubectl -n platform annotate application.argoproj.io -l app.kubernetes.io/part-of=platform-sso argocd.argoproj.io/refresh=hard --overwrite
   kubectl -n platform get application.argoproj.io -w
   ```
4. Re-run the post-upgrade verification checks in Section 5.
