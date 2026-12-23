# Verifies Prometheus scrape labels and PromQL queries BEFORE running canary rollouts.
# Checks for: service, namespace, pod, version, rollouts_pod_template_hash, and zero duplicate scrapes.
$ErrorActionPreference = 'Stop'

$pf = Start-Process -FilePath 'kubectl' `
    -ArgumentList @('port-forward', '-n', 'monitoring', 'svc/kube-prometheus-stack-prometheus', '19090:9090') `
    -PassThru -WindowStyle Hidden

try {
    Start-Sleep -Seconds 4
    $base = 'http://127.0.0.1:19090'

    Write-Host '==> Checking scraped series for http_requests_total in namespace=checkout...' -ForegroundColor Cyan
    $match = [System.Uri]::EscapeDataString('http_requests_total{namespace="checkout"}')
    $resp = Invoke-RestMethod "$base/api/v1/series?match[]=$match"
    if ($resp.status -ne 'success') { throw "Prometheus /api/v1/series failed: $($resp | ConvertTo-Json -Compress)" }
    if ($resp.data.Count -eq 0) {
        throw 'No http_requests_total series found yet! Run k6 smoke/steady load first so counters exist.'
    }

    $required = @('service', 'namespace', 'pod', 'version', 'rollouts_pod_template_hash')
    $podServices = @{}
    foreach ($s in $resp.data) {
        foreach ($lbl in $required) {
            if (-not $s.$lbl) {
                throw "Missing required label '$lbl' in series: $($s | ConvertTo-Json -Compress)"
            }
        }
        $key = "$($s.pod)"
        if (-not $podServices.ContainsKey($key)) {
            $podServices[$key] = New-Object System.Collections.Generic.HashSet[string]
        }
        [void]$podServices[$key].Add($s.service)
    }

    foreach ($pod in $podServices.Keys) {
        if ($podServices[$pod].Count -gt 1) {
            $svcs = ($podServices[$pod] -join ', ')
            throw "Duplicate scrape detected for pod $pod across services: $svcs"
        }
    }

    $sample = $resp.data[0]
    $canaryHash = $sample.rollouts_pod_template_hash
    Write-Host "PASS: All required labels present across $($podServices.Count) pod(s); zero duplicate scrapes." -ForegroundColor Green
    Write-Host "Sample hash: $canaryHash | version: $($sample.version) | service: $($sample.service)"

    $queries = [ordered]@{
        'canary-min-traffic' = "sum(increase(http_requests_total{namespace=`"checkout`",service=`"checkout-api`",rollouts_pod_template_hash=`"$canaryHash`"}[1m]))"
        'canary-success-rate' = "1 - ((sum(rate(http_requests_total{namespace=`"checkout`",service=`"checkout-api`",rollouts_pod_template_hash=`"$canaryHash`",status=~`"5..`"}[1m])) or vector(0)) / sum(rate(http_requests_total{namespace=`"checkout`",service=`"checkout-api`",rollouts_pod_template_hash=`"$canaryHash`"}[1m])))"
        'canary-p95-latency-seconds' = "histogram_quantile(0.95, sum(rate(http_request_duration_seconds_bucket{namespace=`"checkout`",service=`"checkout-api`",rollouts_pod_template_hash=`"$canaryHash`"}[1m])) by (le))"
    }

    Write-Host "`n==> Evaluating AnalysisTemplate PromQL queries against live data:" -ForegroundColor Cyan
    foreach ($name in $queries.Keys) {
        $q = [System.Uri]::EscapeDataString($queries[$name])
        $qr = Invoke-RestMethod "$base/api/v1/query?query=$q"
        $val = if ($qr.data.result.Count -gt 0) { $qr.data.result[0].value[1] } else { '<EMPTY []>' }
        Write-Host "  $name => $val"
    }
}
finally {
    if ($pf -and -not $pf.HasExited) {
        Stop-Process -Id $pf.Id -Force -ErrorAction SilentlyContinue
    }
}
