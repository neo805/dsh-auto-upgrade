param(
    [Parameter(Mandatory = $true)][string]$ChildScript,
    [Parameter(Mandatory = $true)][string]$PidFile
)

# Start a child, publish its PID and exit. The runner must still clean up the job.
$child = Start-Process -FilePath ([Environment]::ProcessPath) `
    -ArgumentList @('-NoProfile', '-File', $ChildScript) -PassThru -WindowStyle Hidden
Set-Content -LiteralPath $PidFile -Value ([string]$child.Id) -Encoding ascii
Start-Sleep -Milliseconds 750
exit 0
