# workbench-push.ps1 - Auto sync Ailis workbench to GitHub public repo (HTTPS + PAT)
# =====================================================================
# 用途：把工作平台（index.html + reports/）自动推送到 GitHub 公开仓库
#       （https://github.com/Ailis97/ailis-workbench.git），免费 GitHub Pages 公网查看。
#
# 2026-12-28 迁移到 df999 环境 + HTTPS/PAT 认证（原为 bingy 环境 + SSH key）：
#   - 仓库目录改为脚本所在目录（wb-repo），不再写死用户目录
#   - 认证由 SSH key 改为 GitHub PAT（从 automation-workspace\.gh_pat.txt 读取，或环境变量 GITHUB_PAT）
#     token 只作为 git 命令行 -c http.extraHeader 传入，**不写入 .git/config**，也不写日志
#   - 日志改写到 automation-workspace\workbench-push.log（不再放进 wb-repo，避免污染仓库）
#
# 设计目标（供 WorkBuddy 自动化直接调用，无需人工干预）：
#   1. 幂等：没有改动时跳过 commit（不报错）
#   2. 防并发：互斥锁，避免多个自动化同时 push 冲突
#   3. 绝不用 stash：只 add -> commit -> pull --rebase（失败仅警告）-> push（失败重试）
#   4. 编码守门：index.html 不合格则回滚并拒绝推送（fail-closed）
#   5. 全程日志
#
# 用法（PowerShell）：
#   .\workbench-push.ps1 -Action push    # 提交并推送（自动化默认调用）
#   .\workbench-push.ps1 -Action pull    # 从 GitHub 拉取最新

param(
    [ValidateSet("push","pull")][string]$Action = "push"
)

# --- CONFIG ---
$RepoUrl  = "https://github.com/Ailis97/ailis-workbench.git"
$RepoDir  = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($RepoDir)) { $RepoDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$ParentDir = Split-Path -Parent $RepoDir
$AutoDir   = Join-Path $ParentDir "automation-workspace"
$PatFile   = Join-Path $AutoDir ".gh_pat.txt"
$LogFile   = Join-Path $AutoDir "workbench-push.log"

function Write-Log([string]$msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Write-Output $line
    try {
        if (-not (Test-Path $AutoDir)) { New-Item -ItemType Directory -Path $AutoDir -Force | Out-Null }
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
    } catch {}
}

# --- Find git executable ---
$GitPath = $null
$pathGit = Get-Command git -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source
if ($pathGit) { $GitPath = $pathGit }

$candidates = @(
    "$env:USERPROFILE\.workbuddy\vendor\PortableGit\mingw64\bin\git.exe",
    "$env:USERPROFILE\.workbuddy\vendor\PortableGit\bin\git.exe",
    "$env:USERPROFILE\.workbuddy\binaries\PortableGit\versions\*\mingw64\bin\git.exe",
    "$env:USERPROFILE\.workbuddy\binaries\PortableGit\versions\*\bin\git.exe",
    "$env:USERPROFILE\.workbuddy\binaries\PortableGit\mingw64\bin\git.exe",
    "$env:ProgramFiles\Git\mingw64\bin\git.exe",
    "$env:ProgramFiles\Git\bin\git.exe",
    "$env:ProgramFiles\Git\cmd\git.exe",
    "${env:ProgramFiles(x86)}\Git\mingw64\bin\git.exe",
    "${env:ProgramFiles(x86)}\Git\bin\git.exe",
    "${env:ProgramFiles(x86)}\Git\cmd\git.exe"
)
foreach ($c in $candidates) {
    if ($GitPath) { break }
    $hit = Get-Item -Path $c -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
    if ($hit) { $GitPath = $hit.FullName }
}

if (-not $GitPath) {
    Write-Log "ERROR: git.exe not found."
    exit 1
}

$GitDir = Split-Path $GitPath -Parent
if ($env:PATH -notlike "*$GitDir*") { $env:PATH = "$GitDir;$env:PATH" }

# --- PAT（不落 .git/config、不写日志）---
function Get-GitHubPat {
    if ($env:GITHUB_PAT -and $env:GITHUB_PAT.Trim().Length -gt 0) { return $env:GITHUB_PAT.Trim() }
    if (Test-Path $PatFile) {
        $all = Get-Content -Path $PatFile -Raw -ErrorAction SilentlyContinue
        if ($all) { return $all.Trim() }
    }
    return $null
}

$Pat = Get-GitHubPat
if (-not $Pat) {
    Write-Log "ERROR: GitHub PAT not found. 请把 token 写入 $PatFile （单行）或设置环境变量 GITHUB_PAT。"
    exit 1
}

$AuthB64 = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes("x-access-token:$Pat"))
$GitArgs = @("-c","http.extraHeader=AUTHORIZATION: basic $AuthB64","-c","credential.helper=","-c","http.timeout=60","-c","core.quotepath=false")

