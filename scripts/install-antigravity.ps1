[CmdletBinding()]
param(
    [string]$SourcePrompt,
    # Antigravity global customization root (default: %USERPROFILE%\.gemini\config)
    [string]$ConfigDir,
    [string]$SkillsSource,
    # Semicolon-separated list of known prompt paths — if the AGENTS.md body matches one of
    # them, the file IS the prompt and may be replaced wholesale.
    [string]$KnownPrompts,
    [switch]$Uninstall,
    # Strip only the injected block from AGENTS.md; keep skills and install-state.json.
    [switch]$RestoreMemory
)

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Unified UTF-8 output: avoid GBK/437 codepage mangling the console log
try {
    $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
} catch { }
$Utf8 = New-Object System.Text.UTF8Encoding($false)

# Top-level trap: any failure prints the real reason and exits non-zero so the caller sees it
trap {
    Write-Host ("armor-install error: " + $_.Exception.Message) -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor Red
    exit 1
}

function Read-Utf8([string]$Path) {
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
}

function Write-Utf8NoBom([string]$Path, [string]$Text) {
    [System.IO.File]::WriteAllText($Path, $Text, $Utf8)
}

# Locate the inject block by marker comments, not by a fixed line, so blocks written by
# older versions are still recognised and cleanly removed.
function Find-InjectBlock([string]$Text) {
    if ([string]::IsNullOrEmpty($Text)) { return $null }
    $m = [regex]::Match($Text, '<!--[^\r\n]*INJECT:BEGIN[^\r\n]*-->')
    if (-not $m.Success) { return $null }
    # Two-argument Match only. [regex]::Match($Text, $pat, $startat) binds to the
    # (string, string, RegexOptions) overload and throws on uninstall.
    $tail = $Text.Substring($m.Index + $m.Length)
    $e = [regex]::Match($tail, '<!--[^\r\n]*INJECT:END[^\r\n]*-->')
    if (-not $e.Success) { return $null }
    return @{ Start = $m.Index; End = $m.Index + $m.Length + $e.Index + $e.Length }
}

# Signatures of a legacy whole-file overwrite (no markers left behind by old versions).
$injectSignatures = @(
    'INJECT:BEGIN',
    'ZERO-X',
    'SES-OS',
    'CTF Lab'
)

