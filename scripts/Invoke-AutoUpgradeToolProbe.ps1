# Deterministic tool-A/B CLI for fixture rehearsals.
#
# Fixtures describe tools/list and per-tool tools/call results for scenes A/B and share the
# report/evidence shape with the real transport. For an actual host pair use
# scripts/Invoke-AutoUpgradeHostToolProbe.ps1 -PlanPath -OutPath -TimeoutSeconds, which boots
# both scenes and executes the matrix against the live tools service.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$PlanPath,
    [Parameter(Mandatory = $true)][string]$FixtureRoot,
    [string]$OutPath,
    [switch]$FailOnVeto
)

$ErrorActionPreference = 'Stop'
$modulePath = Join-Path $PSScriptRoot 'lib\AutoUpgrade.ToolProbe.psm1'
Import-Module $modulePath -Force

function Get-ToolProbeJsonProperty {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Assert-ToolProbeRelativeName {
    param([string]$Value, [string]$Label)
    if ([string]::IsNullOrWhiteSpace($Value) -or
        $Value -match '(^|[\\/])\.\.([\\/]|$)' -or
        $Value -match '^[\\/]' -or
        $Value -match '^[A-Za-z]:' -or
        $Value -notmatch '^[A-Za-z0-9._-]+$') {
        throw "$Label must be a single relative name (letters, digits, dot, underscore, hyphen): '$Value'"
    }
}

function Read-ToolProbeFixture {
    param([string]$SceneId, [string]$Fixture)

    Assert-ToolProbeRelativeName -Value $SceneId -Label 'scene hostIdentity'
    Assert-ToolProbeRelativeName -Value $Fixture -Label 'probe fixture'
    $root = [System.IO.Path]::GetFullPath($FixtureRoot)
    $path = [System.IO.Path]::GetFullPath((Join-Path (Join-Path $root $SceneId) ($Fixture + '.json')))
    $prefix = $root.TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    if (-not $path.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "probe fixture resolves outside FixtureRoot: '$Fixture'"
    }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "probe fixture is missing: '$Fixture' in scene '$SceneId'"
    }
    try {
        return Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    } catch {
        throw "probe fixture '$Fixture' is not valid JSON: $($_.Exception.Message)"
    }
}

function Get-FixtureToolNames {
    param($Fixture)
    $names = @()
    foreach ($item in @(Get-ToolProbeJsonProperty -Object $Fixture -Name 'tools')) {
        if ($null -eq $item) { continue }
        $name = if ($item -is [string]) { [string]$item } else { [string](Get-ToolProbeJsonProperty -Object $item -Name 'name') }
        if (-not [string]::IsNullOrWhiteSpace($name)) { $names += $name }
    }
    return ,@($names)
}

function Invoke-ToolProbeFixtureRunner {
    param($Scene, $Probe)

    $fixtureName = [string](Get-ToolProbeJsonProperty -Object (Get-ToolProbeJsonProperty -Object $Probe -Name 'request') -Name 'fixture')
    $fixture = Read-ToolProbeFixture -SceneId ([string]$Scene.hostIdentity) -Fixture $fixtureName
    if ([bool](Get-ToolProbeJsonProperty -Object $fixture -Name 'parseFailure')) {
        return @{ ok = $false; tools = @(); result = $null; error = 'tools/list parse failure: fixture'; durationMs = 0 }
    }
    $tools = Get-FixtureToolNames -Fixture $fixture
    $tool = [string]$Probe.tool
    $entry = Get-ToolProbeJsonProperty -Object (Get-ToolProbeJsonProperty -Object $fixture -Name 'results') -Name $tool
    if ($null -eq $entry) {
        return @{ ok = $false; tools = $tools; result = $null; error = "fixture has no result for tool '$tool'"; durationMs = 0 }
    }
    return @{
        ok         = [bool](Get-ToolProbeJsonProperty -Object $entry -Name 'ok')
        tools      = $tools
        result     = Get-ToolProbeJsonProperty -Object $entry -Name 'result'
        error      = [string](Get-ToolProbeJsonProperty -Object $entry -Name 'error')
        durationMs = [double](Get-ToolProbeJsonProperty -Object $entry -Name 'durationMs')
    }
}

try {
    if (-not (Test-Path -LiteralPath $PlanPath -PathType Leaf)) {
        throw "plan is missing: '$PlanPath'"
    }
    if (-not (Test-Path -LiteralPath $FixtureRoot -PathType Container)) {
        throw "FixtureRoot is missing: '$FixtureRoot'"
    }
    $plan = Get-Content -LiteralPath $PlanPath -Raw | ConvertFrom-Json
    $probes = @(Get-ToolProbeJsonProperty -Object $plan -Name 'probes')
    if ($probes.Count -eq 0) { throw 'plan must contain at least one probe' }
    foreach ($probe in $probes) {
        $fixture = [string](Get-ToolProbeJsonProperty -Object (Get-ToolProbeJsonProperty -Object $probe -Name 'request') -Name 'fixture')
        Assert-ToolProbeRelativeName -Value $fixture -Label 'probe fixture'
    }
    foreach ($sceneName in @('sceneA', 'sceneB')) {
        $scene = Get-ToolProbeJsonProperty -Object $plan -Name $sceneName
        $sceneId = [string](Get-ToolProbeJsonProperty -Object $scene -Name 'hostIdentity')
        foreach ($probe in $probes) {
            $fixture = [string](Get-ToolProbeJsonProperty -Object (Get-ToolProbeJsonProperty -Object $probe -Name 'request') -Name 'fixture')
            $null = Read-ToolProbeFixture -SceneId $sceneId -Fixture $fixture
        }
    }

    $report = Invoke-AutoUpgradeToolAbMatrix -Plan $plan -ProbeRunner ${function:Invoke-ToolProbeFixtureRunner}
    $result = [ordered]@{
        schemaVersion = 1
        kind          = [string]$report.kind
        transport     = 'fixture'
        summary       = $report.summary
        probes        = @($report.probes)
    }
    $json = $result | ConvertTo-Json -Depth 20
    if (-not [string]::IsNullOrWhiteSpace($OutPath)) {
        $parent = Split-Path -Parent ([System.IO.Path]::GetFullPath($OutPath))
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
            throw "output directory is missing: '$parent'"
        }
        $tmp = Join-Path $parent ('.tool-probe-' + [guid]::NewGuid().ToString('n') + '.tmp')
        [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $tmp -Destination $OutPath -Force
    }
    Write-Output $json

    if ([bool]$report.summary.veto -and $FailOnVeto) { exit 2 }
    exit 0
} catch {
    Write-Error "tool-probe: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
}