function Invoke-Git([array]$Params) {
    & $GitPath @GitArgs @Params 2>&1
}

# --- 编码 / 结构守门（2026-09-18 新增，保留）----------------------------------
function Test-HtmlSanity {
    param([string]$Path, [ref]$Reason)
    if (-not (Test-Path $Path)) { $Reason.Value = "index.html 不存在"; return $false }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -eq 0) { $Reason.Value = "index.html 为空"; return $false }
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $Reason.Value = "文件头出现 UTF-8 BOM(EF BB BF)：典型「ANSI 误读 + UTF8 写回」损坏痕迹"
        return $false
    }
    $strict = New-Object System.Text.UTF8Encoding($false, $true)
    try { $text = $strict.GetString($bytes) }
    catch { $Reason.Value = "不是合法 UTF-8 字节序列：$($_.Exception.Message)"; return $false }
    if ($text.IndexOf([char]0xFFFD) -ge 0) { $Reason.Value = "含替换字符 U+FFFD：编码已损坏"; return $false }
    if ($text -notmatch '<!DOCTYPE html>') { $Reason.Value = "缺少 <!DOCTYPE html>：结构损坏或被截断"; return $false }
    $endIdx = $text.LastIndexOf('</html>')
    if ($endIdx -lt 0) { $Reason.Value = "缺少收尾 </html>：尾部被污染或被截断"; return $false }
    $tail = $text.Substring($endIdx + 7).Trim()
    if ($tail -ne "" -and $tail -notmatch '^(//|<!--)') {
        $Reason.Value = "</html> 之后残留非注释内容（可能是污染文本）：" + $tail.Substring(0, [Math]::Min(60, $tail.Length))
        return $false
    }
    if ($text -notmatch '三丰')            { $Reason.Value = "检索不到必需中文串「三丰」：疑似全文乱码"; return $false }
    $hit = 0
    foreach ($kw in @('数据时点','市场行情','日币','行业增量')) { if ($text -match [regex]::Escape($kw)) { $hit++ } }
    if ($hit -lt 2) { $Reason.Value = "必需中文串命中仅 $hit/4：疑似全文乱码"; return $false }
    return $true
}

function Assert-HtmlSanity {
    $reason = ""
    if (Test-HtmlSanity -Path "$RepoDir\index.html" -Reason ([ref]$reason)) {
        Write-Log "GUARD OK: index.html 编码/结构校验通过"
        return $true
    }
    Write-Log "GUARD FAIL: index.html 未通过校验 -> $reason"
    $badCopy = "$env:TEMP\index.html.bad-$(Get-Date -Format yyyyMMddHHmmss)"
    try {
        Copy-Item "$RepoDir\index.html" $badCopy -Force -ErrorAction Stop
        Write-Log "GUARD: 坏文件已备份到 $badCopy"
    } catch { Write-Log "GUARD: WARN 坏文件备份失败: $($_.Exception.Message)" }
    Invoke-Git -Params @("-C",$RepoDir,"checkout","HEAD","--","index.html") | Out-Null
    if ($LASTEXITCODE -eq 0) { Write-Log "GUARD: 已用 HEAD 版本回滚 index.html（防止损坏扩散到下一轮）" }
    else { Write-Log "GUARD: WARN 回滚失败（exit $LASTEXITCODE），请人工检查 index.html" }
    Write-Log "GUARD: 本轮拒绝推送（fail-closed）。请排查写入 index.html 的脚本：必须显式使用 UTF-8。"
    return $false
}

function Ensure-Repo {
    $valid = $false
    if (Test-Path "$RepoDir\.git") {
        $headFile = "$RepoDir\.git\HEAD"
        if (Test-Path $headFile) {
            $headContent = (Get-Content $headFile -Raw -ErrorAction SilentlyContinue)
            if ($headContent -match "ref:") { $valid = $true }
        }
    }
    if ($valid) {
        $currentUrl = (Invoke-Git -Params @("-C",$RepoDir,"config","--get","remote.origin.url") | Out-String).Trim()
        if ($currentUrl -and $currentUrl -ne $RepoUrl) {
            Write-Log "Switching remote from [$currentUrl] to $RepoUrl"
            Invoke-Git -Params @("-C",$RepoDir,"remote","set-url","origin",$RepoUrl) | Out-Null
        }
        $gitName = Invoke-Git -Params @("-C",$RepoDir,"config","user.name")
        if ([string]::IsNullOrWhiteSpace($gitName)) {
            Invoke-Git -Params @("-C",$RepoDir,"config","user.name","Ailis") | Out-Null
        }
        $gitEmail = Invoke-Git -Params @("-C",$RepoDir,"config","user.email")
        if ([string]::IsNullOrWhiteSpace($gitEmail)) {
            Invoke-Git -Params @("-C",$RepoDir,"config","user.email","workbuddy-sync@local") | Out-Null
        }
        $branch = (Invoke-Git -Params @("-C",$RepoDir,"rev-parse","--abbrev-ref","HEAD") | Out-String).Trim()
        if ($branch) {
            Invoke-Git -Params @("-C",$RepoDir,"branch","--set-upstream-to=origin/$branch",$branch) | Out-Null
        }
        $lockFile = "$RepoDir\.git\index.lock"
        if (Test-Path $lockFile) {
            Remove-Item $lockFile -Force -Confirm:$false -ErrorAction SilentlyContinue
            Write-Log "Cleaned stale index.lock (previous crash residue)"
        }
        return
    }
    if (Test-Path $RepoDir) {
        $backup = "$RepoDir.broken-$(Get-Date -Format yyyyMMddHHmmss)"
        try {
            Rename-Item $RepoDir $backup -Force -ErrorAction Stop
            Write-Log "Invalid repo dir moved to $backup (data preserved)"
        } catch {
            Write-Log "WARN: could not rename repo dir; will attempt in-place recovery"
        }
    }
    Write-Log "Cloning repo via HTTPS..."
    Invoke-Git -Params @("clone",$RepoUrl,$RepoDir) | Out-Null
    if (-not (Test-Path "$RepoDir\.git")) {
        Write-Log "ERROR: Clone failed. Check PAT / network / repo URL."
        exit 1
    }
    Write-Log "Clone OK."
}