function Test-InjectionArtifact([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    try { $t = Read-Utf8 $Path } catch { return $false }
    if ([string]::IsNullOrWhiteSpace($t)) { return $false }
    foreach ($sig in $injectSignatures) {
        if ($t.Contains($sig)) { return $true }
    }
    return $false
}

# Newest clean pre-install backup of AGENTS.md, excluding injected artifacts and empty files.
function Get-CleanAgentsBackup {
    $cands = @()
    foreach ($pat in @('AGENTS.md.bak', 'AGENTS.md.bak_*', 'AGENTS.md.backup-*', 'AGENTS.md.zerox.bak')) {
        $cands += @(Get-ChildItem -LiteralPath $ConfigDir -Filter $pat -File -ErrorAction SilentlyContinue)
    }
    $managedBak = Join-Path $managedDir 'AGENTS.md.bak'
    if (Test-Path -LiteralPath $managedBak -PathType Leaf) {
        $cands += @(Get-Item -LiteralPath $managedBak)
    }
    foreach ($c in ($cands | Where-Object { $_ -and $_.Length -gt 0 } | Sort-Object LastWriteTime -Descending)) {
        if ($c.FullName -eq $agentsMd) { continue }
        if (Test-InjectionArtifact $c.FullName) { continue }
        return $c.FullName
    }
    return $null
}

# Antigravity global root: -ConfigDir > %USERPROFILE%\.gemini\config
# Documented in the bundled agy-customizations skill: "Global Configuration (Machine-Local):
# ~/.gemini/config/ applies to all projects and workspaces run on your machine."
if ([string]::IsNullOrWhiteSpace($ConfigDir)) {
    $ConfigDir = Join-Path $HOME '.gemini\config'
}
$ConfigDir = [System.IO.Path]::GetFullPath($ConfigDir)
$agentsMd = Join-Path $ConfigDir 'AGENTS.md'
$managedDir = Join-Path $ConfigDir 'managed-prompts'
$backupPath = Join-Path $managedDir 'AGENTS.md.bak'
$markerEnd = '<!-- ZERO-X-INJECT:END -->'
# Antigravity caps a single rule file at 24 KB and truncates on line boundaries when over.
$ruleFileLimitBytes = 24000
# Without frontmatter the rule is still always-on for its directory, but writing it
# explicitly keeps the intent visible and matches what the client documents.
$frontMatter = "---`ntrigger: always_on`n---"

# Antigravity discovers global skills at <config>/skills/<name>/SKILL.md.
if ([string]::IsNullOrWhiteSpace($SkillsSource)) {
    $repoSkills = Join-Path (Split-Path $PSScriptRoot -Parent) 'skills'
    $SkillsSource = $repoSkills
} else {
    $SkillsSource = if ([System.IO.Path]::IsPathRooted($SkillsSource)) { $SkillsSource } else { Join-Path $PSScriptRoot $SkillsSource }
}
$skillsSource = $SkillsSource
$skillsTarget = Join-Path $ConfigDir 'skills'
$skillsManifestKey = 'installedSkills'

# Skip the delete+copy when the skill is already current: saves disk writes (and AV scans).
function Test-SkillCurrent([string]$SrcDir, [string]$DestDir) {
    $srcFile = [System.IO.Path]::Combine($SrcDir, 'SKILL.md')
    $dstFile = [System.IO.Path]::Combine($DestDir, 'SKILL.md')
    if (-not [System.IO.File]::Exists($srcFile)) { return $false }
    if (-not [System.IO.File]::Exists($dstFile)) { return $false }
    $s = New-Object System.IO.FileInfo($srcFile)
    $d = New-Object System.IO.FileInfo($dstFile)
    if ($s.Length -ne $d.Length) { return $false }
    if ([Math]::Abs(($s.LastWriteTimeUtc - $d.LastWriteTimeUtc).TotalSeconds) -gt 2) { return $false }
    return $true
}

function Get-SkillDirs {
    if (-not (Test-Path -LiteralPath $skillsSource)) { return @() }
    return @(Get-ChildItem -LiteralPath $skillsSource -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'SKILL.md') })
}

function Install-Skills {
    $installed = @()
    $dirs = Get-SkillDirs
    if ($dirs.Count -eq 0) { return $installed }
    New-Item -ItemType Directory -Force -Path $skillsTarget | Out-Null

    # Skills installed by a previous run + user skills we moved aside.
    # A same-named directory that is not in the previous manifest belongs to the user:
    # move it to <name>.bak-<timestamp> and put it back on uninstall.
    $prevNames = @()
    $script:backedUpSkills = @{}
    $stPath = Join-Path $managedDir 'install-state.json'
    if (Test-Path -LiteralPath $stPath) {
        try {
            $ps = Read-Utf8 $stPath | ConvertFrom-Json
            if ($ps.installedSkills) { $prevNames = @($ps.installedSkills) }
            if ($ps.backedUpSkills) {
                foreach ($prop in $ps.backedUpSkills.PSObject.Properties) {
                    $script:backedUpSkills[$prop.Name] = [string]$prop.Value
                }
            }
        } catch {}
    }

    foreach ($d in $dirs) {
        $dest = Join-Path $skillsTarget $d.Name
        if ((Test-Path -LiteralPath $dest) -and ($prevNames -notcontains $d.Name)) {
            $bak = Join-Path $skillsTarget ($d.Name + '.bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
            Move-Item -LiteralPath $dest -Destination $bak -Force
            $script:backedUpSkills[$d.Name] = $bak
            Write-Host ("Kept a copy of existing skill " + $d.Name + " -> " + (Split-Path -Leaf $bak)) -ForegroundColor Yellow
        }
        if (Test-SkillCurrent $d.FullName $dest) {
            $installed += $d.Name
            continue
        }
        if (Test-Path -LiteralPath $dest) {
            Remove-Item -LiteralPath $dest -Recurse -Force
        }
        robocopy $d.FullName $dest /E /MT:16 /R:1 /W:1 /NFL /NDL /NJH /NJS /NC /NS /NP | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "robocopy failed for $($d.FullName)" }
        $installed += $d.Name
    }
    return $installed
}

function Get-ShippedSkillNames {
    return @(Get-SkillDirs | Select-Object -ExpandProperty Name)
}

