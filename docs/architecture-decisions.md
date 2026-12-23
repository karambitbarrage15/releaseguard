# Architecture Decision Records (ADRs) — ReleaseGuard

## ADR-001: Replica-Weighted Canary vs. Exact Traffic Splitting

**Decision:** Start with Argo Rollouts replica-weighted canary (`stableService` + `canaryService` + primary `checkout-api` Service) without a `trafficRouting` provider.

- **How it works:** On 5 replicas, `setWeight: 20/40/80` approximates traffic exposure via pod count (`1/5`, `2/5`, `4/5` pods behind the primary `checkout-api` ClusterIP Service).
- **Known limitation:** Without a Layer 7 router (Gateway API / Envoy Gateway / Istio), exposure is approximate—long-lived HTTP keep-alive connections or low replica counts can skew actual request percentages.
- **Why this trade-off:** Avoids installing deprecated `ingress-nginx` and keeps local `kind` RAM footprint small while keeping all rollout analysis logic identical when upgrading to Gateway API later.
- **Production upgrade path:** Add `trafficRouting.plugins` (e.g., Gateway API `HTTPRoute` weights) so 5%, 10%, or header-based canary routing works even with 2 replicas.

---

## ADR-002: Fail-Closed Prometheus Analysis

**Decision:** Never treat empty vectors (`[]`), `NaN`, `Inf`, low traffic, or unreachable Prometheus responses as healthy.

- In Argo Rollouts, `inconclusiveLimit` transitions a rollout to **`Paused`**, not **`Aborted`**.
- Therefore, `len(result) == 0 || isNaN(result[0]) || isInf(result[0])` is explicitly part of **`failureCondition`** with `failureLimit: 1`, alongside `consecutiveErrorLimit: 2` and `inconclusiveLimit: 1`.
- An explicit `canary-min-traffic` metric (`sum(increase(http_requests_total{...}[1m]))`) ensures a silent canary cannot sneak into production on zero requests.
- `canary-success-rate` is expressed as `1 - ((5xx or vector(0)) / total)` so:
  - 0 errors with valid traffic evaluates to `1.0` (PASS)
  - 100% errors with valid traffic evaluates to `0.0` (FAIL)
  - 0 total traffic evaluates to `[]` (FAIL closed)

---

## ADR-003: Single `ServiceMonitor` & Sanitized Pod Hash Labels

**Decision:** Attach `ServiceMonitor` **only** to the primary `checkout-api` Service (matched via `monitor: primary`).

- Scraping `checkout-api`, `checkout-api-stable`, and `checkout-api-canary` simultaneously would scrape every pod twice, producing duplicate time series and distorted `sum(rate(...))` counts.
- `spec.podTargetLabels` (placed at `ServiceMonitor.spec`, not `spec.endpoints[*]`) copies `version` and `rollouts-pod-template-hash` from pod metadata to Prometheus metrics.
- Because Prometheus sanitizes hyphens to underscores, PromQL queries filter on **`rollouts_pod_template_hash`**.

---

## ADR-004: GitOps Reconciliation vs. Rollout Abortion & Rollback

- **GitOps reconciliation (Argo CD):** Continuously compares live cluster state against Git and automatically restores desired state when `selfHeal: true` detects drift (e.g., unauthorized manual `kubectl scale`).
- **Rollout abortion (Argo Rollouts):** When an `AnalysisRun` fails, Argo Rollouts immediately marks the rollout `Degraded/Aborted`, scales canary pods back to 0, and leaves `stableService` serving the previous healthy ReplicaSet.
- **Git rollback vs. `kubectl argo rollouts undo`:** With Argo CD `selfHeal: true`, running `kubectl argo rollouts undo` alone creates drift against Git. The durable rollback is **reverting the image tag commit in Git** (`gitops/overlays/prod/kustomization.yaml`) so Argo CD and Argo Rollouts converge on the same clean revision.

---

## ADR-005: Database Migration Compatibility During Canary Releases

During a canary rollout, **stable (`vN`) and canary (`vN+1`) pods run simultaneously against the same database schema**. If a rollback happens, `vN` must continue functioning cleanly.

- Use the **expand-and-contract** pattern:
  1. **Expand:** Add new nullable columns/tables backwards-compatibly in a migration before deploying `vN+1`.
  2. **Migrate & dual-write:** Deploy `vN+1` writing/reading both schemas safely; canary rollbacks to `vN` remain non-breaking.
  3. **Contract:** Remove deprecated columns/tables only in a later release after `vN+1` is fully promoted and stable.

---

## ADR-006: Fault-Injection Safety & `NetworkPolicy` Caveat

- `ALLOW_FAULT_INJECTION` defaults to `"false"` in application code and in both `gitops/base` and `gitops/overlays/prod`. Only `gitops/overlays/local` enables `"true"` for reproducible failure demos.
- `gitops/base/network-policy.yaml` defines least-privilege ingress/egress rules, **but `kind`'s default CNI (`kindnet`) does not enforce `NetworkPolicy`**. Enforcement requires a policy-aware CNI such as Calico, Cilium, or AWS VPC CNI Network Policy.