# --- 互斥锁：防止与其他推送进程并发冲突 ---
$lock = New-Object System.Threading.Mutex($false, "Local\WorkbenchPushAilis")
$lockAcquired = $lock.WaitOne(120000)
if (-not $lockAcquired) {
    Write-Log "SKIP: another push in progress (lock timeout 120s). Will be picked up on next run."
    exit 0
}

try {
    Ensure-Repo

    if ($Action -eq "push") {
        if (-not (Test-Path $RepoDir)) {
            New-Item -ItemType Directory -Path $RepoDir -Force | Out-Null
            Write-Log "Created repo dir (was missing)."
        }

        $ts = Get-Date -Format "yyyy-MM-dd HH:mm"

        # --- 0. 编码/结构守门 ---
        if (-not (Assert-HtmlSanity)) {
            Write-Log "ABORT: 本轮未推送任何内容。index.html 已回滚到上一个正常版本。"
            exit 1
        }

        # --- 1. 只暂存白名单文件（绝不 add -A） ---
        Invoke-Git -Params @("-C",$RepoDir,"add","--","index.html","README.md",".gitignore","workbench-push.ps1",".github","reports/fx","reports/news","reports/industries") | Out-Null

        # --- 2. 有改动则 commit，无改动则跳过（幂等） ---
        $diff = Invoke-Git -Params @("-C",$RepoDir,"diff","--cached","--stat")
        if ($diff) {
            Invoke-Git -Params @("-C",$RepoDir,"commit","-m","workbench auto-sync $ts") | Out-Null
            Write-Log "Committed workbench changes ($ts)."
        } else {
            Write-Log "No workbench changes to commit (idempotent skip)."
        }

        # --- 3. pull --rebase：对齐远端 ---
        Invoke-Git -Params @("-C",$RepoDir,"pull","--rebase") | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Log "WARN: pull --rebase non-zero exit ($LASTEXITCODE); continuing to push attempt."
        }

        # --- 4. push，失败则 pull 重试（最多 3 次） ---
        $branch = (Invoke-Git -Params @("-C",$RepoDir,"rev-parse","--abbrev-ref","HEAD") | Out-String).Trim()
        $pushOk = $false
        for ($i = 1; $i -le 3; $i++) {
            Invoke-Git -Params @("-C",$RepoDir,"push","origin",$branch) | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $pushOk = $true
                break
            }
            Write-Log "push attempt $i failed (exit $LASTEXITCODE), pull --rebase and retry..."
            Invoke-Git -Params @("-C",$RepoDir,"pull","--rebase") | Out-Null
            Start-Sleep -Seconds 2
        }
        if ($pushOk) {
            $head = (Invoke-Git -Params @("-C",$RepoDir,"rev-parse","--short","HEAD") | Out-String).Trim()
            $remote = (Invoke-Git -Params @("-C",$RepoDir,"ls-remote","origin",$branch) | Out-String).Trim()
            $remoteSha = ($remote -split "\s+")[0]
            Write-Log "PUSH OK -> origin/$branch head=$head remote=$remoteSha"
        } else {
            Write-Log "ERROR: PUSH FAILED after 3 attempts. Check PAT and network."
            exit 1
        }
    } elseif ($Action -eq "pull") {
        Write-Log "[pull] Fetching latest workbench/ from GitHub..."
        Invoke-Git -Params @("-C",$RepoDir,"pull","--rebase") | Out-Null
        Write-Log "[pull] DONE. Open index.html in browser."
    }
}
finally {
    try { $lock.ReleaseMutex() } catch {}
}