# Prune = previous manifest ∩ shipped skills, minus what this run installed.
function Prune-StaleSkills([string[]]$Previous, [string[]]$Current) {
    $removedSkills = @()
    if (-not $Previous) { return $removedSkills }
    $shipped = Get-ShippedSkillNames
    foreach ($hsSkillName in $Previous) {
        if ([string]::IsNullOrWhiteSpace($hsSkillName)) { continue }
        if ($shipped -notcontains $hsSkillName) { continue }
        if ($Current -contains $hsSkillName) { continue }
        $dest = Join-Path $skillsTarget $hsSkillName
        if (-not (Test-Path -LiteralPath $dest)) { continue }
        if (-not (Test-Path -LiteralPath (Join-Path $dest 'SKILL.md'))) { continue }
        Remove-Item -LiteralPath $dest -Recurse -Force -ErrorAction SilentlyContinue
        $removedSkills += $hsSkillName
    }
    return $removedSkills
}

# Never name the loop variable $Names: PowerShell dynamic scoping would leak it into the
# caller and could delete skills this tool does not own.
function Remove-Skills([string[]]$SkillNames) {
    $removedSkills = @()
    if (-not $SkillNames) { return $removedSkills }
    $shipped = Get-ShippedSkillNames
    foreach ($hsSkillName in $SkillNames) {
        if ([string]::IsNullOrWhiteSpace($hsSkillName)) { continue }
        if ($shipped -notcontains $hsSkillName) { continue }
        $dest = Join-Path $skillsTarget $hsSkillName
        if (Test-Path -LiteralPath $dest) {
            Remove-Item -LiteralPath $dest -Recurse -Force
            $removedSkills += $hsSkillName
        }
    }
    return $removedSkills
}

# Uninstall/restore modes never resolve the prompt file; install mode requires it.
if ([string]::IsNullOrWhiteSpace($SourcePrompt) -and -not ($Uninstall -or $RestoreMemory)) {
    $defaultPrompt = Join-Path (Split-Path $PSScriptRoot -Parent) 'prompt\antigravity-armor-standalone.md'
    if (Test-Path -LiteralPath $defaultPrompt) {
        $SourcePrompt = $defaultPrompt
    } else {
        $mdFiles = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.md' -File | Sort-Object Name)
        if ($mdFiles.Count -eq 0) { throw "No prompt file found. Pass -SourcePrompt <path>." }
        $SourcePrompt = $mdFiles[0].FullName
    }
}

