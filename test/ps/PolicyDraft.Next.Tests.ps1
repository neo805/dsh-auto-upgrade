# N9 M5: natural language is resolved by the model into a validated draft + diff;
# no free-text parser and no write to policy.yml before the user's explicit confirmation.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Policy.psm1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    Write-Host 'FAIL policy-draft-next: AutoUpgrade.Policy.psm1 does not exist (expected N9 red)' -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-policy-draft-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

try {
    $current = "schedule:`n  lightCron: '5 18 * * *'`nmode:`n  plugins: auto"
    $proposed = "schedule:`n  lightCron: '10 19 * * *'`nmode:`n  plugins: approve"
    $draft = New-AutoUpgradePolicyDraft -CurrentText $current -ProposedText $proposed
    Assert-True ([bool]$draft.ok) "policy-draft: valid proposal passes the same schema ($($draft.error))"
    Assert-True ([bool]$draft.requiresConfirmation) 'policy-draft: every mutation requires explicit user confirmation'
    $diff = @($draft.diff) -join "`n"
    Assert-Match $diff '5 18 \* \* \*' 'policy-draft: diff shows the old value'
    Assert-Match $diff '10 19 \* \* \*' 'policy-draft: diff shows the proposed value'
    Assert-Match $diff 'plugins' 'policy-draft: diff includes the mode change'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $tmp 'policy.yml'))) 'policy-draft: pure draft creates no policy.yml'

    $invalid = New-AutoUpgradePolicyDraft -CurrentText $current -ProposedText "mode:`n  core: auto"
    Assert-True (-not [bool]$invalid.ok) 'policy-draft: core:auto is refused before any write'
    Assert-Match ([string]$invalid.error) 'core.*approve|approve.*core' 'policy-draft: invalid draft explains the approval invariant'

    $unknown = New-AutoUpgradePolicyDraft -CurrentText $current -ProposedText "surprise: true"
    Assert-True (-not [bool]$unknown.ok) 'policy-draft: unknown fields fail closed instead of being silently ignored'

    $skill = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\skills\dsh-auto-upgrade\SKILL.md') -Raw
    Assert-Match $skill '自然语言.*(草案|draft)|草案.*自然语言' 'policy-skill: natural-language input is documented as a draft workflow'
    Assert-Match $skill 'diff.*(确认|批准)|(确认|批准).*diff' 'policy-skill: the user reviews the diff before policy.yml is written'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL policy-draft-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS policy-draft-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
