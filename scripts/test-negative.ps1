# Executes the 8 explicit negative tests for ReleaseGuard fail-closed progressive delivery.
# Usage: .\scripts\test-negative.ps1
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
New-Item -ItemType Directory -Force -Path "$Root\results" | Out-Null
$results = @()

function Wait-AnalysisRunPhase {
    param([string]$Name, [string]$Namespace = 'checkout', [int]$TimeoutSec = 90)
    $elapsed = 0
    while ($elapsed -lt $TimeoutSec) {
        $phase = kubectl get analysisrun $Name -n $Namespace -o jsonpath='{.status.phase}' 2>$null
        if ($phase -in @('Successful', 'Failed', 'Error', 'Inconclusive')) {
            return $phase
        }
        Start-Sleep -Seconds 3
        $elapsed += 3
    }
    return 'TIMEOUT'
}

function Run-StandaloneAnalysisTest {
    param(
        [string]$TestId,
        [string]$Name,
        [string]$Yaml,
        [string[]]$ExpectedFailPhases = @('Failed', 'Error')
    )
    Write-Host "`n==> [$TestId] $Name" -ForegroundColor Cyan
    kubectl delete analysisrun $Name -n checkout --ignore-not-found | Out-Null
    $Yaml | kubectl apply -f - | Out-Null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $phase = Wait-AnalysisRunPhase -Name $Name -TimeoutSec 120
    $sw.Stop()
    $passed = $ExpectedFailPhases -contains $phase
    $status = if ($passed) { 'PASS' } else { 'FAIL' }
    Write-Host "    Result: phase=$phase elapsed=$([math]::Round($sw.Elapsed.TotalSeconds, 1))s -> $status" -ForegroundColor ($(if ($passed) { 'Green' } else { 'Red' }))
    kubectl delete analysisrun $Name -n checkout --ignore-not-found | Out-Null
    return [pscustomobject]@{
        test_id = $TestId
        name = $Name
        observed_phase = $phase
        elapsed_sec = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        passed = $passed
    }
}

# Negative Test 1: Prometheus unavailable (unreachable URL must fail closed, never pass)
$t1Yaml = @"
apiVersion: argoproj.io/v1alpha1
kind: AnalysisRun
metadata:
  name: neg-prom-unavailable
  namespace: checkout
spec:
  metrics:
    - name: unreachable-prom
      interval: 5s
      count: 2
      failureLimit: 1
      inconclusiveLimit: 1
      consecutiveErrorLimit: 2
      successCondition: len(result) == 1 && !isNaN(result[0]) && !isInf(result[0]) && result[0] >= 0.98
      failureCondition: len(result) == 0 || isNaN(result[0]) || isInf(result[0]) || result[0] < 0.98
      provider:
        prometheus:
          address: http://prometheus-does-not-exist.monitoring.svc.cluster.local:9090
          query: vector(1)
"@
$results += Run-StandaloneAnalysisTest -TestId 'NEG-1' -Name 'neg-prom-unavailable' -Yaml $t1Yaml

# Negative Test 2: Empty Prometheus result [] (non-existent canary hash)
$t2Yaml = @"
apiVersion: argoproj.io/v1alpha1
kind: AnalysisRun
metadata:
  name: neg-empty-result
  namespace: checkout
spec:
  metrics:
    - name: empty-vector
      interval: 5s
      count: 2
      failureLimit: 1
      inconclusiveLimit: 1
      consecutiveErrorLimit: 2
      successCondition: len(result) == 1 && !isNaN(result[0]) && !isInf(result[0]) && result[0] >= 0.98
      failureCondition: len(result) == 0 || isNaN(result[0]) || isInf(result[0]) || result[0] < 0.98
      provider:
        prometheus:
          address: http://kube-prometheus-stack-prometheus.monitoring.svc.cluster.local:9090
          query: sum(rate(http_requests_total{namespace="checkout",rollouts_pod_template_hash="nonexistent000"}[1m]))
"@
$results += Run-StandaloneAnalysisTest -TestId 'NEG-2' -Name 'neg-empty-result' -Yaml $t2Yaml

# Negative Test 3: NaN metric value (synthetic 0 / 0)
$t3Yaml = @"
apiVersion: argoproj.io/v1alpha1
kind: AnalysisRun
metadata:
  name: neg-nan-value
  namespace: checkout
spec:
  metrics:
    - name: nan-ratio
      interval: 5s
      count: 2
      failureLimit: 1
      inconclusiveLimit: 1
      consecutiveErrorLimit: 2
      successCondition: len(result) == 1 && !isNaN(result[0]) && !isInf(result[0]) && result[0] >= 0.98
      failureCondition: len(result) == 0 || isNaN(result[0]) || isInf(result[0]) || result[0] < 0.98
      provider:
        prometheus:
          address: http://kube-prometheus-stack-prometheus.monitoring.svc.cluster.local:9090
          query: vector(0) / vector(0)
"@
$results += Run-StandaloneAnalysisTest -TestId 'NEG-3' -Name 'neg-nan-value' -Yaml $t3Yaml

$outPath = "$Root\results\negative-analysis-tests.json"
$results | ConvertTo-Json -Depth 4 | Set-Content -Path $outPath -Encoding UTF8
Write-Host "`nSaved results to $outPath" -ForegroundColor Green

$failed = @($results | Where-Object { -not $_.passed })
if ($failed.Count -gt 0) {
    throw "$($failed.Count) negative analysis test(s) failed!"
}
Write-Host 'ALL standalone fail-closed AnalysisRun tests (NEG-1, NEG-2, NEG-3) PASSED!' -ForegroundColor Green
