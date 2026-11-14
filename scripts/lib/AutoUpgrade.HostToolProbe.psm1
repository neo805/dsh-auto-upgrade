# Real host-side tool A/B transport.
#
# A temporary `--patch` overlay inserts `dsh-auto-upgrade/host-probe` into each
# candidate host. The probe plugin calls `ctx.tools.execute` in-process and writes
# one scene report; this module joins the two scenes through the deterministic
# matrix. It is deliberately not wired into the default postcheck: a real host
# run costs a full boot per scene and must be requested explicitly.
Set-StrictMode -Version Latest

$script:ProbeId = 'auto-upgrade-host-probe'
$script:ProbeSpecifier = 'dsh-auto-upgrade/host-probe'
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.ToolProbe.psm1') -Force

function Get-HostProbeOptional {
    param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Write-HostProbeJson {
    param([string]$Path, [object]$Value)
    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    $text = $Value | ConvertTo-Json -Depth 20
    [System.IO.File]::WriteAllText($Path, $text + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}

function New-AutoUpgradeHostProbeOverlay {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path, [string]$PackageSpecifier = $script:ProbeSpecifier)
    if ([string]::IsNullOrWhiteSpace($PackageSpecifier) -or $PackageSpecifier -notmatch '^[@A-Za-z0-9._/-]+$') {
        throw 'host probe package specifier is invalid'
    }
    $text = @(
        '# temporary dsh-auto-upgrade host tool probe'
        '- insert:'
        "    - id: $script:ProbeId"
        "      name: '$PackageSpecifier'"
        ''
    ) -join [Environment]::NewLine
    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [System.IO.File]::WriteAllText($Path, $text, [System.Text.UTF8Encoding]::new($false))
    return $Path
}

function New-AutoUpgradeHostProbeRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Scene,
        [Parameter(Mandatory = $true)][string]$HostIdentity,
        [Parameter(Mandatory = $true)][string]$CandidateHash,
        [Parameter(Mandatory = $true)][object[]]$Probes,
        [Parameter(Mandatory = $true)][string]$OutPath,
        [int]$WaitMs = 30000,
        [int]$ProbeTimeoutMs = 30000
    )
    if ($Scene -notin @('A', 'B')) { throw 'host probe scene must be A or B' }
    if ($Probes.Count -eq 0) { throw 'host probe requires at least one probe' }
    $normalizedProbes = @()
    foreach ($probe in $Probes) {
        $id = [string](Get-HostProbeOptional -Object $probe -Name 'id')
        $tool = [string](Get-HostProbeOptional -Object $probe -Name 'tool')
        if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($tool)) {
            throw 'host probe requires id and tool on every probe'
        }
        $arguments = Get-HostProbeOptional -Object $probe -Name 'arguments'
        if ($null -eq $arguments) { $arguments = Get-HostProbeOptional -Object $probe -Name 'request' }
        if ($null -eq $arguments) { $arguments = [ordered]@{} }
        $normalizedProbes += [ordered]@{ id = $id; tool = $tool; arguments = $arguments; request = $arguments }
    }
    return [ordered]@{
        schemaVersion   = 1
        scene           = $Scene
        hostIdentity    = $HostIdentity
        candidateHash   = $CandidateHash
        outPath         = [System.IO.Path]::GetFullPath($OutPath)
        waitMs          = $WaitMs
        probeTimeoutMs  = $ProbeTimeoutMs
        probes          = @($normalizedProbes)
    }
}

function ConvertFrom-AutoUpgradeHostProbeReport {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$Report)
    $scene = [string](Get-HostProbeOptional -Object $Report -Name 'scene')
    $hostIdentity = [string](Get-HostProbeOptional -Object $Report -Name 'hostIdentity')
    $candidateHash = [string](Get-HostProbeOptional -Object $Report -Name 'candidateHash')
    $tools = @(Get-HostProbeOptional -Object $Report -Name 'tools')
    $probes = @(Get-HostProbeOptional -Object $Report -Name 'probes')
    if ($scene -notin @('A', 'B') -or [string]::IsNullOrWhiteSpace($hostIdentity) -or [string]::IsNullOrWhiteSpace($candidateHash)) {
        throw 'host probe report lacks scene identity'
    }
    return [pscustomobject]@{
        scene         = $scene
        hostIdentity  = $hostIdentity
        candidateHash = $candidateHash
        tools         = @($tools | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object)
        probes        = @($probes)
    }
}

