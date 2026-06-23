# ============================================================
#  launcher.ps1 - Enhanced Launcher with Bookmarks + Fallback Search
# ============================================================

param(
    [ValidateSet('App', 'File', 'Web')]
    [string]$Mode = 'App',
    [string]$Root = $env:USERPROFILE,
    [string[]]$ExcludeDirs = @(
        '.git', '.hg', '.svn', 'node_modules', '.venv', 'venv', '__pycache__',
        '.next', '.nuxt', 'target', 'dist', 'build', '.cache', '.idea', '.vscode'
    )
)

$ErrorActionPreference = 'Stop'

# ============================================================
#  Configuration
# ============================================================
$ConfigDir  = "$env:USERPROFILE\.config\AHK_Launcher"
$ConfigFile = "$ConfigDir\launcher_ps.ini"

# 加载配置
function Load-Config {
    if (!(Test-Path -LiteralPath $ConfigFile)) {
        $default = @"
[Search]
; 默认搜索引擎，使用 {query} 作为占位符
DefaultEngine=Google
Google=https://www.google.com/search?q={query}
DuckDuckGo=https://duckduckgo.com/?q={query}
Bing=https://www.bing.com/search?q={query}

[Bookmarks]
; Browser bookmark database paths (environment variables will be expanded)
Chrome=%LOCALAPPDATA%\Google\Chrome\User Data\Default\Bookmarks
Edge=%LOCALAPPDATA%\Microsoft\Edge\User Data\Default\Bookmarks
Firefox=%APPDATA%\Mozilla\Firefox\Profiles
; Custom HTML bookmarks folder (supports .html/.htm files)
CustomHTML=%USERPROFILE%\.config\AHK_Launcher\bookmarks
"@
        New-Item -Path $ConfigDir -ItemType Directory -Force | Out-Null
        $default | Out-File -FilePath $ConfigFile -Encoding UTF8

        $bookmarkDir = Join-Path $ConfigDir 'bookmarks'
        if (!(Test-Path -LiteralPath $bookmarkDir)) {
            New-Item -Path $bookmarkDir -ItemType Directory -Force | Out-Null
        }
    }

    $config = @{
        Search = @{}
        Bookmarks = @{}
    }

    $section = ''

    foreach ($line in Get-Content -LiteralPath $ConfigFile -ErrorAction Stop) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }

        $trimmed = $line.Trim()

        # 跳过注释
        if ($trimmed.StartsWith(';') -or $trimmed.StartsWith('#')) { continue }

        # 匹配节 [Section]
        $secMatch = [regex]::Match($trimmed, '^\[(.+)\]$')
        if ($secMatch.Success) {
            $section = $secMatch.Groups[1].Value.Trim()
            continue
        }

        # 匹配 key=value
        $kvMatch = [regex]::Match($trimmed, '^([^=;]+)=(.*)$')
        if (-not $kvMatch.Success) { continue }

        $key = $kvMatch.Groups[1].Value.Trim()
        $val = $kvMatch.Groups[2].Value.Trim()

        if ([string]::IsNullOrWhiteSpace($key)) { continue }

        if ($section -eq 'Search') {
            $config.Search[$key] = $val
            continue
        }

        if ($section -eq 'Bookmarks') {
            # 展开 %VAR% 环境变量
            $expandedPath = [regex]::Replace($val, '%(\w+)%', {
                param($m)
                $varName = $m.Groups[1].Value
                $envValue = [Environment]::GetEnvironmentVariable($varName)
                if ([string]::IsNullOrWhiteSpace($envValue)) { $m.Value } else { $envValue }
            })

            $config.Bookmarks[$key] = $expandedPath
        }
    }

    # 兜底默认搜索
    if (-not $config.Search.ContainsKey('DefaultEngine')) {
        $config.Search['DefaultEngine'] = 'Google'
    }
    if (-not $config.Search.ContainsKey('Google')) {
        $config.Search['Google'] = 'https://www.google.com/search?q={query}'
    }

    return $config
}
$Config = Load-Config

# ============================================================
#  Encoding
# ============================================================
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }

# ============================================================
#  FZF Setup
# ============================================================
$FzfColors = 'bg+:#313244,bg:#1e1e2e,spinner:#f5e0dc,hl:#f38ba8,fg:#cdd6f4,header:#f38ba8,info:#cba6f7,pointer:#f5e0dc,marker:#f5e0dc,fg+:#cdd6f4,prompt:#cba6f7,hl+:#f38ba8,border:#89b4fa'
$CommonFzf = @(
    '--ansi'
    '--height=100%'
    '--layout=reverse'
    '--border=sharp'
    '--info=inline'
    '--cycle'
    '--pointer=>'
    '--marker=*'
    "--color=$FzfColors"
)

$TAB = "`t"
$FdCmd  = Get-Command fd, fdfind -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
$BatCmd = Get-Command bat, batcat -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
$HasZoxide = [bool](Get-Command zoxide -ErrorAction SilentlyContinue)

# ============================================================
#  Utilities
# ============================================================
function Test-CommandExists {
    param([string]$Name)
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

function Resolve-LauncherPath {
    param([Parameter(Mandatory)][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return $env:USERPROFILE }

    # zoxide 跳转: z:keyword
    if ($HasZoxide -and $Path -match '^z:(.+)$') {
        $query = $Matches[1].Trim()
        if ($query) {
            try {
                $hit = (& zoxide query -- $query 2>$null | Select-Object -First 1)
                if ($hit -and (Test-Path -LiteralPath $hit -PathType Container)) {
                    return $hit
                }
            } catch { }
        }
    }

    $expanded = [Environment]::ExpandEnvironmentVariables($Path)
    try {
        return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($expanded)
    } catch {
        return $expanded
    }
}

function Open-InExplorerSelect {
    param([Parameter(Mandatory)][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return }
    Start-Process explorer.exe "/select,`"$Path`""
}

function Convert-FzfOutput {
    param([AllowNull()][object]$Output)
    if ($null -eq $Output) { return $null }
    $lines = @($Output)
    if ($lines.Count -eq 0) { return $null }
    if ($lines.Count -eq 1) {
        return [pscustomobject]@{ Key = $null; Line = [string]$lines[0] }
    }
    return [pscustomobject]@{ Key = [string]$lines[0]; Line = [string]$lines[1] }
}

function Get-SearchUrl {
    param([Parameter(Mandatory)][string]$Query)

    $engineName = $Config.Search['DefaultEngine']
    $engineUrl = $null

    if ($engineName -and $Config.Search.ContainsKey($engineName)) {
        $engineUrl = $Config.Search[$engineName]
    }

    if (-not $engineUrl) {
        $engineUrl = $Config.Search['Google']
    }

    if (-not $engineUrl) {
        $engineUrl = 'https://www.google.com/search?q={query}'
    }

    return ($engineUrl -replace '\{query\}', [uri]::EscapeDataString($Query))
}

# ============================================================
#  Web/Bookmarks Mode
# ============================================================
function Invoke-WebMode {
    # 获取所有书签
    $bookmarks = Get-Bookmarks
    Write-Verbose "Total bookmarks loaded: $($bookmarks.Count)"

    # 有书签：fzf 展示书签，同时支持 print-query 做搜索兜底
    if ($bookmarks.Count -gt 0) {
        $items = $bookmarks | ForEach-Object {
            "$($_.Title)$TAB$($_.URL)"
        }

        $fzfArgs = $CommonFzf + @(
            '--border-label= Bookmarks | Enter: open bookmark / search query | Ctrl-O: copy URL '
            '--border-label-pos=2'
            '--prompt=🔖 '
            "--delimiter=$TAB"
            '--with-nth=1'
            '--expect=ctrl-o'
            '--print-query'
        )

        $output = $items | fzf @fzfArgs
        if (!$output) { return }

        $lines = @($output)
        $query = if ($lines.Count -gt 0) { $lines[0].Trim() } else { '' }
        $key = if ($lines.Count -gt 1) { $lines[1] } else { '' }
        $selected = if ($lines.Count -gt 2) { $lines[2] } else { '' }

        # 有选中项：优先处理书签
        if (-not [string]::IsNullOrWhiteSpace($selected)) {
            $parts = $selected -split $TAB, 2
            if ($parts.Count -eq 2 -and -not [string]::IsNullOrWhiteSpace($parts[1])) {
                $url = $parts[1]
                if ($key -eq 'ctrl-o') {
                    Set-Clipboard $url
                    Write-Host "URL copied to clipboard: $url" -ForegroundColor Green
                } else {
                    Start-Process $url
                }
                return
            }
        }

        # 没有选中项但输入了 query：执行搜索
        if (-not [string]::IsNullOrWhiteSpace($query)) {
            $searchUrl = Get-SearchUrl -Query $query
            Start-Process $searchUrl
        }

        return
    }

    # 无书签：直接用 fzf 输入 query 搜索（不报错）
    $fzfArgsNoBookmarks = $CommonFzf + @(
        '--border-label= No bookmarks found | Type query and press Enter to search '
        '--border-label-pos=2'
        '--prompt=🔎 '
        '--print-query'
    )

    $output = @(' ') | fzf @fzfArgsNoBookmarks
    if (!$output) { return }

    $lines = @($output)
    $query = if ($lines.Count -gt 0) { $lines[0].Trim() } else { '' }

    if (-not [string]::IsNullOrWhiteSpace($query)) {
        $searchUrl = Get-SearchUrl -Query $query
        Start-Process $searchUrl
    }
}

# ============================================================
#  Bookmark Parsing
# ============================================================
function Get-Bookmarks {
    $result = @()

    foreach ($kv in $Config.Bookmarks.GetEnumerator()) {
        $path = $kv.Value

        # 检查路径是否存在
        if (!(Test-Path -LiteralPath $path)) {
            Write-Verbose "Bookmark path not found: $path ($($kv.Key))"
            continue
        }

        try {
            # 处理 Chrome/Edge JSON 格式
            if ($kv.Key -match 'Chrome|Edge') {
                if (Test-Path -LiteralPath $path -PathType Leaf) {
                    Write-Verbose "Parsing $($kv.Key) bookmarks from: $path"
                    $json = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
                    $parsed = Parse-ChromiumBookmarks $json.roots
                    Write-Verbose "Found $($parsed.Count) bookmarks in $($kv.Key)"
                    $result += $parsed
                }
            }
            # 处理 Firefox SQLite 数据库（未实现）
            elseif ($kv.Key -eq 'Firefox') {
                Write-Verbose "Firefox SQLite parsing not implemented, skipping"
            }
            # 处理自定义 HTML 书签文件夹
            elseif ($kv.Key -match 'HTML|Custom') {
                if (Test-Path -LiteralPath $path -PathType Container) {
                    Write-Verbose "Scanning HTML bookmarks in: $path"
                    $htmlFiles = Get-ChildItem -LiteralPath $path -File -ErrorAction SilentlyContinue |
                        Where-Object { $_.Extension -in @('.html', '.htm') }
                    Write-Verbose "Found $($htmlFiles.Count) HTML files"

                    foreach ($file in $htmlFiles) {
                        $parsed = Parse-HTMLBookmarks -FilePath $file.FullName
                        Write-Verbose "Parsed $($parsed.Count) bookmarks from $($file.Name)"
                        $result += $parsed
                    }
                }
            }
        } catch {
            Write-Verbose "Error parsing bookmarks from $($kv.Key): $($_.Exception.Message)"
        }
    }

    # 去重，避免同一URL重复出现
    $dedup = @{}
    foreach ($bm in $result) {
        if (-not $bm.URL) { continue }
        $k = $bm.URL.Trim()
        if (-not $dedup.ContainsKey($k)) {
            $dedup[$k] = $bm
        }
    }

    return @($dedup.Values)
}

# 解析 Chromium 系列浏览器的 JSON 书签
function Parse-ChromiumBookmarks {
    param($node)
    $list = @()

    if ($null -eq $node) { return $list }

    # roots 对象（如 bookmark_bar/other/synced）没有 type，按属性递归
    if ($node -isnot [System.Collections.IEnumerable] -and $node.PSObject -and $node.PSObject.Properties) {
        $propNames = $node.PSObject.Properties.Name
        if (($propNames -contains 'bookmark_bar') -or ($propNames -contains 'other') -or ($propNames -contains 'synced')) {
            foreach ($p in $node.PSObject.Properties) {
                $list += Parse-ChromiumBookmarks $p.Value
            }
            return $list
        }
    }

    # 数组递归
    if ($node -is [System.Collections.IEnumerable] -and $node -isnot [string]) {
        foreach ($item in $node) {
            $list += Parse-ChromiumBookmarks $item
        }
        return $list
    }

    # 文件夹递归
    if ($node.PSObject.Properties['children']) {
        foreach ($child in $node.children) {
            $list += Parse-ChromiumBookmarks $child
        }
    }

    # URL 节点
    if ($node.PSObject.Properties['type'] -and $node.type -eq 'url') {
        $title = if ($node.PSObject.Properties['name']) { [string]$node.name } else { '' }
        $url = if ($node.PSObject.Properties['url']) { [string]$node.url } else { '' }

        if (-not [string]::IsNullOrWhiteSpace($url)) {
            $list += [pscustomobject]@{
                Title = if ($title) { $title } else { $url }
                URL   = $url
            }
        }
    }

    return $list
}

# 解析 HTML 格式的书签
function Parse-HTMLBookmarks {
    param([string]$FilePath)

    $list = @()

    try {
        $content = Get-Content -LiteralPath $FilePath -Raw -Encoding UTF8

        # 提取 href + 标题，兼容大小写与常见属性顺序
        $pattern = '<a\b[^>]*\bhref\s*=\s*["'']([^"'']+)["''][^>]*>(.*?)</a>'
        $matches = [regex]::Matches($content, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)

        foreach ($m in $matches) {
            $url = $m.Groups[1].Value.Trim()

            # 去掉标签并解码实体
            $rawTitle = $m.Groups[2].Value
            $plainTitle = [regex]::Replace($rawTitle, '<[^>]+>', '')
            $title = [System.Net.WebUtility]::HtmlDecode($plainTitle).Trim()

            if ([string]::IsNullOrWhiteSpace($url)) { continue }
            if ([string]::IsNullOrWhiteSpace($title)) { $title = $url }

            $list += [pscustomobject]@{
                Title = $title
                URL   = $url
            }
        }
    } catch {
        Write-Verbose "Error parsing HTML bookmarks from ${FilePath}: $($_.Exception.Message)"
    }

    return $list
}

# ============================================================
#  App Mode
# ============================================================
function Invoke-AppMode {
    $AppScanPaths = @(
        "$env:APPDATA\Microsoft\Windows\Start Menu\Programs"
        "$env:ProgramData\Microsoft\Windows\Start Menu\Programs"
    )
    $AppExtensions = @('.lnk', '.url', '.exe')

    $items = [System.Collections.Generic.List[string]]::new()
    $seen  = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($dir in $AppScanPaths) {
        if (!(Test-Path -LiteralPath $dir -PathType Container)) { continue }
        Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in $AppExtensions } |
            ForEach-Object {
                if ($seen.Add($_.FullName)) {
                    $items.Add("$($_.BaseName)$TAB$($_.FullName)")
                }
            }
    }

    if ($items.Count -eq 0) {
        Write-Host 'No applications found.' -ForegroundColor Yellow
        return
    }

    $fzfArgs = $CommonFzf + @(
        '--border-label= App Launcher | Enter: open | Ctrl-O: reveal '
        '--border-label-pos=2'
        '--prompt=📦 '
        '--expect=ctrl-o'
        "--delimiter=$TAB"
        '--with-nth=1'
        '--no-multi'
    )

    $result = Convert-FzfOutput ($items | Sort-Object | fzf @fzfArgs)
    if (!$result -or [string]::IsNullOrWhiteSpace($result.Line)) { return }

    $parts = $result.Line -split $TAB, 2
    if ($parts.Count -lt 2) { return }
    $target = $parts[1]

    if (!(Test-Path -LiteralPath $target)) {
        Write-Host "Target not found: $target" -ForegroundColor Red
        return
    }

    if ($result.Key -eq 'ctrl-o') {
        Open-InExplorerSelect -Path $target
    } else {
        Start-Process -FilePath $target
    }
}

# ============================================================
#  File Mode
# ============================================================
function Get-PreviewCommand {
    if ($BatCmd) {
        return "`"$BatCmd`" --color=always --style=numbers,changes --line-range=:100 --paging=never -- {}"
    }

    $ps = @"
try {
  `$p = `$args[0]
  `$it = Get-Item -LiteralPath `$p -Force -ErrorAction Stop
  if (`$it.Length -gt 2MB) { 'File too large for preview ({0:N1} MB)' -f (`$it.Length/1MB); return }
  Get-Content -LiteralPath `$p -TotalCount 100 -ErrorAction Stop
} catch { "[preview error] `$(`$_.Exception.Message)" }
"@
    $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ps))
    return "powershell -NoProfile -NonInteractive -EncodedCommand $b64 {}"
}

function Get-FdProducer {
    param([string]$RootDir, [string[]]$ExcludeDirs)
    $args = @('--type', 'f', '--hidden', '--follow', '--color', 'never', '--absolute-path')
    foreach ($d in $ExcludeDirs) {
        if ($d) { $args += @('--exclude', $d) }
    }
    $args += @('.', $RootDir)

    return {
        & $FdCmd @args 2>$null
    }.GetNewClosure()
}

function Get-NativeProducer {
    param([string]$RootDir, [string[]]$ExcludeDirs)
    return {
        $excludeSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($d in $ExcludeDirs) { if ($d) { [void]$excludeSet.Add($d) } }

        $opt = [System.IO.EnumerationOptions]::new()
        $opt.IgnoreInaccessible        = $true
        $opt.RecurseSubdirectories     = $false
        $opt.ReturnSpecialDirectories  = $false
        $opt.AttributesToSkip          = [System.IO.FileAttributes]::System

        $stack = [System.Collections.Generic.Stack[string]]::new()
        $stack.Push($RootDir)

        while ($stack.Count -gt 0) {
            $cur = $stack.Pop()
            try {
                foreach ($f in [System.IO.Directory]::EnumerateFiles($cur, '*', $opt)) { $f }
            } catch { continue }
            try {
                foreach ($d in [System.IO.Directory]::EnumerateDirectories($cur, '*', $opt)) {
                    $name = [System.IO.Path]::GetFileName($d)
                    if (-not $excludeSet.Contains($name)) { $stack.Push($d) }
                }
            } catch { continue }
        }
    }.GetNewClosure()
}

function Invoke-FileMode {
    param([string]$RootDir, [string[]]$ExcludeDirs)

    $resolved = Resolve-LauncherPath -Path $RootDir
    if (!(Test-Path -LiteralPath $resolved -PathType Container)) {
        Write-Host "Directory not found: $resolved" -ForegroundColor Red
        return
    }

    $previewCmd    = Get-PreviewCommand
    $previewWindow = 'right,25%,border-left,wrap'

    $tools = @()
    if ($FdCmd)  { $tools += 'fd'  }
    if ($BatCmd) { $tools += 'bat' }
    $toolTag = if ($tools) { ' [' + ($tools -join '+') + ']' } else { '' }

    $fzfArgs = $CommonFzf + @(
        "--border-label= File Finder$toolTag | Enter: open | Ctrl-O: reveal | Ctrl-P: preview "
        '--border-label-pos=2'
        '--prompt=📁 '
        '--expect=ctrl-o'
        "--preview=$previewCmd"
        "--preview-window=$previewWindow"
        '--bind=ctrl-p:toggle-preview'
        '--bind=ctrl-/:change-preview-window(down,60%|hidden|right,55%)'
    )

    $producer = if ($FdCmd) {
        Get-FdProducer -RootDir $resolved -ExcludeDirs $ExcludeDirs
    } else {
        Get-NativeProducer -RootDir $resolved -ExcludeDirs $ExcludeDirs
    }

    $result = Convert-FzfOutput (& $producer | fzf @fzfArgs)
    if (!$result -or [string]::IsNullOrWhiteSpace($result.Line)) { return }

    $target = $result.Line
    if (!(Test-Path -LiteralPath $target)) {
        Write-Host "Target not found: $target" -ForegroundColor Red
        return
    }

    if ($result.Key -eq 'ctrl-o') {
        Open-InExplorerSelect -Path $target
    } else {
        Start-Process -FilePath $target
    }
}

# ============================================================
#  Entry Point
# ============================================================
if (!(Test-CommandExists 'fzf')) {
    Write-Host 'fzf not found. Please install fzf first.' -ForegroundColor Red
    exit 1
}

switch ($Mode) {
    'App'  { Invoke-AppMode }
    'File' { Invoke-FileMode -RootDir $Root -ExcludeDirs $ExcludeDirs }
    'Web'  { Invoke-WebMode }
}
