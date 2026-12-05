<#
.SYNOPSIS
    Runs the local continuous integration verification suite for docker-game-development-toolkit.
.DESCRIPTION
    Executes static analysis, hygiene, and unit verification gates locally and in CI:
    0. Gate 0: Agent & scratch file leak audit (tracked and untracked)
    1. Gate 1: PowerShell AST parse validation (*.ps1)
    2. Gate 2: Task static analysis suite (task lint: bake, hadolint, actionlint, shellcheck, editorconfig)
    3. Gate 3: Unit test suite (task test:unit)
.PARAMETER CI
    Enforces strict fail-closed CI mode (auto-enabled when $env:GITHUB_ACTIONS is set):
    verifies required tools upfront, prohibits local registry fallbacks, and emits
    GitHub Actions log groups and error annotations.
.EXAMPLE
    pwsh ./scripts/ci-local.ps1
    pwsh ./scripts/ci-local.ps1 -CI
#>
[CmdletBinding()]
param(
    [switch]$CI
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RootDir = Split-Path -Parent $ScriptDir
$IsCI = $CI.IsPresent -or (-not [string]::IsNullOrWhiteSpace($env:GITHUB_ACTIONS))
$script:InGroup = $false

$TotalTimer = [System.Diagnostics.Stopwatch]::StartNew()

function Enter-CiGate {
    param([int]$Gate, [int]$MaxGate, [string]$Title)
    $Header = "[Gate $Gate/$MaxGate] $Title"
    if ($IsCI) {
        Write-Host "::group::$Header"
        $script:InGroup = $true
    } else {
        Write-Host "`n$Header" -ForegroundColor Yellow
    }
}

function Exit-CiGate {
    if ($IsCI -and $script:InGroup) {
        Write-Host "::endgroup::"
        $script:InGroup = $false
    }
}

function Write-Pass {
    param([string]$Message, [System.Diagnostics.Stopwatch]$Timer)
    if ($Timer) {
        $elapsed = [math]::Round($Timer.Elapsed.TotalSeconds, 2)
        Write-Host "  -> [OK] $Message (${elapsed}s)" -ForegroundColor Green
    } else {
        Write-Host "  -> [OK] $Message" -ForegroundColor Green
    }
}

function Write-Fail {
    param([string]$Message)
    if ($IsCI) {
        Write-Host "::error::$Message"
    }
    Write-Host "  -> [FAIL] $Message" -ForegroundColor Red
}

function Write-CiGateSummary {
    param(
        [System.Collections.IDictionary]$Results,
        [string[]]$DegradedGates = @()
    )
    Write-Host "`nGate Summary:" -ForegroundColor Cyan
    foreach ($k in $Results.Keys) {
        $v = "$($Results[$k])".ToUpperInvariant()
        Write-Host "  [${k}: $v]"
        if ($DegradedGates -contains $k) {
            Write-Host "    -> degraded mode: lint:bake target 'gdtk-non-free' skipped (unauthenticated GHCR)" -ForegroundColor Yellow
        }
    }
}

function Get-WorkingTreeFingerprint {
    $statusLines = @(& git -c core.quotePath=false status --porcelain=v1)
    if ($LASTEXITCODE -ne 0) {
        throw "git status --porcelain=v1 exited with $LASTEXITCODE."
    }

    $stagedDiff = (& git diff --cached --no-ext-diff --binary | Out-String)
    if ($LASTEXITCODE -ne 0) {
        throw "git diff --cached exited with $LASTEXITCODE."
    }

    $dirtyPaths = @(& git -c core.quotePath=false ls-files --modified --others --exclude-standard)
    if ($LASTEXITCODE -ne 0) {
        throw "git ls-files --modified --others exited with $LASTEXITCODE."
    }

    $MaxIgnoredDepth = 5
    $MaxIgnoredFiles = 200
    $MaxHashBytes = 10485760
    $SecretFilePattern = '(^|/)(\.env($|\.(?!example$|sample$|template$))|.*\.pem$|.*\.key($|\.)|id_(rsa|ed25519|ecdsa|dsa)|.*credentials.*|\.?_?netrc$|\.npmrc$|.*private-key.*)'

    $rawIgnoredPaths = @(& git -c core.quotePath=false ls-files --others --ignored --exclude-standard)
    if ($LASTEXITCODE -ne 0) {
        throw "git ls-files --others --ignored exited with $LASTEXITCODE."
    }

    $candidateIgnored = @(
        $rawIgnoredPaths |
            Where-Object {
                -not [string]::IsNullOrWhiteSpace($_) -and
                $_ -notmatch '(^|/)\.ci-local/' -and
                $_ -notmatch $SecretFilePattern
            }
    )
    $depthFiltered = @(
        $candidateIgnored |
            Where-Object { ($_ -split '/').Count -le $MaxIgnoredDepth } |
            Sort-Object -Unique
    )
    $skippedByDepth = $candidateIgnored.Count - $depthFiltered.Count
    $ignoredPaths = @($depthFiltered | Select-Object -First $MaxIgnoredFiles)
    $skippedByCount = $depthFiltered.Count - $ignoredPaths.Count

    $cwd = (Get-Location).ProviderPath
    $allPaths = @($dirtyPaths + $ignoredPaths | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
    $largeFileCount = 0
    $fileHashes = foreach ($relPath in $allPaths) {
        $fullPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($cwd, $relPath))
        if ([System.IO.File]::Exists($fullPath)) {
            try {
                $item = [System.IO.FileInfo]::new($fullPath)
                if ($item.Length -gt $MaxHashBytes) {
                    $largeFileCount++
                    "${relPath}:LARGE:$($item.Length):$($item.LastWriteTimeUtc.Ticks)"
                } else {
                    $stream = [System.IO.File]::OpenRead($fullPath)
                    try {
                        $sha = [System.Security.Cryptography.SHA256]::Create()
                        try {
                            $hash = ([System.BitConverter]::ToString($sha.ComputeHash($stream)) -replace '-', '')
                        } finally {
                            $sha.Dispose()
                        }
                    } finally {
                        $stream.Dispose()
                    }
                    "${relPath}:$hash"
                }
            } catch {
                "${relPath}:UNREADABLE"
            }
        } else {
            "${relPath}:MISSING"
        }
    }

    if ($skippedByDepth -gt 0 -or $skippedByCount -gt 0 -or $largeFileCount -gt 0) {
        Write-Host "  -> [INFO] Fingerprint bounds applied: skipped_depth=$skippedByDepth (max_depth=$MaxIgnoredDepth), skipped_count=$skippedByCount (max_files=$MaxIgnoredFiles), size_mtime_only=$largeFileCount (>10MiB)." -ForegroundColor DarkGray
    }
    if ($IsCI -and $skippedByCount -gt 0) {
        throw "Gate 3 Failed: Ignored file count exceeded fingerprint cap ($MaxIgnoredFiles); $skippedByCount file(s) skipped in -CI mode."
    }

    return (@(
        "STATUS:"
        ($statusLines -join "`n")
        "STAGED:"
        $stagedDiff
        "FILES:"
        ($fileHashes -join "`n")
    ) -join "`n")
}

Write-Host "====================================================" -ForegroundColor Cyan
Write-Host " docker-game-development-toolkit Local CI Pipeline$(if ($IsCI) { ' [-CI Mode]' } else { '' })" -ForegroundColor Cyan
Write-Host " Root: $RootDir" -ForegroundColor Gray
Write-Host "====================================================" -ForegroundColor Cyan

$GateResults = [ordered]@{
    "gate0_agent_leaks" = "not-applicable"
    "gate1_pwsh_ast"    = "not-applicable"
    "gate2_task_lint"   = "not-applicable"
    "gate3_unit_tests"  = "not-applicable"
}
$DegradedGates = [System.Collections.Generic.List[string]]::new()

$MaxGate = 3

Push-Location $RootDir
try {
    $requiredTools = @(
        @{ Name = "git"; Hint = "Install Git and ensure 'git' is on PATH." },
        @{ Name = "task"; Hint = "Install go-task (Taskfile) and ensure 'task' is on PATH." },
        @{ Name = "docker"; Hint = "Install Docker Desktop / Engine and ensure 'docker' is on PATH." },
        @{ Name = "bash"; Hint = "Install Bash (Git Bash / WSL / GNU bash) and ensure 'bash' is on PATH." }
    )
    foreach ($tool in $requiredTools) {
        if (-not (Get-Command $tool.Name -ErrorAction SilentlyContinue)) {
            Write-Fail "Required tool '$($tool.Name)' was not found on PATH. $($tool.Hint)"
            throw "Prerequisite check failed: missing '$($tool.Name)'."
        }
    }

    # -------------------------------------------------------------
    # Gate 0: Agent & Scratch File Leak Audit
    # -------------------------------------------------------------
    Enter-CiGate 0 $MaxGate "Auditing repository for agent, CI receipt, and scratch leaks..."
    $GateResults["gate0_agent_leaks"] = "fail"
    try {
        $StepTimer = [System.Diagnostics.Stopwatch]::StartNew()
        $TrackedLeakPattern = '(^|/)(?:\.agents?/|\.gemini/|\.ai/|\.cursor/|\.claude/|\.ci-local/|(?:AGENTS|GEMINI|CLAUDE)\.md$)|^(?:scratch|docs/learnings)/'
        $UntrackedLeakPattern = '(^|/)(?:\.agents?/|\.gemini/|\.ai/|\.cursor/|\.claude/|(?:AGENTS|GEMINI|CLAUDE)\.md$)|^(?:scratch|docs/learnings)/'

        $TrackedFiles = @(& git ls-files)
        if ($LASTEXITCODE -ne 0) {
            throw "Gate 0 Failed: git ls-files exited with $LASTEXITCODE."
        }
        $TrackedLeaks = @($TrackedFiles | Where-Object { $_ -match $TrackedLeakPattern })

        $UntrackedFiles = @(& git ls-files --others --exclude-standard)
        if ($LASTEXITCODE -ne 0) {
            throw "Gate 0 Failed: git ls-files --others exited with $LASTEXITCODE."
        }
        $UntrackedLeaks = @($UntrackedFiles | Where-Object { $_ -match $UntrackedLeakPattern })

        $HasLeak = $false
        if ($TrackedLeaks.Count -gt 0) {
            Write-Fail "Tracked agent, CI receipt, or scratch files detected in git:"
            foreach ($file in $TrackedLeaks) {
                Write-Host "     * $file" -ForegroundColor Red
            }
            $HasLeak = $true
        }

        if ($UntrackedLeaks.Count -gt 0) {
            Write-Fail "Untracked agent or scratch files detected in workspace:"
            foreach ($file in $UntrackedLeaks) {
                Write-Host "     * $file" -ForegroundColor Red
            }
            $HasLeak = $true
        }

        if ($HasLeak) {
            throw "Gate 0 Failed: Agent, CI receipt, or scratch files must not be tracked or left untracked in the repository."
        }

        $GateResults["gate0_agent_leaks"] = "pass"
        Write-Pass "Agent and scratch leak audit passed." $StepTimer
    } finally {
        Exit-CiGate
    }

    # -------------------------------------------------------------
    # Gate 1: PowerShell AST Parse Validation
    # -------------------------------------------------------------
    Enter-CiGate 1 $MaxGate "Running PowerShell AST parse validation (*.ps1)..."
    $GateResults["gate1_pwsh_ast"] = "fail"
    try {
        $StepTimer = [System.Diagnostics.Stopwatch]::StartNew()
        $Ps1RelPaths = @(& git -c core.quotePath=false ls-files --cached --others --exclude-standard -- "*.ps1" | Sort-Object -Unique)
        if ($LASTEXITCODE -ne 0) {
            throw "Gate 1 Failed: git ls-files for *.ps1 exited with $LASTEXITCODE."
        }
        $Ps1Files = @(
            $Ps1RelPaths |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^\.ci-local/' } |
                ForEach-Object { Join-Path $RootDir $_ } |
                Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }
        )
        if ($Ps1Files.Count -eq 0) {
            throw "Gate 1 Failed: Expected at least one PowerShell script (*.ps1) under $RootDir."
        }

        $ParseErrors = 0
        foreach ($psPath in $Ps1Files) {
            $tokens = $null
            $errors = $null
            [System.Management.Automation.Language.Parser]::ParseFile($psPath, [ref]$tokens, [ref]$errors) | Out-Null
            if ($errors.Count -gt 0) {
                Write-Fail "Parse error in ${psPath}: $($errors | Out-String)"
                $ParseErrors++
            }
        }
        if ($ParseErrors -gt 0) {
            throw "Gate 1 Failed: $ParseErrors PowerShell script(s) failed AST parse validation."
        }

        $GateResults["gate1_pwsh_ast"] = "pass"
        Write-Pass "PowerShell AST validation passed ($($Ps1Files.Count) script(s))." $StepTimer
    } finally {
        Exit-CiGate
    }

    # -------------------------------------------------------------
    # Gate 2: Task Static Analysis Suite (task lint)
    # -------------------------------------------------------------
    Enter-CiGate 2 $MaxGate "Running static analysis suite (task lint)..."
    $GateResults["gate2_task_lint"] = "fail"
    $dotEnvPath = Join-Path $RootDir ".env"
    $hadDotEnv = Test-Path -LiteralPath $dotEnvPath -PathType Leaf
    $gate2Degraded = $false
    try {
        $StepTimer = [System.Diagnostics.Stopwatch]::StartNew()
        $prevErrorAction = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            $lintLines = @(& task lint 2>&1 | ForEach-Object {
                $line = $_.ToString()
                Write-Host $line
                $line
            })
            $lintExitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $prevErrorAction
        }

        if ($lintExitCode -ne 0) {
            $isPrivateGhcrDenied = (
                (-not $IsCI) -and
                (@($lintLines | Where-Object {
                    ($_ -match 'ghcr\.io/(?:v2/)?kidthales/aseprite') -and
                    ($_ -match '(403 Forbidden|401 Unauthorized|pull access denied|requested access to the resource is denied|unauthorized:\s*authentication required)')
                }).Count -gt 0)
            )
            if ($isPrivateGhcrDenied) {
                Write-Host "  -> [WARN] task lint:bake cannot access private ghcr.io/kidthales/aseprite without GHCR auth; verifying public gdtk bake target and remaining lint tasks (degraded coverage)..." -ForegroundColor Yellow

                & task lint:dockerfile lint:actions lint:shellcheck lint:editorconfig
                if ($LASTEXITCODE -ne 0) {
                    Write-Fail "task lint subtasks failed with exit code $LASTEXITCODE."
                    throw "Gate 2 Failed: task lint subtasks reported static analysis errors."
                }

                $tempEnvPath = $null
                try {
                    if ($hadDotEnv) {
                        $bakeEnvPath = $dotEnvPath
                    } else {
                        $tempEnvPath = [System.IO.Path]::GetTempFileName()
                        $bakeEnvPath = $tempEnvPath
                    }
                    & docker buildx bake -f $bakeEnvPath -f docker-bake.hcl --call=check gdtk
                    if ($LASTEXITCODE -ne 0) {
                        Write-Fail "docker buildx bake --call=check gdtk failed with exit code $LASTEXITCODE."
                        throw "Gate 2 Failed: public gdtk bake check failed."
                    }
                } finally {
                    if ($tempEnvPath -and (Test-Path -LiteralPath $tempEnvPath -PathType Leaf)) {
                        Remove-Item -LiteralPath $tempEnvPath -Force -ErrorAction SilentlyContinue
                    }
                }
                $gate2Degraded = $true
                $DegradedGates.Add("gate2_task_lint")
            } else {
                Write-Fail "task lint failed with exit code $lintExitCode."
                throw "Gate 2 Failed: task lint reported static analysis errors."
            }
        }

        if ($gate2Degraded) {
            $GateResults["gate2_task_lint"] = "pass-degraded"
            Write-Pass "task lint passed (degraded: lint:bake target 'gdtk-non-free' skipped due to unauthenticated private GHCR)." $StepTimer
        } else {
            $GateResults["gate2_task_lint"] = "pass"
            Write-Pass "task lint passed." $StepTimer
        }
    } finally {
        if ((-not $hadDotEnv) -and (Test-Path -LiteralPath $dotEnvPath -PathType Leaf)) {
            Remove-Item -LiteralPath $dotEnvPath -Force -ErrorAction SilentlyContinue
        }
        Exit-CiGate
    }

    # -------------------------------------------------------------
    # Gate 3: Unit Test Suite (task test:unit)
    # -------------------------------------------------------------
    Enter-CiGate 3 $MaxGate "Running unit test suite (task test:unit)..."
    $GateResults["gate3_unit_tests"] = "fail"
    try {
        $StepTimer = [System.Diagnostics.Stopwatch]::StartNew()
        $PreTestFingerprint = Get-WorkingTreeFingerprint

        & task test:unit
        if ($LASTEXITCODE -ne 0) {
            Write-Fail "task test:unit failed with exit code $LASTEXITCODE."
            throw "Gate 3 Failed: task test:unit failed."
        }

        $PostTestFingerprint = Get-WorkingTreeFingerprint
        if ($PostTestFingerprint -ne $PreTestFingerprint) {
            Write-Fail "Working tree was mutated by unit tests. Tests must remain side-effect-free."
            & git status --porcelain
            throw "Gate 3 Failed: Unit tests produced working tree side effects."
        }

        $GateResults["gate3_unit_tests"] = "pass"
        Write-Pass "Unit test suite passed with clean working tree." $StepTimer
    } finally {
        Exit-CiGate
    }

    # -------------------------------------------------------------
    # Summary
    # -------------------------------------------------------------
    Write-CiGateSummary $GateResults -DegradedGates $DegradedGates

    $TotalElapsed = [math]::Round($TotalTimer.Elapsed.TotalSeconds, 2)
    Write-Host "`n====================================================" -ForegroundColor Green
    Write-Host " All Local CI Verification Checks PASSED (${TotalElapsed}s)" -ForegroundColor Green
    Write-Host "====================================================" -ForegroundColor Cyan
} catch {
    Exit-CiGate
    Write-Fail $_.Exception.Message
    Write-CiGateSummary $GateResults -DegradedGates $DegradedGates
    Write-Host "`n====================================================" -ForegroundColor Red
    Write-Host " Local CI Verification FAILED" -ForegroundColor Red
    Write-Host "====================================================" -ForegroundColor Red
    exit 1
} finally {
    Pop-Location
}