function Invoke-AutoUpgradeHostProbeScene {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DshCommand,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$ProfilePath,
        [Parameter(Mandatory = $true)][string]$Scene,
        [Parameter(Mandatory = $true)][string]$HostIdentity,
        [Parameter(Mandatory = $true)][string]$CandidateHash,
        [Parameter(Mandatory = $true)][object[]]$Probes,
        [Parameter(Mandatory = $true)][string]$OutPath,
        [int]$TimeoutSeconds = 120
    )
    $resolvedProfile = [System.IO.Path]::GetFullPath($ProfilePath)
    $profileName = Split-Path -Leaf $resolvedProfile
    if ([string]::IsNullOrWhiteSpace($profileName)) { throw 'host probe profile path is invalid' }
    $work = Join-Path (Split-Path -Parent $OutPath) ("$Scene-work")
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $requestPath = Join-Path $work 'request.json'
    $overlayPath = Join-Path $work 'probe.patch.yml'
    $stdout = Join-Path $work 'stdout.log'
    $stderr = Join-Path $work 'stderr.log'
    New-AutoUpgradeHostProbeOverlay -Path $overlayPath | Out-Null
    $request = New-AutoUpgradeHostProbeRequest -Scene $Scene -HostIdentity $HostIdentity -CandidateHash $CandidateHash -Probes $Probes -OutPath $OutPath
    Write-HostProbeJson -Path $requestPath -Value $request

    $previous = @{
        DSH_HOME                  = $env:DSH_HOME
        DSH_PROFILE               = $env:DSH_PROFILE
        DSH_AU_HOST_PROBE_REQUEST = $env:DSH_AU_HOST_PROBE_REQUEST
    }
    $process = $null
    try {
        $env:DSH_HOME = [System.IO.Path]::GetFullPath($DshHome)
        $env:DSH_PROFILE = $profileName
        $env:DSH_AU_HOST_PROBE_REQUEST = $requestPath
        $arguments = @('--profile', $profileName, '--patch', $overlayPath, 'web', '--port', '0', '--no-open')
        $process = Start-Process -FilePath $DshCommand -ArgumentList $arguments -PassThru -NoNewWindow `
            -RedirectStandardOutput $stdout -RedirectStandardError $stderr
        $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        while ([DateTime]::UtcNow -lt $deadline) {
            if (Test-Path -LiteralPath $OutPath) { break }
            if ($process.HasExited) { break }
            Start-Sleep -Milliseconds 100
        }
        if (-not (Test-Path -LiteralPath $OutPath)) {
            $tail = if (Test-Path -LiteralPath $stderr) { (Get-Content -LiteralPath $stderr -Tail 8) -join ' ' } else { '' }
            throw "host probe scene $Scene did not produce a report: $tail"
        }
        $report = Get-Content -LiteralPath $OutPath -Raw | ConvertFrom-Json
        return ConvertFrom-AutoUpgradeHostProbeReport -Report $report
    } finally {
        if ($null -ne $process -and -not $process.HasExited) {
            try { Start-Process -FilePath 'taskkill.exe' -ArgumentList @('/PID', [string]$process.Id, '/T', '/F') -NoNewWindow -Wait | Out-Null } catch { }
        }
        foreach ($key in $previous.Keys) {
            if ($null -eq $previous[$key]) { Remove-Item -Path "Env:$key" -ErrorAction SilentlyContinue }
            else { Set-Item -Path "Env:$key" -Value $previous[$key] }
        }
    }
}

function Invoke-AutoUpgradeHostToolAb {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$Plan,
        [Parameter(Mandatory = $true)][scriptblock]$SceneRunner,
        [Parameter(Mandatory = $true)][string]$OutPath
    )
    $sceneA = Get-HostProbeOptional -Object $Plan -Name 'sceneA'
    $sceneB = Get-HostProbeOptional -Object $Plan -Name 'sceneB'
    $probes = @(Get-HostProbeOptional -Object $Plan -Name 'probes')
    if ($null -eq $sceneA -or $null -eq $sceneB -or $probes.Count -eq 0) { throw 'host A/B plan requires sceneA, sceneB and probes' }
    $temp = Join-Path ([System.IO.Path]::GetTempPath()) ("au-host-ab-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $temp | Out-Null
    try {
        $reports = @{}
        foreach ($pair in @(@('A', $sceneA), @('B', $sceneB))) {
            $scene = $pair[0]
            $spec = $pair[1]
            $reportPath = Join-Path $temp "report-$scene.json"
            $report = & $SceneRunner $scene $spec $reportPath
            if ($null -eq $report) { throw "host probe scene $scene returned no report" }
            $reports[$scene] = ConvertFrom-AutoUpgradeHostProbeReport -Report $report
        }
        $matrixProbes = @($probes | ForEach-Object {
            $probeArgs = Get-HostProbeOptional -Object $_ -Name 'arguments'
            if ($null -eq $probeArgs) { $probeArgs = Get-HostProbeOptional -Object $_ -Name 'request' }
            [pscustomobject]@{
                id      = [string](Get-HostProbeOptional -Object $_ -Name 'id')
                tool    = [string](Get-HostProbeOptional -Object $_ -Name 'tool')
                request = $probeArgs
            }
        })
        if ($reports['A'].hostIdentity -eq $reports['B'].hostIdentity) {
            throw 'host A/B scenes must have distinct hostIdentity values'
        }
        $matrixPlan = [pscustomobject]@{
            sceneA               = [pscustomobject]@{ hostIdentity = $reports['A'].hostIdentity; candidateHash = $reports['A'].candidateHash }
            sceneB               = [pscustomobject]@{ hostIdentity = $reports['B'].hostIdentity; candidateHash = $reports['B'].candidateHash }
            probes               = $matrixProbes
            durationWarningMs    = Get-HostProbeOptional -Object $Plan -Name 'durationWarningMs'
            officialAbsorptionMap = Get-HostProbeOptional -Object $Plan -Name 'officialAbsorptionMap'
        }
        $reportByHost = @{
            $reports['A'].hostIdentity = $reports['A']
            $reports['B'].hostIdentity = $reports['B']
        }
        $result = Invoke-AutoUpgradeToolAbMatrix -Plan $matrixPlan -ProbeRunner {
            param($scene, $probe)
            $report = $reportByHost[$scene.hostIdentity]
            if ($null -eq $report) { throw 'host probe scene report is missing' }
            $entry = @($report.probes | Where-Object { [string](Get-HostProbeOptional -Object $_ -Name 'id') -eq [string]$probe.id })
            if ($entry.Count -eq 0) {
                return @{ ok = $false; error = 'probe result is missing'; tools = $report.tools; result = $null; durationMs = 0 }
            }
            $item = $entry[0]
            return @{
                ok         = [bool](Get-HostProbeOptional -Object $item -Name 'ok')
                error      = [string](Get-HostProbeOptional -Object $item -Name 'error')
                tools      = $report.tools
                result     = Get-HostProbeOptional -Object $item -Name 'result'
                durationMs = [double](Get-HostProbeOptional -Object $item -Name 'durationMs')
            }
        }
        Write-HostProbeJson -Path $OutPath -Value $result
        return $result
    } finally {
        Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Export-ModuleMember -Function 'New-AutoUpgradeHostProbeOverlay', 'New-AutoUpgradeHostProbeRequest', 'ConvertFrom-AutoUpgradeHostProbeReport', 'Invoke-AutoUpgradeHostProbeScene', 'Invoke-AutoUpgradeHostToolAb'
