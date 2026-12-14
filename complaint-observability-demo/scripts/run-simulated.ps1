<#
 * Copyright (c) 2026 Huawei Technologies Co., Ltd.
 * All Rights Reserved.
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 *    Licensed under the Apache License, Version 2.0 (the License); you may
 *    not use this file except in compliance with the License. You may obtain
 *    a copy of the License at
 *
 *         http://www.apache.org/licenses/LICENSE-2.0
 *
 *    Unless required by applicable law or agreed to in writing, software
 *    distributed under the License is distributed on an AS IS BASIS, WITHOUT
 *    WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
 *    License for the specific language governing permissions and limitations
 *    under the License.
 #>
[CmdletBinding()]
param(
    [string]$Scenario = 'complaint',
    [ValidateSet('success', 'authorization-denied', 'diagnosis-failed')]
    [string]$Case = 'success',
    [string]$RunId = "simulated-$([DateTimeOffset]::Now.ToUnixTimeMilliseconds())",
    [string]$OtelEndpoint = 'http://127.0.0.1:14317',
    [string]$WorkflowEngineVersion = '',
    [string]$ObservabilityVersion = '',
    [string]$ObservabilityIntegrationVersion = ''
)
$ErrorActionPreference = 'Stop'
if ($RunId -notmatch '^[a-zA-Z0-9._-]+$') { throw 'RunId must contain only letters, digits, dot, underscore or hyphen' }
& python -c 'import grpc, opentelemetry.proto' 2>$null
if ($LASTEXITCODE -ne 0) { throw 'Install dependencies with: python -m pip install grpcio opentelemetry-proto' }
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (Test-Path -LiteralPath (Join-Path $root "artifacts\$RunId.json")) { throw "RunId already exists: $RunId" }
$dir = Join-Path $root "target\simulated-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Force $dir | Out-Null
$port = Join-Path $dir 'port'
$finish = Join-Path $dir 'finish'
$result = Join-Path $dir 'result'
$duration = if ($Scenario -eq 'mobile-fault') { 7200 } else { 1800 }
$python = (Get-Command python -CommandType Application).Source | Select-Object -First 1
$proxyArgs = @((Join-Path $PSScriptRoot 'simulated_telemetry.py'), '--port-file', $port, '--finish-file', $finish, '--result-file', $result, '--target', $OtelEndpoint, '--run-id', $RunId, '--duration', "$duration") | ForEach-Object { '"' + $_.Replace('"', '\"') + '"' }
$proxy = Start-Process -FilePath $python -ArgumentList $proxyArgs -WindowStyle Hidden -PassThru -RedirectStandardOutput (Join-Path $dir 'stdout.log') -RedirectStandardError (Join-Path $dir 'stderr.log')
$oldScale = $env:DEMO_DURATION_SCALE
$oldLlm = $env:DEMO_LLM_DELAY_MS
$oldHistogram = $env:OTEL_EXPORTER_OTLP_METRICS_DEFAULT_HISTOGRAM_AGGREGATION
function Set-JsonProperty($Target, [string]$Name, $Value) {
    $Target | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
}
function Save-Report($Report, $Path) {
    $temporary = "$Path.simulated.tmp"
    $Report | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $temporary -Encoding utf8
    Move-Item -LiteralPath $temporary -Destination $Path -Force
}
try {
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(15)
    while (-not (Test-Path $port) -and -not $proxy.HasExited -and [DateTimeOffset]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100; $proxy.Refresh() }
    if (-not (Test-Path $port)) { throw "Simulation capture failed to start; see $dir\stderr.log" }
    $env:DEMO_DURATION_SCALE = '0'
    $env:DEMO_LLM_DELAY_MS = '0'
    $env:OTEL_EXPORTER_OTLP_METRICS_DEFAULT_HISTOGRAM_AGGREGATION = 'base2_exponential_bucket_histogram'
    $captureEndpoint = 'http://127.0.0.1:' + (Get-Content $port -Raw).Trim()
    & (Join-Path $PSScriptRoot 'run-four-jvm.ps1') -Case $Case -Scenario $Scenario -RunId $RunId -EnableTelemetry -OtelProtocol 'http/protobuf' -OtelEndpoint $captureEndpoint -WorkflowEngineVersion $WorkflowEngineVersion -ObservabilityVersion $ObservabilityVersion -ObservabilityIntegrationVersion $ObservabilityIntegrationVersion
    if ($LASTEXITCODE -ne 0) { throw "Demo verification failed: $LASTEXITCODE" }
    $reportPath = Join-Path $root "artifacts\$RunId.json"
    $report = Get-Content -LiteralPath $reportPath -Raw -Encoding utf8 | ConvertFrom-Json
    Set-JsonProperty $report 'timeMode' 'simulated'
    Set-JsonProperty $report 'isolatedMetricRunId' $RunId
    Save-Report $report $reportPath
    if (-not $report.otelFlush) { throw 'Workflow telemetry flush failed; simulation was not replayed' }
    foreach ($role in @('west', 'east', 'transport', 'waimo')) {
        $roleReport = Get-Content -LiteralPath (Join-Path $root "artifacts\$RunId.$role.json") -Raw -Encoding utf8 | ConvertFrom-Json
        if (-not $roleReport.otelFlush) { throw "Telemetry flush failed for $role; simulation was not replayed" }
    }
    New-Item -ItemType File -Path $finish | Out-Null
    if (-not $proxy.WaitForExit(120000)) { throw "Simulation replay timed out; see $dir\stderr.log" }
    if ($proxy.ExitCode -ne 0 -or -not (Test-Path $result)) { throw "Simulation replay failed; see $dir\stderr.log" }
    $resultData = Get-Content -LiteralPath $result -Raw -Encoding utf8 | ConvertFrom-Json
    Set-JsonProperty $report 'metricInstances' $resultData.metricInstances
    Save-Report $report $reportPath
    Get-Content $result -Encoding utf8
} finally {
    if (-not $proxy.HasExited) { Stop-Process -Id $proxy.Id -Force }
    if ($null -eq $oldScale) { Remove-Item Env:DEMO_DURATION_SCALE -ErrorAction SilentlyContinue } else { $env:DEMO_DURATION_SCALE = $oldScale }
    if ($null -eq $oldLlm) { Remove-Item Env:DEMO_LLM_DELAY_MS -ErrorAction SilentlyContinue } else { $env:DEMO_LLM_DELAY_MS = $oldLlm }
    if ($null -eq $oldHistogram) { Remove-Item Env:OTEL_EXPORTER_OTLP_METRICS_DEFAULT_HISTOGRAM_AGGREGATION -ErrorAction SilentlyContinue } else { $env:OTEL_EXPORTER_OTLP_METRICS_DEFAULT_HISTOGRAM_AGGREGATION = $oldHistogram }
}
