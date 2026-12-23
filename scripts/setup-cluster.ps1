# Bootstraps local kind cluster with Argo CD, Argo Rollouts, Prometheus, Grafana, and ReleaseGuard dashboards.
# Usage: .\scripts\setup-cluster.ps1
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root

# Refresh PATH in case winget just installed kind/helm
$env:Path = [System.Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [System.Environment]::GetEnvironmentVariable('Path', 'User')

foreach ($tool in @('docker', 'kind', 'helm', 'kubectl')) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        throw "Required tool '$tool' not found on PATH."
    }
}

Write-Host '==> Checking Docker daemon...' -ForegroundColor Cyan
docker info --format '{{.ServerVersion}}' | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw 'Docker daemon is not running. Start Docker Desktop and re-run this script.'
}

$existing = kind get clusters 2>$null
if ($existing -notcontains 'releaseguard') {
    Write-Host '==> Creating kind cluster "releaseguard"...' -ForegroundColor Cyan
    kind create cluster --config "$Root\infra\kind-config.yaml" --wait 120s
    if ($LASTEXITCODE -ne 0) { throw 'Failed to create kind cluster.' }
} else {
    Write-Host '==> kind cluster "releaseguard" already exists; reusing.' -ForegroundColor Yellow
}

kubectl config use-context kind-releaseguard | Out-Null

Write-Host '==> Creating namespaces...' -ForegroundColor Cyan
foreach ($ns in @('argocd', 'argo-rollouts', 'monitoring', 'checkout')) {
    kubectl create namespace $ns --dry-run=client -o yaml | kubectl apply -f -
    if ($LASTEXITCODE -ne 0) { throw "Failed to create namespace $ns." }
}

Write-Host '==> Adding/updating Helm repositories...' -ForegroundColor Cyan
helm repo add argo https://argoproj.github.io/argo-helm --force-update | Out-Null
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update | Out-Null
helm repo update | Out-Null

Write-Host '==> Installing Argo CD...' -ForegroundColor Cyan
helm upgrade --install argocd argo/argo-cd `
    --namespace argocd `
    --version 10.20.13 `
    -f "$Root\infra\helm-values\argocd-values.yaml" `
    --wait --timeout 5m
if ($LASTEXITCODE -ne 0) { throw 'Failed to install Argo CD.' }

Write-Host '==> Installing Argo Rollouts...' -ForegroundColor Cyan
helm upgrade --install argo-rollouts argo/argo-rollouts `
    --namespace argo-rollouts `
    --version 2.44.2 `
    --set dashboard.enabled=false `
    --set controller.replicas=1 `
    --wait --timeout 3m
if ($LASTEXITCODE -ne 0) { throw 'Failed to install Argo Rollouts.' }

Write-Host '==> Installing kube-prometheus-stack (Prometheus + Grafana + Alertmanager)...' -ForegroundColor Cyan
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack `
    --namespace monitoring `
    --version 96.9.4 `
    -f "$Root\infra\helm-values\prometheus-values.yaml" `
    --wait --timeout 8m
if ($LASTEXITCODE -ne 0) { throw 'Failed to install kube-prometheus-stack.' }

Write-Host '==> Loading Grafana dashboard ConfigMap & PrometheusRules...' -ForegroundColor Cyan
kubectl create configmap releaseguard-dashboard `
    --namespace monitoring `
    --from-file=releaseguard-checkout-api.json="$Root\monitoring\grafana-dashboard.json" `
    --dry-run=client -o yaml | kubectl apply -f -
kubectl label configmap releaseguard-dashboard --namespace monitoring grafana_dashboard=1 --overwrite | Out-Null
kubectl apply -f "$Root\monitoring\prometheus-rules.yaml"

Write-Host '==> Building and loading checkout-api:v1.0.0 into kind...' -ForegroundColor Cyan
docker build -t checkout-api:v1.0.0 "$Root\app"
if ($LASTEXITCODE -ne 0) { throw 'Docker build failed.' }
kind load docker-image checkout-api:v1.0.0 --name releaseguard
if ($LASTEXITCODE -ne 0) { throw 'kind load failed.' }

Write-Host '==> Deploying local Kustomize overlay...' -ForegroundColor Cyan
kubectl apply -k "$Root\gitops\overlays\local"
if ($LASTEXITCODE -ne 0) { throw 'Failed to apply gitops/overlays/local.' }

Write-Host '==> Waiting for checkout-api Rollout to become Healthy...' -ForegroundColor Cyan
for ($i = 0; $i -lt 30; $i++) {
    $podCount = (kubectl get pods -l app=checkout-api -n checkout --no-headers 2>$null | Measure-Object).Count
    if ($podCount -ge 5) { break }
    Start-Sleep -Seconds 2
}
kubectl wait --for=condition=Ready pod -l app=checkout-api -n checkout --timeout=180s
if ($LASTEXITCODE -ne 0) {
    kubectl get pods -n checkout
    throw 'Rollout checkout-api did not become ready in time.'
}

Write-Host "`nCluster ready! Useful local UI commands:" -ForegroundColor Green
Write-Host '  Grafana    : kubectl port-forward -n monitoring svc/kube-prometheus-stack-grafana 3000:80   (admin / admin)'
Write-Host '  Prometheus : kubectl port-forward -n monitoring svc/kube-prometheus-stack-prometheus 9090:9090'
Write-Host '  Argo CD    : kubectl port-forward -n argocd svc/argocd-server 8443:80'
Write-Host '  Argo Pass  : [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String((kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}")))'
