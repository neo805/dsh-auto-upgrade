param(
    [Parameter(Mandatory = $true)][string]$ChildScript,
    [Parameter(Mandatory = $true)][string]$PidFile
)

# Spawn immediately after the managed parent is resumed. A child created before the
# parent is assigned to a JobObject is not retroactively added to that job later.
$child = Start-Process -FilePath ([Environment]::ProcessPath) `
    -ArgumentList @('-NoProfile', '-File', $ChildScript) -PassThru -WindowStyle Hidden
Set-Content -LiteralPath $PidFile -Value ([string]$child.Id) -Encoding ascii
Start-Sleep -Seconds 60
