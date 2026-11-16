param(
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

# Deterministic successful `pnpm install` stand-in. It materialises the candidate package
# declared by the fixture manifest and records the cwd/arguments for assertions.
$cwd = (Get-Location).Path
if ($env:FAKE_PNPM_OVERLONG_LINE) {
    [Console]::Out.WriteLine('- ' + ('x' * 1048577))
    [Console]::Out.Flush()
}
if ($env:FAKE_PNPM_LOG) {
    @{ cwd = $cwd; arguments = @($Rest) } | ConvertTo-Json -Compress | Set-Content -LiteralPath $env:FAKE_PNPM_LOG -Encoding utf8
}
if ($Rest -notcontains 'install' -or $Rest -notcontains '--ignore-scripts' -or $Rest -notcontains '--prefer-offline') {
    [Console]::Error.WriteLine("unexpected arguments: $($Rest -join ' ')")
    exit 9
}
$manifestPath = Join-Path $cwd 'package.json'
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    [Console]::Error.WriteLine('candidate package.json is missing')
    exit 8
}
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
$spec = [string]$manifest.dependencies.'demo-plugin'
if ([string]::IsNullOrWhiteSpace($spec)) {
    [Console]::Error.WriteLine('demo-plugin is not declared')
    exit 7
}
$version = if ($spec -match '^\d+\.\d+\.\d+') { $Matches[0] } else { '1.1.0' }
$nodeModules = Join-Path $cwd 'node_modules'
$packageDir = Join-Path $nodeModules 'demo-plugin'
New-Item -ItemType Directory -Force -Path $packageDir | Out-Null
Set-Content -LiteralPath (Join-Path $nodeModules '.modules.yaml') -Value (@{
        nodeLinker = 'hoisted'
        virtualStoreDir = (Join-Path $nodeModules '.pnpm')
    } | ConvertTo-Json -Compress) -Encoding utf8
Set-Content -LiteralPath (Join-Path $packageDir 'package.json') -Value (@{
        name = 'demo-plugin'; version = $version
    } | ConvertTo-Json -Compress) -Encoding utf8
Set-Content -LiteralPath (Join-Path $packageDir 'index.js') -Value "module.exports = '$version'" -Encoding utf8
# Optional extra root packages: lets a test simulate pnpm hoisting an older major.
if ($env:FAKE_PNPM_ROOT_PACKAGES) {
    $extra = $env:FAKE_PNPM_ROOT_PACKAGES | ConvertFrom-Json -AsHashtable
    foreach ($name in @($extra.Keys)) {
        $dir = Join-Path $nodeModules ([string]$name)
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'package.json') -Encoding utf8 `
            -Value ([ordered]@{ name = [string]$name; version = [string]$extra[$name] } | ConvertTo-Json -Compress)
    }
}
exit 0
