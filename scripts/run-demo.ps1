# End-to-end ReleaseGuard demo runner using in-cluster k6 load jobs.
# Runs: smoke -> healthy v2.0.0 canary -> NEG-4 (low traffic) -> NEG-5 (high 5xx + stable probe)
#       -> NEG-6 (high latency + stable probe) -> NEG-7 (rollback restoration) -> stress profile.
# Saves real measured metrics to results/demo-metrics.json.
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
New-Item -ItemType Directory -Force -Path "$Root\results" | Out-Null

# Load k6 scripts into a ConfigMap in checkout namespace
kubectl create configmap k6-scripts -n checkout `
    --from-file=smoke.js="$Root\loadtest\smoke.js" `
    --from-file=steady.js="$Root\loadtest\steady.js" `
    --from-file=stress.js="$Root\loadtest\stress.js" `
    --dry-run=client -o yaml | kubectl apply -f - | Out-Null

function Start-K6Pod {
    param(
        [string]$Name,
        [string]$Script,
        [string]$BaseUrl = 'http://checkout-api.checkout.svc.cluster.local:8000',
        [string]$Duration = '4m',
        [int]$Rps = 15
    )
    kubectl delete pod $Name -n checkout --ignore-not-found --wait=true | Out-Null
    $podYaml = @"
apiVersion: v1
kind: Pod
metadata:
  name: $Name
  namespace: checkout
  labels:
    app: k6-load
spec:
  restartPolicy: Never
  containers:
    - name: k6
      image: grafana/k6:0.55.0
      args: ["run", "--summary-trend-stats=avg,min,med,max,p(90),p(95),p(99)", "/scripts/$Script"]
      env:
        - name: BASE_URL
          value: "$BaseUrl"
        - name: DURATION
          value: "$Duration"
        - name: RPS
          value: "$Rps"
      volumeMounts:
        - name: scripts
          mountPath: /scripts
  volumes:
    - name: scripts
      configMap:
        name: k6-scripts
"@
    $podYaml | kubectl apply -f - | Out-Null
}

function Wait-K6Pod {
    param([string]$Name, [int]$TimeoutSec = 180)
    kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/$Name -n checkout --timeout="${TimeoutSec}s" 2>$null | Out-Null
    $logs = kubectl logs $Name -n checkout 2>&1 | Out-String
    return $logs
}

