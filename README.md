# ReleaseGuard — Kubernetes Progressive Delivery & Self-Healing Platform

> Production-style GitOps progressive delivery platform on Kubernetes combining **autonomous canary rollouts**, **fail-closed Prometheus SLO gates**, **automated rollback**, **continuous drift self-healing**, and **supply-chain security scanning** — runnable 100% locally on `kind` at zero cloud cost.

![CI](https://github.com/karambitbarrage15/releaseguard/actions/workflows/ci.yml/badge.svg)

---

## Architecture

```mermaid
flowchart LR
    Dev["Developer Push / Tag"] --> GHA["GitHub Actions CI<br/>(ruff, pytest, kubeconform,<br/>docker build, Trivy, SBOM)"]
    GHA --> GHCR["GHCR<br/>(immutable sha/semver tag)"]
    GHA -->|"Bump prod tag"| GitOps["GitOps Repo<br/>(gitops/overlays/prod)"]
    GitOps -->|"Pull & reconcile"| ArgoCD["Argo CD<br/>(prune + selfHeal)"]
    ArgoCD --> Rollout["Argo Rollouts<br/>(20% -> Gate -> 40% -> Gate -> 80% -> Gate -> 100%)"]
    k6["k6 Load Generator<br/>(smoke / steady / stress)"] --> PrimarySvc["Service: checkout-api<br/>(primary app traffic)"]
    PrimarySvc --> Stable["Stable Pods"]
    PrimarySvc --> Canary["Canary Pods"]
    Rollout -->|"manages selector"| StableSvc["Service: checkout-api-stable"]
    Rollout -->|"manages selector"| CanarySvc["Service: checkout-api-canary"]
    PrimarySvc -->|"single ServiceMonitor<br/>(no duplicate scrapes)"| Prom["Prometheus<br/>(rollouts_pod_template_hash)"]
    Prom -->|"Fail-closed AnalysisTemplate<br/>(traffic + 5xx + P95)"| Rollout
    Prom --> Graf["Grafana<br/>(Stable vs. Canary Dashboard)"]
    Rollout -.->|"Failed / Error -> auto-abort<br/>& restore stable"| Stable
```

## Key Engineering Decisions

- **Fail-closed observability:** Empty Prometheus results (`[]`), `NaN`, `Inf`, low traffic, and unreachable Prometheus responses can **never** pass a rollout gate. Because Argo Rollouts treats `Inconclusive` as `Paused` rather than `Aborted`, invalid/missing measurements are wired into `failureCondition` (`failureLimit: 1`, `consecutiveErrorLimit: 2`, `inconclusiveLimit: 1`) so broken telemetry aborts safely.
- **Canary signal isolation (no dilution):** A single `ServiceMonitor` scrapes only the primary `checkout-api` Service (`monitor: primary`) and copies `version` + `rollouts-pod-template-hash` via `spec.podTargetLabels` (sanitized by Prometheus to `rollouts_pod_template_hash`). Every `AnalysisTemplate` query filters strictly to `podTemplateHashValue: Canary`.
- **Zero-error & all-error safe PromQL:** Success rate is computed as `1 - ((5xx or vector(0)) / total)` so 0% errors returns `1.0`, 100% errors returns `0.0`, and 0 total traffic returns `[]` (fails closed).
- **3-Service layout & honest limitation:** `checkout-api` serves primary traffic across all ready pods while Argo Rollouts manages `checkout-api-stable` and `checkout-api-canary` selectors. Without a `trafficRouting` provider (Gateway API / Envoy Gateway / Istio), `20%/40%/80%` on 5 replicas are **replica-weighted approximations** (`1/5`, `2/5`, `4/5` pods), not exact request-level splits.
- **Defense-in-depth security:**
  - Digest-pinned multi-stage `python:3.12-slim` image running as non-root UID `10001`.
  - `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities: { drop: ["ALL"] }`, `seccompProfile: RuntimeDefault`.
  - Dedicated `ServiceAccount` with `automountServiceAccountToken: false`.
  - `ALLOW_FAULT_INJECTION` defaults to `"false"` in code (unit-tested), `base`, and `prod`; only `gitops/overlays/local` enables `"true"`.
  - Trivy CVE scan (`CRITICAL`/`HIGH`, fixed vulnerabilities) + CycloneDX SBOM artifact on every CI run.
  - Least-privilege `NetworkPolicy` manifests included (**note:** `kind`'s default CNI `kindnet` accepts `NetworkPolicy` objects without enforcing them; enforcement requires Calico, Cilium, or AWS VPC CNI Network Policy).

See [docs/architecture-decisions.md](docs/architecture-decisions.md) and [docs/interview-guide.md](docs/interview-guide.md) for deeper trade-offs and interview talking points.

---

## Tech Stack

| Layer | Technology |
| :--- | :--- |
| Microservice | Python 3.12, FastAPI, Uvicorn, `prometheus-client` |
| Container & Security | Docker (digest-pinned multi-stage, non-root), Trivy CVE scan, CycloneDX SBOM |
| CI/CD & Registry | GitHub Actions, `ruff`, `pytest`, `kubeconform`, GHCR |
| Local Kubernetes & GitOps | `kind` (1 control-plane + 2 workers), Kustomize, Argo CD (`prune` + `selfHeal`), Argo Rollouts |
| Observability | `kube-prometheus-stack` (Prometheus, Grafana, Alertmanager), `ServiceMonitor`, `PrometheusRule` |
| Load Testing | `k6` (`smoke.js`, `steady.js`, `stress.js`) |

---

## Quickstart (Windows PowerShell)

```powershell
# 1. Bootstrap kind cluster + Argo CD + Argo Rollouts + Prometheus + Grafana
.\scripts\setup-cluster.ps1

# 2. Run smoke, verify Prometheus labels, healthy v2.0.0 canary, fault auto-aborts & stress test
.\scripts\run-demo.ps1

# 3. Run standalone fail-closed negative tests (Prometheus down, empty [], NaN)
.\scripts\test-negative.ps1

# 4. Clean up cluster
.\scripts\teardown.ps1
```

---

## Verification Matrix & Measured Results

> *This section is populated exclusively with actual measurements recorded from live test runs (no fabricated metrics).*

| Test | Scenario | Expected | Observed Result |
| :--- | :--- | :--- | :--- |
| `UNIT` | `ruff` + `pytest` (incl. prod fault-injection guard) | Pass | _pending verification_ |
| `SEC-1` | Trivy scan (`CRITICAL,HIGH`, fixed CVEs) + CycloneDX SBOM | 0 fixed HIGH/CRITICAL | _pending verification_ |
| `PROM-LBL` | Required labels & zero duplicate scrapes (`verify-labels.ps1`) | Pass | _pending verification_ |
| `POS-1` | Healthy `v2.0.0` canary (`20%→40%→80%→100%`) | `Healthy` | _pending verification_ |
| `NEG-1` | Prometheus unavailable | `Error` / `Failed` | _pending verification_ |
| `NEG-2` | Empty Prometheus vector (`[]`) | `Failed` | _pending verification_ |
| `NEG-3` | `NaN` metric value (`0 / 0`) | `Failed` | _pending verification_ |
| `NEG-4` | Insufficient canary traffic (no `k6`) | Rollout aborts (`Degraded`) | _pending verification_ |
| `NEG-5` | High error rate (`ERROR_RATE=0.35`) | Rollout aborts (`Degraded`) | _pending verification_ |
| `NEG-6` | High latency (`LATENCY_MS=600`) | Rollout aborts (`Degraded`) | _pending verification_ |
| `NEG-7` | Post-abort restoration to `v2.0.0` | `Healthy` | _pending verification_ |
| `NEG-8` | `checkout-api-stable` availability during rollback | 100% 2xx | _pending verification_ |

---

## Future Extensions (Out of MVP Scope)

- Exact L7 request-level traffic splitting via **Gateway API + Envoy Gateway**
- **Terraform** module for **AWS EKS + ECR + IRSA (OIDC)** deployment
- Policy-enforcing CNI (**Cilium / Calico**) to verify `NetworkPolicy` blocking at runtime
- Fault-injection chaos testing with **Chaos Mesh** as an add-on
