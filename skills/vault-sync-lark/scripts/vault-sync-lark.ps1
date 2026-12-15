# vault-sync-lark.ps1 - One-shot incremental sync: local Obsidian vault -> Feishu Drive
# Methodology: cloud-mirror-migration-lark (three-axis verification, exclusion gate, idempotent push)
# Deletion sync is OFF by default; pass -IncludeDeletes only when the user explicitly asked.
# v1.0.1 fixes (per review e2): F1 bare-name /XD (nested exclusion), F2 >20MB stage filter (delete phase
# never sees failed uploads), F3 strict robocopy gate for delete phase, F4 full-audit regex+pagination,
# F5 -IfExists parameter, F6 stop-on-failure + exit code, F7 stage cleanup correctness, F9 assertion.
[CmdletBinding()]
param(
  [string]$VaultRoot = 'C:\Users\USER\ZCodeProject\Obsidian_Vault_Workbench',
  [string]$FolderToken = 'LQDhfNBOOlSIPfdQRKecFvuwnHb',
  [string]$LarkCli = "$env:USERPROFILE\.dsh\profiles\desktop\node_modules\@larksuite\cli\bin\lark-cli.exe",
  [ValidateSet('smart','skip')]
  [string]$IfExists = 'smart',
  [int]$MaxUploadMB = 20,
  [switch]$IncludeDeletes,
  [switch]$FullAudit,
  [switch]$DryRun
)

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$OutputEncoding = [Text.Encoding]::UTF8
$excludeDirs = @('.git','.mimosa','.obsidian','.work','.workbuddy','.video_agent','.v2c','.tmp.drivedownload','.tmp.driveupload')
$toolPattern = '(^|/)\.(git|mimosa|obsidian|work|workbuddy|video_agent|v2c|tmp\.drivedownload|tmp\.driveupload)(/|$)'
$script:Stage = $null
$script:ExitCode = 0

function Fail([string]$msg) { Write-Output "FAIL`t$msg"; $script:ExitCode = 1 }
function Invoke-Lark([string[]]$cliArgs) {
  $locMoved = $false
  if ($script:Stage -and (Test-Path $script:Stage)) { Push-Location $script:Stage; $locMoved = $true }
  try {
    $out = (& $LarkCli @cliArgs 2>&1) | Out-String
    $s = $out; $i = $s.IndexOf('{'); $j = $s.LastIndexOf('}')
    if ($i -ge 0 -and $j -gt $i) {
      try { return [pscustomobject]@{ Raw = $out; Json = ($s.Substring($i, $j - $i + 1) | ConvertFrom-Json) } } catch { }
    }
    return [pscustomobject]@{ Raw = $out; Json = $null }
  } finally { if ($locMoved) { Pop-Location } }
}

# ===== PHASE 0: preflight =====
Write-Output "=== PHASE 0 preflight ==="
if (-not (Test-Path $LarkCli)) { Fail "lark-cli not found: $LarkCli"; exit $script:ExitCode }
if (-not (Test-Path $VaultRoot)) { Fail "vault root not found: $VaultRoot"; exit $script:ExitCode }
$pf = Invoke-Lark @('drive','files','list','--as','user','--folder-token',$FolderToken,'--page-size','1')
if (-not ($pf.Json -and $pf.Json.ok -ne $false)) { Fail "folder token unreachable: $FolderToken"; exit $script:ExitCode }
Write-Output ("PREFLIGHT_OK`texists_mode={0}" -f $IfExists)

if ($DryRun) {
  Write-Output ("DRY_RUN: would robocopy(bare-name /XD) -> push --if-exists={0}{1} -> status{2}; no changes made." -f $IfExists, $(if($IncludeDeletes){' + delete-remote --yes'}), $(if($FullAudit){' + full-audit'}))
  exit 0
}