function Set-RolloutRelease {
    param(
        [string]$Version,
        [string]$ErrorRate = '0.0',
        [string]$LatencyMs = '0'
    )
    $patch = @{
        spec = @{
            template = @{
                metadata = @{
                    labels = @{
                        app = 'checkout-api'
                        version = $Version
                    }
                }
                spec = @{
                    containers = @(
                        @{
                            name = 'checkout-api'
                            env = @(
                                @{ name = 'PYTHONDONTWRITEBYTECODE'; value = '1' },
                                @{ name = 'PYTHONUNBUFFERED'; value = '1' },
                                @{ name = 'APP_VERSION'; value = $Version },
                                @{ name = 'ERROR_RATE'; value = $ErrorRate },
                                @{ name = 'LATENCY_MS'; value = $LatencyMs }
                            )
                        }
                    )
                }
            }
        }
    } | ConvertTo-Json -Depth 10 -Compress

    $tmp = [System.IO.Path]::GetTempFileName()
    Set-Content -Path $tmp -Value $patch -NoNewline -Encoding UTF8
    try {
        kubectl patch rollout checkout-api -n checkout --type=merge --patch-file $tmp | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Failed to patch rollout to $Version" }
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Wait-RolloutResult {
    param(
        [string[]]$TargetPhases,
        [int]$TimeoutSec = 300
    )
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $phase = ''
    $aborted = ''
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        $phase = kubectl get rollout checkout-api -n checkout -o jsonpath='{.status.phase}' 2>$null
        $aborted = kubectl get rollout checkout-api -n checkout -o jsonpath='{.status.abort}' 2>$null
        if ($TargetPhases -contains $phase) {
            $sw.Stop()
            return [pscustomobject]@{
                phase = $phase
                aborted = ($aborted -eq 'true')
                elapsed_sec = [math]::Round($sw.Elapsed.TotalSeconds, 1)
            }
        }
        Start-Sleep -Seconds 3
    }
    $sw.Stop()
    return [pscustomobject]@{
        phase = "TIMEOUT(last=$phase)"
        aborted = ($aborted -eq 'true')
        elapsed_sec = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    }
}

function Wait-HealthyBaseline {
    param([string]$Version = '2.0.0')
    Set-RolloutRelease -Version $Version -ErrorRate '0.0' -LatencyMs '0'
    $elapsed = 0
    while ($elapsed -lt 120) {
        $phase = kubectl get rollout checkout-api -n checkout -o jsonpath='{.status.phase}' 2>$null
        $aborted = kubectl get rollout checkout-api -n checkout -o jsonpath='{.status.abort}' 2>$null
        if ($phase -eq 'Healthy' -and $aborted -ne 'true') {
            return $true
        }
        Start-Sleep -Seconds 3
        $elapsed += 3
    }
    return $false
}

$metrics = [ordered]@{}

# 1. Smoke check on v1.0.0 baseline
Write-Host '==> [1/6] Running k6 smoke test on v1.0.0 baseline...' -ForegroundColor Cyan
Start-K6Pod -Name 'k6-smoke' -Script 'smoke.js' -Duration '15s'
$smokeLogs = Wait-K6Pod -Name 'k6-smoke' -TimeoutSec 90
$smokeLogs | Set-Content "$Root\results\k6-smoke.log" -Encoding UTF8
Write-Host ($smokeLogs | Select-String 'http_req_' | Out-String)

# 2. Verify Prometheus labels & queries
Write-Host '==> [2/6] Verifying Prometheus labels and PromQL queries...' -ForegroundColor Cyan
& "$Root\scripts\verify-labels.ps1"

# 3. Positive Scenario: Healthy v2.0.0 canary rollout (20 -> 40 -> 80 -> 100%)
Write-Host "`n==> [3/6] Healthy Canary v2.0.0 (20% -> 40% -> 80% -> 100%)..." -ForegroundColor Cyan
Start-K6Pod -Name 'k6-steady-v2' -Script 'steady.js' -Duration '5m' -Rps 15
Start-Sleep -Seconds 10
Set-RolloutRelease -Version '2.0.0' -ErrorRate '0.0' -LatencyMs '20'
$resV2 = Wait-RolloutResult -TargetPhases @('Healthy', 'Degraded') -TimeoutSec 360
# Give rollout a brief moment to settle if Healthy initially matched before reconcile
if ($resV2.elapsed_sec -lt 15) {
    Start-Sleep -Seconds 15
    $resV2 = Wait-RolloutResult -TargetPhases @('Healthy', 'Degraded') -TimeoutSec 360
}
kubectl delete pod k6-steady-v2 -n checkout --ignore-not-found | Out-Null
Write-Host "    v2.0.0 result: phase=$($resV2.phase) aborted=$($resV2.aborted) elapsed=$($resV2.elapsed_sec)s" -ForegroundColor Green
$metrics['healthy_canary_v2'] = $resV2

# 4. NEG-4: Insufficient traffic (no k6 running -> canary-min-traffic must fail closed)
Write-Host "`n==> [4/6] NEG-4: Insufficient traffic canary (v2.0.1-notraffic, NO k6)..." -ForegroundColor Cyan
Set-RolloutRelease -Version '2.0.1-notraffic' -ErrorRate '0.0' -LatencyMs '0'
Start-Sleep -Seconds 10
$resNeg4 = Wait-RolloutResult -TargetPhases @('Degraded') -TimeoutSec 180
Write-Host "    NEG-4 result: phase=$($resNeg4.phase) aborted=$($resNeg4.aborted) elapsed=$($resNeg4.elapsed_sec)s" -ForegroundColor Green
$metrics['neg4_insufficient_traffic'] = $resNeg4
Write-Host '    Restoring healthy v2.0.0...'
[void](Wait-HealthyBaseline -Version '2.0.0')

# 5. NEG-5: High error rate (35% 5xx) + NEG-8 parallel stable availability probe
Write-Host "`n==> [5/6] NEG-5 + NEG-8: Faulty error canary (v2.1.0-err, ERROR_RATE=0.35) + stable probe..." -ForegroundColor Cyan
Start-K6Pod -Name 'k6-steady-err' -Script 'steady.js' -Duration '4m' -Rps 15
Start-K6Pod -Name 'k6-stable-probe-err' -Script 'smoke.js' -BaseUrl 'http://checkout-api-stable.checkout.svc.cluster.local:8000' -Duration '2m'
Start-Sleep -Seconds 10
Set-RolloutRelease -Version '2.1.0-err' -ErrorRate '0.35' -LatencyMs '0'
Start-Sleep -Seconds 10
$resNeg5 = Wait-RolloutResult -TargetPhases @('Degraded') -TimeoutSec 180
$stableErrLogs = Wait-K6Pod -Name 'k6-stable-probe-err' -TimeoutSec 150
$stableErrLogs | Set-Content "$Root\results\k6-stable-during-neg5.log" -Encoding UTF8
kubectl delete pod k6-steady-err -n checkout --ignore-not-found | Out-Null
Write-Host "    NEG-5 result: phase=$($resNeg5.phase) aborted=$($resNeg5.aborted) elapsed=$($resNeg5.elapsed_sec)s" -ForegroundColor Green
$metrics['neg5_high_error_rate'] = $resNeg5
Write-Host '    Restoring healthy v2.0.0 (NEG-7)...'
$restoredErr = Wait-HealthyBaseline -Version '2.0.0'
$metrics['neg7_restored_after_err'] = $restoredErr

# 6. NEG-6: High latency (600ms) + NEG-8 parallel stable availability probe
Write-Host "`n==> [6/6] NEG-6 + NEG-8: Slow canary (v2.2.0-slow, LATENCY_MS=600) + stable probe..." -ForegroundColor Cyan
Start-K6Pod -Name 'k6-steady-slow' -Script 'steady.js' -Duration '4m' -Rps 15
Start-K6Pod -Name 'k6-stable-probe-slow' -Script 'smoke.js' -BaseUrl 'http://checkout-api-stable.checkout.svc.cluster.local:8000' -Duration '2m'
Start-Sleep -Seconds 10
Set-RolloutRelease -Version '2.2.0-slow' -ErrorRate '0.0' -LatencyMs '600'
Start-Sleep -Seconds 10
$resNeg6 = Wait-RolloutResult -TargetPhases @('Degraded') -TimeoutSec 180
$stableSlowLogs = Wait-K6Pod -Name 'k6-stable-probe-slow' -TimeoutSec 150
$stableSlowLogs | Set-Content "$Root\results\k6-stable-during-neg6.log" -Encoding UTF8
kubectl delete pod k6-steady-slow -n checkout --ignore-not-found | Out-Null
Write-Host "    NEG-6 result: phase=$($resNeg6.phase) aborted=$($resNeg6.aborted) elapsed=$($resNeg6.elapsed_sec)s" -ForegroundColor Green
$metrics['neg6_high_latency'] = $resNeg6
Write-Host '    Restoring healthy v2.0.0...'
$restoredSlow = Wait-HealthyBaseline -Version '2.0.0'
$metrics['neg7_restored_after_slow'] = $restoredSlow

# 7. Stress profile on healthy v2.0.0
Write-Host "`n==> [Bonus] Running k6 stress profile on healthy v2.0.0..." -ForegroundColor Cyan
Start-K6Pod -Name 'k6-stress' -Script 'stress.js' -Duration '2m'
$stressLogs = Wait-K6Pod -Name 'k6-stress' -TimeoutSec 180
$stressLogs | Set-Content "$Root\results\k6-stress.log" -Encoding UTF8
Write-Host ($stressLogs | Select-String 'http_req_' | Out-String)

$outFile = "$Root\results\demo-metrics.json"
$metrics | ConvertTo-Json -Depth 6 | Set-Content -Path $outFile -Encoding UTF8
Write-Host "`nSaved all measured demo metrics to $outFile" -ForegroundColor Green
