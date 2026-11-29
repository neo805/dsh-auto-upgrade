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
# Import Core into *this* module scope: a sibling module's import is not visible here, and a
# real upgrade failed with 'Resolve-AutoUpgradeExecutableShim' not recognized before this line.
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.ToolProbe.psm1')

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
    $schemaVersion = Get-HostProbeOptional -Object $Report -Name 'schemaVersion'
    $tools = @(Get-HostProbeOptional -Object $Report -Name 'tools')
    $probes = @(Get-HostProbeOptional -Object $Report -Name 'probes')
    if ($null -ne $schemaVersion -and [string]$schemaVersion -ne '1') {
        throw "host probe report schemaVersion '$schemaVersion' is not supported"
    }
    if ($scene -notin @('A', 'B') -or [string]::IsNullOrWhiteSpace($hostIdentity) -or [string]::IsNullOrWhiteSpace($candidateHash)) {
        throw 'host probe report lacks scene identity'
    }
    $seen = @{}
    foreach ($probe in $probes) {
        $id = [string](Get-HostProbeOptional -Object $probe -Name 'id')
        $tool = [string](Get-HostProbeOptional -Object $probe -Name 'tool')
        if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($tool)) {
            throw 'host probe report requires id and tool on every probe'
        }
        if ($seen.ContainsKey($id)) { throw "host probe report repeats probe id '$id'" }
        $seen[$id] = $true
        $hasOk = ($probe -is [System.Collections.IDictionary] -and $probe.Contains('ok')) -or
            ($probe -isnot [System.Collections.IDictionary] -and $null -ne $probe.PSObject.Properties['ok'])
        $hasError = ($probe -is [System.Collections.IDictionary] -and $probe.Contains('error')) -or
            ($probe -isnot [System.Collections.IDictionary] -and $null -ne $probe.PSObject.Properties['error'])
        if (-not $hasOk -or (Get-HostProbeOptional -Object $probe -Name 'ok') -isnot [bool]) {
            throw "host probe report probe '$id' requires a boolean ok field"
        }
        if (-not $hasError) { throw "host probe report probe '$id' requires an error field" }
    }
    return [pscustomobject]@{
        scene         = $scene
        hostIdentity  = $hostIdentity
        candidateHash = $candidateHash
        tools         = @($tools | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object)
        probes        = @($probes)
    }
}

function Get-HostProbeArguments {
    param([object]$Value)
    $arguments = Get-HostProbeOptional -Object $Value -Name 'arguments'
    if ($null -eq $arguments) { $arguments = Get-HostProbeOptional -Object $Value -Name 'request' }
    return $arguments
}

function Assert-HostProbeReportBinding {
    <#
    .SYNOPSIS  Rejects a scene report that was not produced for the immutable plan.
    #>
    param([object]$Report, [string]$Scene, [object]$SceneSpec, [object[]]$PlanProbes)
    if ([string]$Report.scene -ne $Scene) {
        throw "host probe scene $Scene returned a report for scene '$($Report.scene)'"
    }
    if ([string]$Report.hostIdentity -ne [string](Get-HostProbeOptional -Object $SceneSpec -Name 'hostIdentity')) {
        throw "host probe scene $Scene returned hostIdentity '$($Report.hostIdentity)'; the plan requires '$([string](Get-HostProbeOptional -Object $SceneSpec -Name 'hostIdentity'))'"
    }
    if ([string]$Report.candidateHash -ne [string](Get-HostProbeOptional -Object $SceneSpec -Name 'candidateHash')) {
        throw "host probe scene $Scene returned candidateHash '$($Report.candidateHash)'; the plan requires '$([string](Get-HostProbeOptional -Object $SceneSpec -Name 'candidateHash'))'"
    }
    $planIds = @{}
    foreach ($probe in $PlanProbes) {
        $planIds[[string](Get-HostProbeOptional -Object $probe -Name 'id')] = $probe
    }
    $reportIds = @{}
    foreach ($probe in @($Report.probes)) {
        $id = [string](Get-HostProbeOptional -Object $probe -Name 'id')
        if (-not $planIds.ContainsKey($id)) { throw "host probe scene $Scene returned an unplanned probe id '$id'" }
        if ($reportIds.ContainsKey($id)) { throw "host probe scene $Scene returned duplicate probe id '$id'" }
        $reportIds[$id] = $probe
        $planProbe = $planIds[$id]
        $planTool = [string](Get-HostProbeOptional -Object $planProbe -Name 'tool')
        $reportTool = [string](Get-HostProbeOptional -Object $probe -Name 'tool')
        if ($reportTool -cne $planTool) {
            throw "host probe scene $Scene probe '$id' ran tool '$reportTool' instead of '$planTool'"
        }
        $reportArguments = Get-HostProbeArguments -Value $probe
        if ($null -ne $reportArguments) {
            $planArguments = Get-HostProbeArguments -Value $planProbe
            $planText = ConvertTo-CanonicalJson -Value $planArguments
            $reportText = ConvertTo-CanonicalJson -Value $reportArguments
            if ($planText -cne $reportText) {
                throw "host probe scene $Scene probe '$id' used arguments that do not match the plan"
            }
        }
    }
    foreach ($id in $planIds.Keys) {
        if (-not $reportIds.ContainsKey($id)) { throw "host probe scene $Scene omitted planned probe id '$id'" }
    }
}