try {
  # ===== PHASE 1: clean staging copy (exclusion gate: BARE directory names match any depth) =====
  Write-Output "=== PHASE 1 staging ==="
  $script:Stage = Join-Path $env:TEMP ("vault-sync-stage-" + [guid]::NewGuid().ToString('N').Substring(0,8))
  robocopy $VaultRoot $script:Stage /S /XD @($excludeDirs) /NFL /NDL /NJH /NJS /NP | Out-Null
  $rc = $LASTEXITCODE
  if ($rc -ge 8) { Fail "robocopy failed, exit=$rc"; exit $script:ExitCode }
  if ($IncludeDeletes -and $rc -gt 1) { Fail "robocopy partial failure exit=$rc — refusing to enter delete phase (missing stage files would trigger remote deletion)"; exit $script:ExitCode }
  if ($rc -ge 2) { Write-Output "WARN`trobcopy exit=$rc (some files skipped) — continuing without delete phase" }
  # F2: filter >MaxUploadMB so the delete phase never sees a permanently-failed upload
  $oversize = @(Get-ChildItem $script:Stage -Recurse -Force -File | Where-Object { $_.Length -gt ($MaxUploadMB * 1MB) })
  foreach ($f in $oversize) { Remove-Item $f.FullName -Force; Write-Output ("OVERSIZE_FILTERED`t" + $f.Name) }
  $stageFiles = (Get-ChildItem $script:Stage -Recurse -Force -File | Measure-Object).Count
  $stageDirs  = (Get-ChildItem $script:Stage -Recurse -Force -Directory | Measure-Object).Count
  Write-Output ("STAGE_OK`tfiles={0}`tdirs={1}`toversize_filtered={2}" -f $stageFiles, $stageDirs, $oversize.Count)

  # ===== PHASE 2: incremental push =====
  Write-Output "=== PHASE 2 push (if-exists=$IfExists) ==="
  $p1 = Invoke-Lark @('drive','+push','--local-dir',$script:Stage,'--folder-token',$FolderToken,'--if-exists',$IfExists,'--as','user')
  $j1 = $p1.Json
  $pushOk = $false
  $sum = $j1.summary; if (-not $sum -and $j1.data -and $j1.data.summary) { $sum = $j1.data.summary }
  $pushOk = ($j1.ok -eq $true)
  if ($sum) {
    Write-Output ("PUSH_SUMMARY`tuploaded={0}`tfailed={1}`tskipped={2}`tok={3}" -f $sum.uploaded, $sum.failed, $sum.skipped, $j1.ok)
    $failedItems = @()
    if ($j1.items) { $failedItems = @($j1.items | Where-Object { $_.ok -eq $false }) }
    foreach ($it in $failedItems) { Write-Output ("FAILED_ITEM`t{0}`t{1}" -f $it.rel_path, $it.error.message) }
    if (-not $pushOk -and $p1.Raw -match 'upload_all|version') {
      Write-Output "HINT`ttenant fragility on smart/overwrite: rerun with -IfExists skip"
    }
  } else {
    Write-Output $p1.Raw.Substring(0, [Math]::Min(600, $p1.Raw.Length))
    $pushOk = ($j1.ok -eq $true)
  }
  if (-not $pushOk) { Fail "push did not fully succeed — stopping before delete/status phases (half-sync guard)"; exit $script:ExitCode }

  # ===== PHASE 3: optional delete sync =====
  if ($IncludeDeletes) {
    Write-Output "=== PHASE 3 push (delete-remote) ==="
    $p2 = Invoke-Lark @('drive','+push','--local-dir',$script:Stage,'--folder-token',$FolderToken,'--if-exists','skip','--delete-remote','--yes','--as','user')
    $j2 = $p2.Json
    if ($j2 -and $j2.summary) {
      Write-Output ("DELETE_SUMMARY`tdeleted_remote={0}`tfailed={1}`tok={2}" -f $j2.summary.deleted_remote, $j2.summary.failed, $j2.ok)
      if ($j2.ok -ne $true) { Fail "delete-remote push failed"; exit $script:ExitCode }
    } else {
      Write-Output $p2.Raw.Substring(0, [Math]::Min(400, $p2.Raw.Length)); Fail "delete phase unparseable"; exit $script:ExitCode
    }
  }

  # ===== PHASE 4: status reconciliation =====
  Write-Output "=== PHASE 4 status ==="
  $stMode = if ($FullAudit) { @() } else { @('--quick') }
  $p3 = Invoke-Lark (@('drive','+status','--local-dir',$script:Stage,'--folder-token',$FolderToken,'--as','user') + $stMode)
  $j3 = $p3.Json
  if ($j3 -and $j3.ok) {
    $d = $j3.data
    $modN = @($d.modified).Count; $newL = @($d.new_local).Count; $newR = @($d.new_remote).Count
    Write-Output ("STATUS`tmodified={0}`tnew_local={1}`tnew_remote={2}" -f $modN, $newL, $newR)
    foreach ($m in @($d.modified | Select-Object -First 10)) { Write-Output ("DIFF`tmodified`t" + $m.rel_path) }
    foreach ($m in @($d.new_local | Select-Object -First 10)) { Write-Output ("DIFF`tnew_local`t" + $m.rel_path) }
    foreach ($m in @($d.new_remote | Select-Object -First 10)) { Write-Output ("DIFF`tnew_remote`t" + $m.rel_path) }
  } else { Write-Output $p3.Raw.Substring(0, [Math]::Min(400, $p3.Raw.Length)) }

  # ===== PHASE 5: full audit (optional absent + count assertion) =====
  if ($FullAudit) {
    Write-Output "=== PHASE 5 full audit (exclusion absent + count assertion) ==="
    $tok2rel = @{}; $tok2rel[$FolderToken] = ''
    $q = New-Object System.Collections.Generic.Queue[string]; $q.Enqueue($FolderToken)
    $toolHit = 0; $fileTotal = 0
    while ($q.Count -gt 0) {
      $t = $q.Dequeue(); $rel = $tok2rel[$t]
      $r = Invoke-Lark @('drive','files','list','--as','user','--folder-token',$t,'--page-all')
      Start-Sleep -Milliseconds 250
      if ($r.Json -and $r.Json.ok -ne $false -and $r.Json.data) {
        foreach ($f in $r.Json.data.files) {
          $childRel = if ($rel) { $rel + '/' + $f.name } else { $f.name }
          if ($f.type -eq 'folder') {
            if (-not $tok2rel.ContainsKey($f.token)) { $tok2rel[$f.token] = $childRel; $q.Enqueue($f.token) }
          } else { $fileTotal++ }
          if ($childRel -match $toolPattern) { $toolHit++; Write-Output ("VIOLATION`t" + $childRel) }
        }
      }
    }
    Write-Output ("AUDIT`tdirs={0}`tfiles={1}`ttool_violations={2}" -f ($tok2rel.Count - 1), $fileTotal, $toolHit)
    Write-Output ("COUNT_ASSERTION=" + $(if ($fileTotal -eq $stageFiles) { "PASS ($($fileTotal)==$($stageFiles))" } else { "MISMATCH remote=$($fileTotal) stage=$($stageFiles)" }))
    Write-Output ("ABSENT_ASSERTION=" + $(if ($toolHit -eq 0) { 'PASS' } else { 'FAIL' }))
    if ($toolHit -gt 0) { $script:ExitCode = 1 }
  }

  Write-Output "=== SUMMARY ==="
  Write-Output ("DONE`tdone=true`tstage_files={0}`tdeletes={1}`tfullaudit={2}" -f $stageFiles, [bool]$IncludeDeletes, [bool]$FullAudit)
}
finally {
  if ($script:Stage -and (Test-Path $script:Stage)) {
    Remove-Item $script:Stage -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path $script:Stage) { Write-Output "STAGE_CLEANUP_FAILED`t$script:Stage (left for manual removal)" }
    else { Write-Output "STAGE_CLEANED" }
  }
}
exit $script:ExitCode