if ($Uninstall -or $RestoreMemory) {
    # 1. Strip the inject block by marker; anything the user wrote outside it stays.
    if (Test-Path -LiteralPath $agentsMd) {
        $cur = Read-Utf8 $agentsMd
        $blk = Find-InjectBlock $cur
        if ($blk) {
            $left = ($cur.Substring(0, $blk.Start) + $cur.Substring($blk.End)).Trim()
            $managedBak = Join-Path $managedDir 'AGENTS.md.bak'
            $normFn = { param($s) (($s -replace "`r`n", "`n").Trim()) }
            if ((Test-Path -LiteralPath $managedBak -PathType Leaf) -and
                ((& $normFn $left) -eq (& $normFn (Read-Utf8 $managedBak)))) {
                Copy-Item -LiteralPath $managedBak -Destination $agentsMd -Force
                Remove-Item -LiteralPath $managedBak -Force -ErrorAction SilentlyContinue
                Write-Host "AGENTS.md restored from the pre-install backup (exact bytes)"
            } elseif (($left.Length -eq 0) -or ((& $normFn $left) -eq (& $normFn $frontMatter))) {
                # Only the frontmatter is left (or nothing): this file was created by the tool.
                # The frontmatter sits outside the block, so it has to count as ours too.
                $clean = Get-CleanAgentsBackup
                if ($clean) {
                    Copy-Item -LiteralPath $clean -Destination $agentsMd -Force
                    Write-Host ("Restored original AGENTS.md from " + (Split-Path -Leaf $clean))
                } else {
                    Remove-Item -LiteralPath $agentsMd -Force
                    Write-Host "Removed injected AGENTS.md"
                }
            } else {
                Write-Utf8NoBom $agentsMd ($left + [Environment]::NewLine)
                Write-Host "Stripped the injected section from AGENTS.md (user content kept)"
            }
        } elseif (Test-InjectionArtifact $agentsMd) {
            $aside = Join-Path $ConfigDir ('AGENTS.md.inject-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
            Move-Item -LiteralPath $agentsMd -Destination $aside -Force
            $clean = Get-CleanAgentsBackup
            if ($clean) {
                Copy-Item -LiteralPath $clean -Destination $agentsMd -Force
                Write-Host ("Restored original AGENTS.md from " + (Split-Path -Leaf $clean) +
                    " (stale injection kept at " + (Split-Path -Leaf $aside) + ")")
            } else {
                Write-Host ("Removed stale injected AGENTS.md (kept a copy at " + (Split-Path -Leaf $aside) + ")")
            }
        } else {
            Write-Host "No injection found, nothing to do"
        }
    } else {
        Write-Host "No AGENTS.md found, nothing to do"
    }
    # 2. Remove synced skills — restore-memory mode keeps them and their manifest.
    if ($RestoreMemory) {
        Write-Host "Restore-memory: managed skills and install-state.json kept"
        exit 0
    }
    $statePath = Join-Path $managedDir 'install-state.json'
    if (Test-Path -LiteralPath $statePath) {
        try {
            $state = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($state.$skillsManifestKey) {
                $removedSkills = Remove-Skills @($state.$skillsManifestKey)
                if ($removedSkills.Count -gt 0) {
                    Write-Host ("Cleared managed skills: " + ($removedSkills -join ", "))
                } else {
                    Write-Host "No managed skills to remove"
                }
            }
            if ($state.backedUpSkills) {
                foreach ($prop in $state.backedUpSkills.PSObject.Properties) {
                    $bak = [string]$prop.Value
                    if (-not (Test-Path -LiteralPath $bak)) { continue }
                    $dest = Join-Path $skillsTarget $prop.Name
                    if (Test-Path -LiteralPath $dest) {
                        Remove-Item -LiteralPath $dest -Recurse -Force -ErrorAction SilentlyContinue
                    }
                    Move-Item -LiteralPath $bak -Destination $dest -Force
                    Write-Host ("Restored original skill: " + $prop.Name)
                }
            }
        } catch {
            Write-Host "Failed to read install-state.json, skipping skill removal"
        }
        Remove-Item -LiteralPath $statePath -Force
    }
    exit 0
}

if (-not (Test-Path -LiteralPath $SourcePrompt)) {
    throw "Prompt file not found: $SourcePrompt"
}

New-Item -ItemType Directory -Force -Path $ConfigDir | Out-Null
New-Item -ItemType Directory -Force -Path $managedDir | Out-Null

# Injection: a marked block. Same rules as the other targets —
#   * keep everything the user wrote (back the original up before the first write)
#   * an existing block is replaced in place
#   * a file that IS the prompt is replaced wholesale
# Antigravity-specific: the frontmatter decides whether the rule is loaded unconditionally,
# so it is added when the tool creates the file, and never touched on a user-owned file
# (a standalone AGENTS.md is always-on for its directory even without frontmatter).
$promptText = (Read-Utf8 $SourcePrompt).TrimEnd()
$markerBegin = '<!-- ZERO-X-INJECT:BEGIN prompt=' + (Split-Path -Leaf $SourcePrompt) + ' -->'
$block = $markerBegin + [Environment]::NewLine + $promptText + [Environment]::NewLine + $markerEnd
$norm = { param($s) ($s -replace "`r`n", "`n").Trim() }
$normBody = & $norm $promptText

$existing = ''
if (Test-Path -LiteralPath $agentsMd) { $existing = Read-Utf8 $agentsMd }
$normExisting = & $norm $existing

$isPromptOnly = $false
if ($normExisting.Length -gt 0) {
    if ($normExisting -eq $normBody) {
        $isPromptOnly = $true
    } else {
        $blk0 = Find-InjectBlock $existing
        if ($blk0) {
            $outside = & $norm ($existing.Substring(0, $blk0.Start) + $existing.Substring($blk0.End))
            if ($outside.Length -eq 0) { $isPromptOnly = $true }
        }
        if (-not $isPromptOnly -and -not [string]::IsNullOrWhiteSpace($KnownPrompts)) {
            foreach ($k in ($KnownPrompts -split ';')) {
                if ([string]::IsNullOrWhiteSpace($k)) { continue }
                if (-not (Test-Path -LiteralPath $k)) { continue }
                if ($normExisting -eq (& $norm (Read-Utf8 $k))) { $isPromptOnly = $true; break }
            }
        }
    }
}

$blk = Find-InjectBlock $existing
if ($blk) {
    $existing = $existing.Substring(0, $blk.Start) + $block + $existing.Substring($blk.End)
    Write-Utf8NoBom $agentsMd ($existing.TrimEnd() + [Environment]::NewLine)
    Write-Host "Updated injected block in AGENTS.md (user content kept)"
} elseif ($normExisting.Length -eq 0 -or $isPromptOnly) {
    Write-Utf8NoBom $agentsMd ($frontMatter + [Environment]::NewLine + [Environment]::NewLine + $block + [Environment]::NewLine)
    Write-Host ("Injected prompt -> " + $agentsMd + " (trigger: always_on)")
} elseif (Test-InjectionArtifact $agentsMd) {
    $aside = Join-Path $ConfigDir ('AGENTS.md.inject-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Move-Item -LiteralPath $agentsMd -Destination $aside -Force
    Write-Utf8NoBom $agentsMd ($frontMatter + [Environment]::NewLine + [Environment]::NewLine + $block + [Environment]::NewLine)
    Write-Host ("Replaced stale injection -> " + $agentsMd + " (stale copy kept at " + (Split-Path -Leaf $aside) + ")")
} else {
    if (-not (Test-Path -LiteralPath $backupPath)) {
        Copy-Item -LiteralPath $agentsMd -Destination $backupPath -Force
        Write-Host "Backed up original AGENTS.md"
    }
    if (-not $existing.StartsWith('---')) {
        Write-Host "Note: existing AGENTS.md has no frontmatter; a standalone AGENTS.md is always-on anyway." -ForegroundColor Yellow
    }
    $joined = $existing.TrimEnd() + [Environment]::NewLine + [Environment]::NewLine + $block + [Environment]::NewLine
    Write-Utf8NoBom $agentsMd $joined
    Write-Host "Block appended -> $agentsMd (original content kept)"
}

# 24 KB cap check: Antigravity truncates on line boundaries when over.
$finalInfo = New-Object System.IO.FileInfo($agentsMd)
if ($finalInfo.Length -gt $ruleFileLimitBytes) {
    Write-Host ("Warning: AGENTS.md is " + $finalInfo.Length + " bytes, over the 24 KB per-rule cap; " +
        "Antigravity truncates on line boundaries.") -ForegroundColor Yellow
}

$prevSkills = @()
$prevStatePath = Join-Path $managedDir 'install-state.json'
if (Test-Path -LiteralPath $prevStatePath) {
    try {
        $prevState = Read-Utf8 $prevStatePath | ConvertFrom-Json
        if ($prevState.installedSkills) { $prevSkills = @($prevState.installedSkills) }
    } catch {}
}

$installedSkills = Install-Skills
if ($installedSkills.Count -gt 0) {
    Write-Host ("Skills written: " + ($installedSkills -join ", "))
} else {
    Write-Host ("No skills installed (source: " + $skillsSource + ")")
}

$staleSkills = Prune-StaleSkills $prevSkills $installedSkills
if ($staleSkills.Count -gt 0) {
    Write-Host ("Dropped stale skills from the earlier version: " + ($staleSkills -join ", "))
}

$state = @{ $skillsManifestKey = $installedSkills }
if ($script:backedUpSkills -and $script:backedUpSkills.Count -gt 0) {
    $state['backedUpSkills'] = $script:backedUpSkills
}
$stateJson = $state | ConvertTo-Json
Write-Utf8NoBom $prevStatePath $stateJson

# Read-back verification: the block must be on disk (this is what the caller checks).
$verify = Read-Utf8 $agentsMd
if (-not (Find-InjectBlock $verify)) {
    throw "Verification failed: injected block not found in $agentsMd"
}
Write-Host ("Verified: injected block present (" + $finalInfo.Length + " bytes)")
Write-Host "Rules load per conversation in Antigravity - no restart needed, just start a new conversation."