function Resolve-AutoUpgradeHostProbeExecutable {
    <#
    .SYNOPSIS  Resolve the dsh command a probe scene can actually start.
    .DESCRIPTION  A bare 'dsh' or a .ps1 shim cannot be launched by Start-Process: the npm
                  install ships dsh.cmd / dsh.exe next to dsh.ps1. Scenes must resolve the
                  same executable identity the host adapter uses, otherwise a valid command
                  fails with "%1 is not a valid Win32 application".
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$DshCommand)
    $candidate = ([string]$DshCommand).Trim()
    if ([string]::IsNullOrWhiteSpace($candidate)) { $candidate = 'dsh' }
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        return (Resolve-AutoUpgradeExecutableShim -Path (Resolve-Path -LiteralPath $candidate).Path)
    }
    $cmd = Get-Command $candidate -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $cmd -or [string]::IsNullOrWhiteSpace([string]$cmd.Source)) {
        throw "host probe dsh command not found: $DshCommand; pass the .cmd/.exe shim explicitly"
    }
    return (Resolve-AutoUpgradeExecutableShim -Path ([string]$cmd.Source))
}

function Invoke-AutoUpgradeHostProbeScene {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DshCommand,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$ProfilePath,
        [string]$ProfileName,
        [Parameter(Mandatory = $true)][string]$Scene,
        [Parameter(Mandatory = $true)][string]$HostIdentity,
        [Parameter(Mandatory = $true)][string]$CandidateHash,
        [Parameter(Mandatory = $true)][object[]]$Probes,
        [Parameter(Mandatory = $true)][string]$OutPath,
        [int]$TimeoutSeconds = 120
    )
    $resolvedProfile = [System.IO.Path]::GetFullPath($ProfilePath)
    # The plan records the profile name. Deriving it from the last path segment only works while
    # every scene path ends in a profile directory; a core-shaped path once produced
    # `--profile packageRoot` and the host never started.
    $profileName = if (-not [string]::IsNullOrWhiteSpace($ProfileName)) {
        $ProfileName
    } else {
        Split-Path -Leaf $resolvedProfile
    }
    if ([string]::IsNullOrWhiteSpace($profileName)) { throw 'host probe profile path is invalid' }
    if (Test-Path -LiteralPath $OutPath) {
        throw "host probe scene $Scene refuses a pre-existing report path: a stale report is not evidence"
    }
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
        $arguments = @('--profile', $profileName, '--patch', $overlayPath, '--port', '0', '--no-open')
        $executable = Resolve-AutoUpgradeHostProbeExecutable -DshCommand $DshCommand
        $process = Start-Process -FilePath $executable -ArgumentList $arguments -PassThru -NoNewWindow `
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

    # Validate the immutable plan before any host is contacted, so a malformed plan can
    # neither start a host nor be "repaired" from whatever the host happens to return.
    $probeArgsById = @{}
    foreach ($probe in $probes) {
        $id = [string](Get-HostProbeOptional -Object $probe -Name 'id')
        $tool = [string](Get-HostProbeOptional -Object $probe -Name 'tool')
        if ([string]::IsNullOrWhiteSpace($id)) { throw 'host A/B plan requires a non-empty probe id' }
        if ($probeArgsById.ContainsKey($id)) { throw "host A/B plan rejects duplicate probe id '$id'" }
        if ([string]::IsNullOrWhiteSpace($tool)) { throw "host A/B plan probe '$id' requires a non-empty tool name" }
        $probeArgs = Get-HostProbeArguments -Value $probe
        if ($null -eq $probeArgs -or $probeArgs -is [string] -or
            ($probeArgs -isnot [System.Collections.IDictionary] -and $probeArgs -isnot [System.Management.Automation.PSCustomObject])) {
            throw "host A/B plan probe '$id' requires an object argument payload"
        }
        $probeArgsById[$id] = $probeArgs
    }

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
            $converted = ConvertFrom-AutoUpgradeHostProbeReport -Report $report
            Assert-HostProbeReportBinding -Report $converted -Scene $scene -SceneSpec $spec -PlanProbes $probes
            $reports[$scene] = $converted
        }
        if ($reports['A'].hostIdentity -eq $reports['B'].hostIdentity) {
            throw 'host A/B scenes must have distinct hostIdentity values'
        }
        $matrixProbes = @($probes | ForEach-Object {
            [pscustomobject]@{
                id      = [string](Get-HostProbeOptional -Object $_ -Name 'id')
                tool    = [string](Get-HostProbeOptional -Object $_ -Name 'tool')
                request = $probeArgsById[[string](Get-HostProbeOptional -Object $_ -Name 'id')]
            }
        })
        $matrixPlan = [pscustomobject]@{
            sceneA               = [pscustomobject]@{ hostIdentity = [string](Get-HostProbeOptional -Object $sceneA -Name 'hostIdentity'); candidateHash = [string](Get-HostProbeOptional -Object $sceneA -Name 'candidateHash') }
            sceneB               = [pscustomobject]@{ hostIdentity = [string](Get-HostProbeOptional -Object $sceneB -Name 'hostIdentity'); candidateHash = [string](Get-HostProbeOptional -Object $sceneB -Name 'candidateHash') }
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
