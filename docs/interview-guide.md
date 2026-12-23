# ReleaseGuard Interview Prep Guide

Use these concise, experience-backed answers when walking interviewers through this project.

## 1. "Walk me through what you built and why it beats a basic CI/CD pipeline."
> Most starter DevOps projects stop at "build image and deploy with `kubectl apply`." ReleaseGuard implements **progressive delivery and fail-closed rollback**: GitHub Actions tests, scans with Trivy, generates a CycloneDX SBOM, and bumps an immutable image tag in Git; Argo CD reconciles state and self-heals manual drift; Argo Rollouts shifts exposure in steps (`20% → 40% → 80% → 100%`) while checking canary-isolated Prometheus SLO gates (traffic volume, 5xx rate, P95 latency). If a release breaks—or even if Prometheus goes dark or stops returning data—the rollout aborts and keeps the stable version healthy.

## 2. "How do you stop canary errors from getting diluted by healthy stable traffic?"
> At 20% canary weight, a 10% error rate on canary looks like only 2% across the whole service. I pass Argo Rollouts' `podTemplateHashValue: Latest` into the `AnalysisTemplate` and copy the `rollouts-pod-template-hash` pod label onto Prometheus metrics via `ServiceMonitor.spec.podTargetLabels` (which Prometheus sanitizes to `rollouts_pod_template_hash`). Every gate query filters strictly to the canary's hash.

## 3. "What happens if Prometheus is down or there's zero traffic during a deploy?"
> I made the analysis **fail-closed**. Many examples write `len(result) == 0 || isNaN(result[0]) || result[0] >= 0.98`, which silently promotes broken releases when monitoring breaks. In ReleaseGuard, empty vectors, `NaN`, `Inf`, and low request counts trigger `failureCondition` (`failureLimit: 1`), and unreachable Prometheus hits `consecutiveErrorLimit: 2`. I also verified `NEG-1` (Prom unreachable), `NEG-2` (empty `[]`), `NEG-3` (`NaN`), and `NEG-4` (zero traffic) explicitly.

## 4. "Why `1 - ((5xx or vector(0)) / total)` instead of `success / total`?"
> With `rate(status!~"5..") / rate(all)`, if **100%** of canary requests return `500`, the numerator series doesn't exist yet and Prometheus returns `[]` instead of `0`. With `rate(status=~"5..") / rate(all)`, **0%** errors returns `[]` instead of `0`. Using `1 - ((5xx or vector(0)) / total)` handles 0% errors (`1.0`), 100% errors (`0.0`), and 0 traffic (`[]`, fails closed) cleanly.

## 5. "Wait—is your 20% canary actually splitting exactly 20% of HTTP requests?"
> No—and I document that honestly. Without a `trafficRouting` provider (Envoy Gateway / Gateway API / Istio), `setWeight: 20` on 5 replicas is **replica-weighted** (1 canary pod + 4 stable pods behind the primary `checkout-api` Service). For production precision or low replica counts, I would plug in Gateway API `HTTPRoute` weights.

## 6. "How do you prevent fault-injection flags from ever reaching production?"
> Defense in depth: `ALLOW_FAULT_INJECTION` defaults to `"false"` in code (verified by `pytest`), `gitops/base`, and `gitops/overlays/prod`. Only `gitops/overlays/local` enables `"true"`. Even if someone sets `ERROR_RATE=1.0` in prod, the app ignores it and logs a warning.

## 7. "Why didn't you scrape `checkout-api-stable` and `checkout-api-canary` too?"
> Scraping all three Services would scrape every pod twice, inflating request counts and causing duplicate series. I tag only the primary `checkout-api` Service with `monitor: primary` and point the single `ServiceMonitor` there. `stable` and `canary` Services stay dedicated to Argo Rollouts selector management and direct probes (like checking stable availability during a canary rollback).

## 8. "How would you move this from local `kind` to AWS EKS?"
> Keep `app/` and `gitops/base/` unchanged; add a Terraform module for VPC/EKS/ECR + IRSA (so GitHub Actions uses OIDC instead of static keys), enforce `NetworkPolicy` with Cilium or AWS VPC CNI Network Policy (since `kindnet` doesn't enforce it), add Gateway API for exact traffic splitting, and manage secrets with External Secrets Operator / AWS Secrets Manager.
