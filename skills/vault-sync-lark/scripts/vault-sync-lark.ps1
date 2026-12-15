# vault-sync-lark.ps1 - One-shot incremental sync: local Obsidian vault -> Feishu Drive
# Methodology: cloud-mirror-migration-lark (three-axis verification, exclusion gate, idempotent push)
# Deletion sync is OFF by default; pass -IncludeDeletes only when the user explicitly asked.
# v1.0.1 fixes (per review e2): F1 bare-name /XD (nested exclusion), F2 >20MB stage filter (delete phase
# never sees failed uploads), F3 strict robocopy gate for delete phase, F4 full-audit regex+pagination,
# F5 -IfExists parameter, F6 stop-on-failure + exit code, F7 stage cleanup correctness, F9 assertion.
# v1.0.4 (delete-phase rewrite + dual-review hardening, review R1/R2 adopted):
#   D1 push --delete-remote is UNSAFE (oversize-filtered files absent from stage are treated as
#      "absent locally" and their remote copies get deleted) -> PHASE 3 walks the remote tree
#      (files list --page-all), diffs against stage, and deletes remote-only unprotected files
#      one by one via `drive +delete --type file`.
#   D2 R1-G2/R2-1: a list response with ok=true but missing/null `files` is treated as WALK FAILURE
#      (a silently-empty subtree would otherwise masquerade every file as remote-only).
#   D3 R1-G1/R2-5: only type=='file' entries enter the deletion candidates; online docs/sheets/
#      shortcuts/unknown types are counted as SKIP_TYPE and never deleted.
#   D4 R1-G3/R2-6: mass-delete circuit breaker — if toDelete exceeds max(10, 20% of remote files)
#      and -ForceMassDelete was not passed, the delete phase aborts with zero deletions.
#   D5 R2-2: oversize protection is dual — exact rel_path match AND basename match (survives
#      rename/move of a local oversize file).
#   D6 R2-3: protected-set construction is guarded (try/catch) and cross-checked against the
#      OVERSIZE_FILTERED count before the delete phase may run.
#   D7 R2-5: pushOk now also requires summary.failed == 0.
#   D8 R1-G10: -DryRun performs the full read-only rehearsal (stage + remote walk + DELETE_PLAN).
#   D9 R1-G5: PHASE 5 records walk failures in the AUDIT line.
#   D10 R1-G11/R2-4: same-rel_path remote files accumulate multiple tokens; all are deleted.
# Known limitation (not adopted): no concurrency sentinel — do not run two syncs on the same
# FolderToken simultaneously.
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
  [switch]$DryRun,
  [switch]$ForceMassDelete
)

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$OutputEncoding = [Text.Encoding]::UTF8
$excludeDirs = @('.git','.mimosa','.obsidian','.work','.workbuddy','.video_agent','.v2c','.tmp.drivedownload','.tmp.driveupload')
$toolPattern = '(^|/)\.(git|mimosa|obsidian|work|workbuddy|video_agent|v2c|tmp\.drivedownload|tmp\.driveupload)(/|$)'
$script:Stage = $null
$script:ExitCode = 0
# reconcile state shared by PHASE 3 and PHASE 5
$script:GuardSkippedCount = 0
$script:WalkHadFailure = $false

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

