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
- **Canary signal isolation (no dilution):** A single `ServiceMonitor` scrapes only the primary `checkout-api` Service (`monitor: primary`) and copies `version` + `rollouts-pod-template-hash` via `spec.podTargetLabels` (sanitized by Prometheus to `rollouts_pod_template_hash`). Every `AnalysisTemplate` query filters strictly to `podTemplateHashValue: Latest`.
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

All numbers below come directly from **live, auditable runs** on commit `099848c` — [CI run `51370325976`](https://github.com/karambitbarrage15/releaseguard/actions/runs/51370325976), [Promote GitOps Tag run `51370650965`](https://github.com/karambitbarrage15/releaseguard/actions/runs/51370650965), and [E2E Kind Verification run `51370325877`](https://github.com/karambitbarrage15/releaseguard/actions/runs/51370325877) (using `infra/prometheus-lite.yaml` and `argo-rollouts 2.44.2` on `kind`).

| Test | Scenario | Expected | Observed Result |
| :--- | :--- | :--- | :--- |
| `UNIT` | `ruff` + `pytest` (incl. prod fault-injection guard) | Pass | **PASS** (14s CI; 5/5 tests) |
| `KUBE` | `kubeconform -strict` on `local` & `prod` overlays | Pass | **PASS** (9s CI) |
| `SEC-1` | Trivy (`CRITICAL,HIGH`, fixed) + CycloneDX SBOM | 0 fixed HIGH/CRITICAL | **PASS** (`0` findings across 87 Debian 13.8 + 15 Python pkgs; SBOM `224 KB` after removing `pip`/`ensurepip`) |
| `PROM-LBL` | Required labels & zero duplicate scrapes | Pass | **PASS** (5 pods verified; 0 duplicates) |
| `SMOKE` | `k6` `smoke.js` on primary `checkout-api` (`v1.0.0`) | `<1%` fail, `P95 < 400ms` | **PASS** (`224/224` 100%, `0.00%` failed, `P95 = 1.94ms`, `14.70 RPS`) |
| `POS-1` | Healthy `v2.0.0` canary (`20%→40%→80%→100%`) | `Healthy` | **PASS** (`Healthy` in `153s` after 10s settle) |
| `NEG-1` | Prometheus unavailable | `Error` / `Failed` | **PASS** (`Error` in `22s`) |
| `NEG-2` | Empty Prometheus vector (`[]`) | `Failed` | **PASS** (`Failed` in `6s`) |
| `NEG-3` | `NaN` metric value (`0 / 0`) | `Failed` | **PASS** (`Failed` in `7s`) |
| `NEG-4` | Insufficient canary traffic (no `k6`) | Abort (`Degraded`) | **PASS** (`Degraded`, `abort=true` in `41s` after 10s settle) |
| `NEG-5` | High error rate (`ERROR_RATE=0.35`) | Abort (`Degraded`) | **PASS** (`Degraded`, `abort=true` in `41s` after 10s settle) |
| `NEG-6` | High latency (`LATENCY_MS=600`) | Abort (`Degraded`) | **PASS** (`Degraded`, `abort=true` in `41s` after 10s settle) |
| `NEG-7` | Post-abort restoration to `v2.0.0` | `Healthy` | **PASS** (`Healthy` immediately on revert after both `NEG-5` & `NEG-6`) |
| `NEG-8` | `checkout-api-stable` during `NEG-5` / `NEG-6` | 100% 2xx | **PASS** (`1,304/1,304` 100% 2xx, `P95 = 21.93ms / 21.89ms`, `P99 = 22.6ms / 22.56ms`) |
| `STRESS` | `k6` `stress.js` (15→30→60→100→15 RPS on `v2.0.0`) | `<2%` fail, `P95 < 400ms` | **PASS** (`5,349/5,349` 100%, `0.00%` failed, `avg = 53.49 RPS`, `P95 = 22.42ms`, `P99 = 22.92ms`) |
| `CD-PROMOTE` | Auto-bump `gitops/overlays/prod` immutable tag | `success` | **PASS** (`Promote GitOps Tag` run `51370650965`) |

> **Honest scope note:** Local live verification ran `infra/prometheus-lite.yaml` + Argo Rollouts in GitHub Actions (`16 GB` runner) because the dev laptop had `<0.5 GB` free RAM (`5.86 GB` total). Full `kube-prometheus-stack` values, Grafana dashboard JSON, and Argo CD `selfHeal` manifests are included and schema-validated, ready to run on clusters with ≥8 GB RAM. `kindnet` does not enforce `NetworkPolicy`; Calico/Cilium/VPC CNI is required for runtime blocking.

---

## Real Bugs Caught & Fixed During Live E2E Verification

1. **Supply-chain CVE remediation (`CVE-2025-47273`):** Trivy flagged `HIGH` on `setuptools==70.3.0` from `pip/_vendor/bom.cdx.json`. Removing `pip`/`ensurepip` from the runtime Docker stage reduced attack surface and brought fixed `HIGH`/`CRITICAL` CVEs to **0**.
2. **`kubectl patch --type=merge` array replacement:** Merging `containers` replaced the entire array and stripped `image`, probes, and `securityContext`. Switched to RFC 6902 JSON Patch (`--type=json`).
3. **`k6` HTTP keep-alive pinning:** Persistent HTTP/1.1 connections stuck to original stable pods behind the ClusterIP Service, starving newly scaled canary pods. Added `noConnectionReuse: true` to `loadtest/steady.js`.
4. **Argo Rollouts `podTemplateHashValue` enum:** `Canary` silently resolved to `""` (empty string) instead of failing schema validation — and our fail-closed gate aborted on `[]` instead of promoting blindly. Fixed to `Latest`.

---

## Resume Bullets (Copy-Paste Ready, Backed by Verified Runs)

- **Built ReleaseGuard**, a GitOps-ready Kubernetes progressive delivery platform (Python/FastAPI, Docker, GitHub Actions, GHCR, Argo CD, Argo Rollouts, Prometheus, `k6`) automating canary rollouts (`20%→40%→80%→100%`) with zero-downtime stable isolation.
- **Engineered fail-closed Prometheus `AnalysisTemplate` gates** (minimum traffic, canary-only 5xx rate `<2%`, P95 latency `<=400ms` via `rollouts_pod_template_hash`) verified across 8 negative E2E tests in GitHub Actions (`kind`), aborting unreachable-Prometheus (`22s`), empty-vector (`6s`), `NaN` (`7s`), zero-traffic (`41s`), 35%-error (`41s`), and 600ms-latency (`41s`) releases while keeping stable traffic at **100.00% 2xx (`1,304/1,304`, `P95 ~21.9ms`)**.
- **Hardened CI/CD supply chain** with digest-pinned multi-stage non-root images (`UID 10001`, read-only rootfs, `automountServiceAccountToken: false`), `ruff`/`pytest` prod-guard tests, `kubeconform`, Trivy scanning, and CycloneDX SBOM artifacts—remediating `CVE-2025-47273` (`HIGH`) to achieve **0 fixed `HIGH`/`CRITICAL` CVEs** before automated GHCR promotion.
- **Automated `k6` load verification** (`smoke`, `steady`, `stress`), sustaining **5,349/5,349 successful requests (`0.00%` error, `P95 = 22.42ms`, `P99 = 22.92ms`, `53.49 RPS` avg)** on the ramped stress profile.

---

## Future Extensions (Out of MVP Scope)

- Exact L7 request-level traffic splitting via **Gateway API + Envoy Gateway**
- **Terraform** module for **AWS EKS + ECR + IRSA (OIDC)** deployment
- Policy-enforcing CNI (**Cilium / Calico**) to verify `NetworkPolicy` blocking at runtime
- Fault-injection chaos testing with **Chaos Mesh** as an add-on