function Get-Rel([string]$fullPath, [string]$root) {
  return $fullPath.Substring($root.Length).TrimStart('\').Replace('\','/')
}

# Full remote walk (BFS over folders, --page-all). Returns @{ Files = rel->token[] ; Ok = bool }
function Walk-RemoteTree([string]$rootToken) {
  $tok2rel = @{}; $tok2rel[$rootToken] = ''
  $q = New-Object System.Collections.Generic.Queue[string]; $q.Enqueue($rootToken)
  $remoteFiles = @{}   # rel_path -> [System.Collections.Generic.List[string]] of tokens
  while ($q.Count -gt 0) {
    $t = $q.Dequeue(); $rel = $tok2rel[$t]
    $r = Invoke-Lark @('drive','files','list','--as','user','--folder-token',$t,'--page-all')
    Start-Sleep -Milliseconds 250
    if (-not ($r.Json -and $r.Json.ok -eq $true -and $r.Json.data) ) {
      Fail "remote walk failed at '$rel' — delete phase aborted, nothing was deleted"
      return @{ Files = $remoteFiles; Ok = $false; Dirs = $tok2rel.Count - 1 }
    }
    if ($null -eq $r.Json.data.files) {
      Fail "remote walk returned ok but no files field at '$rel' — delete phase aborted (D2: silent-empty guard)"
      return @{ Files = $remoteFiles; Ok = $false; Dirs = $tok2rel.Count - 1 }
    }
    foreach ($f in $r.Json.data.files) {
      $childRel = if ($rel) { $rel + '/' + $f.name } else { $f.name }
      if ($f.type -eq 'folder') {
        if (-not $tok2rel.ContainsKey($f.token)) { $tok2rel[$f.token] = $childRel; $q.Enqueue($f.token) }
      } elseif ($f.type -eq 'file') {
        if (-not $remoteFiles.ContainsKey($childRel)) { $remoteFiles[$childRel] = New-Object System.Collections.Generic.List[string] }
        $remoteFiles[$childRel].Add($f.token)   # D10: same-rel files accumulate tokens
      } else {
        Write-Output ("SKIP_TYPE`t" + $childRel + "`t(type=" + $f.type + ")")   # D3: online docs etc never deleted
      }
    }
  }
  return @{ Files = $remoteFiles; Ok = $true; Dirs = $tok2rel.Count - 1 }
}

# ===== PHASE 0: preflight =====
Write-Output "=== PHASE 0 preflight ==="
if (-not (Test-Path $LarkCli)) { Fail "lark-cli not found: $LarkCli"; exit $script:ExitCode }
if (-not (Test-Path $VaultRoot)) { Fail "vault root not found: $VaultRoot"; exit $script:ExitCode }
try { $VaultRoot = (Resolve-Path $VaultRoot).ProviderPath.TrimEnd('\') } catch { Fail "vault root resolve failed"; exit $script:ExitCode }
$pf = Invoke-Lark @('drive','files','list','--as','user','--folder-token',$FolderToken,'--page-size','1')
if (-not ($pf.Json -and $pf.Json.ok -eq $true)) { Fail "folder token unreachable: $FolderToken"; exit $script:ExitCode }
Write-Output ("PREFLIGHT_OK`texists_mode={0}`tvault={1}" -f $IfExists, $VaultRoot)

if ($DryRun) {
  # D8: full read-only rehearsal — staging + oversize scan + remote walk + deletion plan; NO push/delete
  Write-Output "=== DRY RUN (read-only rehearsal) ==="
  $script:Stage = Join-Path $env:TEMP ("vault-sync-dryrun-" + [guid]::NewGuid().ToString('N').Substring(0,8))
  robocopy $VaultRoot $script:Stage /S /XJ /XD @($excludeDirs) /NFL /NDL /NJH /NJS /NP | Out-Null
  $rc = $LASTEXITCODE
  if ($rc -ge 8) { Fail "robocopy failed, exit=$rc" }
  else {
    $oversize = @(Get-ChildItem $script:Stage -Recurse -Force -File | Where-Object { $_.Length -gt ($MaxUploadMB * 1MB) })
    foreach ($f in $oversize) { Remove-Item $f.FullName -Force; Write-Output ("OVERSIZE_FILTERED`t" + $f.Name) }
    $stageFiles = (Get-ChildItem $script:Stage -Recurse -Force -File | Measure-Object).Count
    Write-Output ("STAGE_OK`tfiles={0}`toversize_filtered={1}" -f $stageFiles, $oversize.Count)
    if ($IncludeDeletes) {
      $protected = @{}; $protectedBase = @{}
      Get-ChildItem $VaultRoot -Recurse -Force -File |
        Where-Object { $_.Length -gt ($MaxUploadMB * 1MB) -and ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0 } |
        ForEach-Object { $rel = Get-Rel $_.FullName $VaultRoot; $protected[$rel] = $true; $protectedBase[$_.Name] = $true }
      $walk = Walk-RemoteTree $FolderToken
      if ($walk.Ok) {
        $localSet = @{}
        Get-ChildItem $script:Stage -Recurse -Force -File | ForEach-Object { $localSet[(Get-Rel $_.FullName $script:Stage)] = $true }
        $remoteOnly = @($walk.Files.Keys | Where-Object { -not $localSet.ContainsKey($_) })
        $guardSkipped = @($remoteOnly | Where-Object { $protected.ContainsKey($_) -or $protectedBase.ContainsKey(([IO.Path]::GetFileName($_))) })
        $toDelete = @($remoteOnly | Where-Object { -not ($protected.ContainsKey($_) -or $protectedBase.ContainsKey(([IO.Path]::GetFileName($_)))) })
        foreach ($g in $guardSkipped) { Write-Output ("DELETE_GUARD_SKIP`t" + $g) }
        foreach ($x in $toDelete) { Write-Output ("DELETE_PLAN`t" + $x) }
        $breakerLimit = [Math]::Max(10, [int]($walk.Files.Count * 0.2))
        $wouldRun = ($toDelete.Count -le $breakerLimit) -or $ForceMassDelete
        Write-Output ("DELETE_PLAN`tremote_only={0}`tguard_skipped={1}`twill_delete={2}`twould_execute={3}`tbreaker_limit={4}" -f $remoteOnly.Count, $guardSkipped.Count, $toDelete.Count, $wouldRun, $breakerLimit)
      } else { Write-Output "DRY_RUN`tremote walk failed — deletion plan unavailable" }
    } else { Write-Output "DRY_RUN`t-IncludeDeletes not set: plan = incremental push only, no deletions" }
  }
  # R3-L2: DryRun bypasses the main try/finally — clean its stage here (no %TEMP% leak)
  if (Test-Path $script:Stage) {
    Remove-Item $script:Stage -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path $script:Stage) { Write-Output "STAGE_CLEANUP_FAILED`t$script:Stage (left for manual removal)" }
    else { Write-Output "STAGE_CLEANED" }
  }
  exit $script:ExitCode
}

try {
  # ===== PHASE 1: clean staging copy (exclusion gate: BARE directory names match any depth) =====
  Write-Output "=== PHASE 1 staging ==="
  $script:Stage = Join-Path $env:TEMP ("vault-sync-stage-" + [guid]::NewGuid().ToString('N').Substring(0,8))
  robocopy $VaultRoot $script:Stage /S /XJ /XD @($excludeDirs) /NFL /NDL /NJH /NJS /NP | Out-Null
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
  $sum = $j1.summary; if (-not $sum -and $j1.data -and $j1.data.summary) { $sum = $j1.data.summary }
  # D7: push is only "ok" when the run succeeded AND no per-item failure was reported
  $pushOk = ($j1.ok -eq $true)
  if ($sum -and [int]$sum.failed -gt 0) { $pushOk = $false }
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

  # ===== PHASE 3: optional delete sync (v1.0.4: remote-walk reconcile + dual oversize guard + breaker) =====
  # R3-L1: every guard failure sets $deleteArmed=$false — the deletion loop is UNREACHABLE unless
  # protected-set construction, cross-check, remote walk AND breaker all passed. Fail() alone does
  # NOT stop execution; the armed flag is the real gate (half-delete guard).
  if ($IncludeDeletes) {
    Write-Output "=== PHASE 3 delete sync (remote walk + oversize guard) ==="
    # (a) protection: vault files > MaxUploadMB (present in VAULT, absent from STAGE by design).
    #     D6: guarded construction + cross-check vs OVERSIZE_FILTERED count.
    #     D5: dual keys — exact rel_path AND basename (protection survives local rename/move).
    $deleteArmed = $true
    $protected = @{}; $protectedBase = @{}
    try {
      Get-ChildItem $VaultRoot -Recurse -Force -File |
        Where-Object { $_.Length -gt ($MaxUploadMB * 1MB) -and ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0 } |
        Where-Object { $rel = Get-Rel $_.FullName $VaultRoot; -not ($excludeDirs | Where-Object { $rel -match ('(^|/)' + [regex]::Escape($_) + '(/|$)') }) } |
        ForEach-Object {
          $rel = Get-Rel $_.FullName $VaultRoot
          $protected[$rel] = $true
          $protectedBase[$_.Name] = $true
        }
    } catch { Fail "protected-set construction failed: $($_.Exception.Message)"; $deleteArmed = $false }
    if ($protected.Count -lt $oversize.Count) {
      Fail ("protected set ({0}) smaller than OVERSIZE_FILTERED ({1}) — delete phase disarmed" -f $protected.Count, $oversize.Count)
      $deleteArmed = $false
    }
    Write-Output ("DELETE_GUARD`tprotected_oversize={0}`tbasenames={1}`tarmed={2}" -f $protected.Count, $protectedBase.Count, $deleteArmed)
    # (b) remote full walk; ANY failure (including D2 silent-empty) aborts with zero deletions
    $walk = Walk-RemoteTree $FolderToken
    if (-not $walk.Ok) { $script:WalkHadFailure = $true; $deleteArmed = $false }
    else {
      $remoteFiles = $walk.Files
      # (c) local stage set — R4-N1: guarded construction, cross-checked vs PHASE 1 enumeration
      $localSet = @{}
      try {
        Get-ChildItem $script:Stage -Recurse -Force -File | ForEach-Object { $localSet[(Get-Rel $_.FullName $script:Stage)] = $true }
      } catch { Fail "localSet construction failed: $($_.Exception.Message)"; $deleteArmed = $false }
      $localCount = (Get-ChildItem $script:Stage -Recurse -Force -File | Measure-Object).Count
      if ($localSet.Count -ne $localCount) {
        Fail ("localSet count ({0}) != stage enumeration ({1}) — delete phase disarmed" -f $localSet.Count, $localCount)
        $deleteArmed = $false
      }
      # (d) remote-only -> dual guard (rel_path exact OR basename) -> plan
      $remoteOnly = @($remoteFiles.Keys | Where-Object { -not $localSet.ContainsKey($_) })
      $guardSkipped = @($remoteOnly | Where-Object { $protected.ContainsKey($_) -or $protectedBase.ContainsKey(([IO.Path]::GetFileName($_))) })
      $toDelete = @($remoteOnly | Where-Object { -not ($protected.ContainsKey($_) -or $protectedBase.ContainsKey(([IO.Path]::GetFileName($_)))) })
      foreach ($g in $guardSkipped) { Write-Output ("DELETE_GUARD_SKIP`t" + $g) }
      foreach ($x in ($toDelete | Select-Object -First 30)) { Write-Output ("DELETE_PLAN`t" + $x) }
      if ($toDelete.Count -gt 30) { Write-Output ("DELETE_PLAN`t... and {0} more" -f ($toDelete.Count - 30)) }
      # R3-L7: breaker counts TOKENS (actual delete operations), not deduped rel_paths
      $tokenTotal = @($toDelete | ForEach-Object { $remoteFiles[$_].Count } | Measure-Object -Sum).Sum
      $remoteTokenTotal = @($remoteFiles.Values | ForEach-Object { $_.Count } | Measure-Object -Sum).Sum
      $breakerLimit = [Math]::Max(10, [int]($remoteTokenTotal * 0.2))
      Write-Output ("DELETE_PLAN`tremote_only={0}`tguard_skipped={1}`twill_delete={2}`ttokens={3}" -f $remoteOnly.Count, $guardSkipped.Count, $toDelete.Count, $tokenTotal)
      $script:GuardSkippedCount = $guardSkipped.Count
      # (e) D4 mass-delete circuit breaker (token-based)
      if ($tokenTotal -gt $breakerLimit -and -not $ForceMassDelete) {
        Fail ("mass-delete breaker: tokens={0} exceeds limit={1} — delete phase disarmed (rerun with -ForceMassDelete to override)" -f $tokenTotal, $breakerLimit)
        $deleteArmed = $false
      }
      # (f) R3-L1: deletion loop is UNREACHABLE unless every guard passed
      if ($deleteArmed) {
        $delOk = 0; $delFail = 0
        foreach ($x in $toDelete) {
          foreach ($tk in $remoteFiles[$x]) {
            $d = Invoke-Lark @('drive','+delete','--file-token',$tk,'--type','file','--yes','--as','user')
            if ($d.Json -and $d.Json.ok -eq $true -and $d.Json.data -and $d.Json.data.deleted) {
              $delOk++; Write-Output ("DELETED`t" + $x)
            } else {
              $delFail++; Write-Output ("DELETE_FAILED`t" + $x)
            }
            Start-Sleep -Milliseconds 300
          }
        }
        if ($delFail -gt 0) { Fail ("delete phase completed with {0} failure(s)" -f $delFail) }
        Write-Output ("DELETE_SUMMARY`tdeleted_remote={0}`tfailed={1}`tguard_skipped={2}`tprotected_total={3}" -f $delOk, $delFail, $guardSkipped.Count, $protected.Count)
      } else {
        Write-Output "DELETE_ABORTED`tprotection/walk/breaker failure — nothing was deleted (half-delete guard)"
      }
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
    $audit = Walk-RemoteTree $FolderToken
    if (-not $audit.Ok) { $script:WalkHadFailure = $true }
    $fileTotal = 0
    if ($audit.Files.Values) { $fileTotal = @($audit.Files.Values | ForEach-Object { $_.Count } | Measure-Object -Sum).Sum }
    # R3-L3: list every violation path (SKILL.md promises actionable per-path output)
    $violations = @($audit.Files.Keys | Where-Object { $_ -match $toolPattern })
    foreach ($v in $violations) { Write-Output ("VIOLATION`t" + $v) }
    $toolHit = $violations.Count
    Write-Output ("AUDIT`tdirs={0}`tfiles={1}`ttool_violations={2}`twalk_failed={3}" -f $audit.Dirs, $fileTotal, $toolHit, $script:WalkHadFailure)
    $expected = $stageFiles + $script:GuardSkippedCount
    Write-Output ("COUNT_ASSERTION=" + $(if ($fileTotal -eq $stageFiles -or $fileTotal -eq $expected) { "PASS (remote=$fileTotal stage=$stageFiles guard=$($script:GuardSkippedCount))" } else { "MISMATCH remote=$fileTotal stage=$stageFiles guard=$($script:GuardSkippedCount)" }))
    Write-Output ("ABSENT_ASSERTION=" + $(if ($toolHit -eq 0) { 'PASS' } else { 'FAIL' }))
    # R4-N2: a count-axis mismatch must never exit 0 (silent PASS made the reconciliation axis useless)
    if ($toolHit -gt 0 -or -not $audit.Ok -or ($fileTotal -ne $stageFiles -and $fileTotal -ne $expected)) { $script:ExitCode = 1 }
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
