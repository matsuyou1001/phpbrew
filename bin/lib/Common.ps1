# phpbrew - 共通ヘルパー
# パス定義・ホームディレクトリ初期化・config 読み書き・出力ユーティリティ

$Script:PhpbrewHome   = Join-Path $env:USERPROFILE '.phpbrew'
$Script:PhpbrewBinDir = Join-Path $Script:PhpbrewHome 'bin'
$Script:VersionsDir   = Join-Path $Script:PhpbrewHome 'versions'
$Script:CacheDir      = Join-Path $Script:PhpbrewHome 'cache'
$Script:CurrentLink   = Join-Path $Script:PhpbrewHome 'current'
$Script:ConfigPath    = Join-Path $Script:PhpbrewHome 'config.json'

$Script:DefaultConfig = @{ threading = 'nts'; 'ini-template' = 'development'; protected = @() }

function Write-PhpbrewInfo {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Message)
    Write-Host $Message
}

function Write-PhpbrewError {
    param([Parameter(Mandatory)][string]$Message)
    Write-Host $Message -ForegroundColor Red
}

function Exit-WithError {
    param([Parameter(Mandatory)][string]$Message)
    Write-PhpbrewError $Message
    exit 1
}

function Initialize-PhpbrewHome {
    foreach ($dir in @($Script:PhpbrewHome, $Script:VersionsDir, $Script:CacheDir)) {
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }
    if (-not (Test-Path -LiteralPath $Script:ConfigPath)) {
        Save-PhpbrewConfig -Config $Script:DefaultConfig
    }
}

function Get-PhpbrewConfig {
    Initialize-PhpbrewHome
    $loaded = Get-Content -LiteralPath $Script:ConfigPath -Raw | ConvertFrom-Json
    $config = $Script:DefaultConfig.Clone()
    foreach ($prop in $loaded.PSObject.Properties) {
        $config[$prop.Name] = $prop.Value
    }
    return $config
}

function Save-PhpbrewConfig {
    param([Parameter(Mandatory)][hashtable]$Config)
    if (-not (Test-Path -LiteralPath $Script:PhpbrewHome)) {
        New-Item -ItemType Directory -Path $Script:PhpbrewHome -Force | Out-Null
    }
    $Config | ConvertTo-Json | Set-Content -LiteralPath $Script:ConfigPath -Encoding UTF8
}

function Get-ProtectedVersions {
    <#
    .SYNOPSIS
        config.json に保存されている、prune の削除対象から除外するバージョン名の一覧を返す。
    .DESCRIPTION
        PowerShell は関数が返した配列を展開して出力するため、要素が 1 つなら文字列、0 個なら $null が
        呼び出し元に渡る。呼び出し元では必ず @(Get-ProtectedVersions) のように配列に包んで受け取ること
        (包まずに + で要素を足すと、文字列の連結になる)。

        以前の版では上記の理由で、protect を 2 件目に使うと "8.5.14-ts8.5.14-nts" のように
        バージョン名が連結されて保存されていた。値全体がバージョン名 (X.Y.Z-ts、X.Y.Z-N-nts など) を
        つなげたものになっている場合は、1 つずつに分けて返す。バージョン名の形式に当てはまらない値は
        消さずにそのまま返す。分けた一覧は、次に protect / unprotect で保存したときに config.json に書き込まれる。
    .OUTPUTS
        バージョン名の文字列 (重複を除いて昇順に並べたもの)。
    #>
    $config = Get-PhpbrewConfig
    if (-not $config.ContainsKey('protected') -or -not $config['protected']) {
        return @()
    }
    $versionNamePattern = '\d+\.\d+\.\d+(?:-\d+)?-(?:ts|nts)'
    $versionNames = foreach ($entry in @($config['protected'])) {
        $entryText = [string]$entry
        if ($entryText -match "^(?:$versionNamePattern)+$") {
            [regex]::Matches($entryText, $versionNamePattern) | ForEach-Object { $_.Value }
        } else {
            $entryText
        }
    }
    return @($versionNames | Sort-Object -Unique)
}

function Save-ProtectedVersions {
    param([string[]]$Versions)
    $config = Get-PhpbrewConfig
    $config['protected'] = @($Versions | Sort-Object -Unique)
    Save-PhpbrewConfig -Config $config
}

function Assert-ValidThreading {
    param([Parameter(Mandatory)][string]$Threading)
    if ($Threading -notin @('ts', 'nts')) {
        Exit-WithError "threading は 'ts' または 'nts' を指定してください: $Threading"
    }
}

function Assert-ValidIniTemplate {
    param([Parameter(Mandatory)][string]$IniTemplate)
    if ($IniTemplate -notin @('development', 'production')) {
        Exit-WithError "ini-template は 'development' または 'production' を指定してください: $IniTemplate"
    }
}

function ConvertTo-PhpVersionKey {
    # PHP のバージョン文字列を並べ替え用の [version] に変換する。
    # 通常の X.Y.Z に加え、公式の再ビルド版 X.Y.Z-N (例: 8.5.12-1) を受け付ける。
    # X.Y.Z は X.Y.Z.0、X.Y.Z-N は X.Y.Z.N とし、X.Y.Z < X.Y.Z-1 < X.Y.(Z+1) の順に並べる
    param([Parameter(Mandatory)][string]$Version)
    if ($Version -notmatch '^(?<base>\d+\.\d+\.\d+)(?:-(?<rev>\d+))?$') {
        throw "PHP のバージョン文字列として解釈できません: $Version"
    }
    $rev = if ($Matches['rev']) { $Matches['rev'] } else { '0' }
    return [version]"$($Matches['base']).$rev"
}

function Get-Sha256Hex {
    param([Parameter(Mandatory)][string]$Path)
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            $hashBytes = $sha256.ComputeHash($stream)
        } finally {
            $stream.Dispose()
        }
    } finally {
        $sha256.Dispose()
    }
    return -join ($hashBytes | ForEach-Object { $_.ToString('x2') })
}

function Read-TextFileWithEncoding {
    <#
    .SYNOPSIS
        テキストファイルを、書き戻しに使うエンコーディングと合わせて読み込む。
    .DESCRIPTION
        php.ini のように利用者が編集したファイルを書き換えるとき、変更しない部分のバイト列が
        変わらないようにするための読み込み処理。
        UTF-8 として正しく解釈できるファイル (BOM の有無を問わない) は UTF-8 として読み込み、
        書き戻し用のエンコーディングも BOM の有無を元のファイルに合わせる。
        Shift_JIS など UTF-8 として解釈できないファイルは ISO-8859-1 (Latin-1) として読み込む。
        Latin-1 は 1 バイトを 1 文字に 1 対 1 で対応させるため、ASCII 部分の置換をしても
        それ以外のバイト列は書き戻し後に元と同じになる。
        Get-Content / Set-Content は PowerShell のバージョンによって既定のエンコーディングが
        異なるため使わない。
    .PARAMETER Path
        読み込むファイルのパス。
    .OUTPUTS
        Text (読み込んだ文字列。改行コードは元のまま) と Encoding (書き戻しに使う
        System.Text.Encoding) を持つ PSCustomObject。
    #>
    param([Parameter(Mandatory)][string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasUtf8Bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $bomLength = if ($hasUtf8Bom) { 3 } else { 0 }
    $strictUtf8 = New-Object System.Text.UTF8Encoding -ArgumentList $false, $true
    try {
        $text = $strictUtf8.GetString($bytes, $bomLength, $bytes.Length - $bomLength)
        $encoding = New-Object System.Text.UTF8Encoding -ArgumentList $hasUtf8Bom
    } catch {
        $encoding = [System.Text.Encoding]::GetEncoding(28591)
        $text = $encoding.GetString($bytes)
    }
    return [pscustomobject]@{ Text = $text; Encoding = $encoding }
}

function Enable-Tls12 {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {
        # 古い .NET では Tls12 列挙値が無い場合があるため無視
    }
}

function Get-InstalledVersionDirs {
    Initialize-PhpbrewHome
    if (-not (Test-Path -LiteralPath $Script:VersionsDir)) {
        return @()
    }
    Get-ChildItem -LiteralPath $Script:VersionsDir -Directory | Sort-Object Name
}

function Resolve-LocalBranchVersionName {
    param(
        [Parameter(Mandatory)][string]$Branch,
        [string]$ThreadingOverride
    )
    $pattern = "^$([regex]::Escape($Branch))\.\d+(?:-\d+)?-(ts|nts)$"
    $candidates = @(Get-InstalledVersionDirs | Where-Object { $_.Name -match $pattern })
    if ($candidates.Count -eq 0) {
        Exit-WithError "PHP $Branch 系はインストールされていません。'phpbrew install $Branch' を実行してください。"
    }

    if ($ThreadingOverride) {
        Assert-ValidThreading $ThreadingOverride
        $candidates = @($candidates | Where-Object { $_.Name -like "*-$ThreadingOverride" })
        if ($candidates.Count -eq 0) {
            Exit-WithError "PHP $Branch 系の $ThreadingOverride 版はインストールされていません。"
        }
        return ($candidates | Sort-Object { ConvertTo-PhpVersionKey ($_.Name -replace '-(ts|nts)$', '') } -Descending | Select-Object -First 1).Name
    }

    $latestVersion = $candidates | ForEach-Object { $_.Name -replace '-(ts|nts)$', '' } | Sort-Object { ConvertTo-PhpVersionKey $_ } -Descending | Select-Object -First 1
    $sameRevision = @($candidates | Where-Object { ($_.Name -replace '-(ts|nts)$', '') -eq $latestVersion })

    if ($sameRevision.Count -eq 1) {
        return $sameRevision[0].Name
    }

    $threading = (Get-PhpbrewConfig).threading
    Assert-ValidThreading $threading
    $match = $sameRevision | Where-Object { $_.Name -like "*-$threading" }
    if (-not $match) {
        Exit-WithError "PHP $latestVersion の $threading 版はインストールされていません。"
    }
    return $match.Name
}

function Resolve-LocalVersionName {
    param(
        [Parameter(Mandatory)][string]$VersionInput,
        [string]$ThreadingOverride,
        [switch]$AllowBranch
    )
    if ($VersionInput -match '^\d+\.\d+\.\d+(?:-\d+)?-(ts|nts)$') {
        return $VersionInput
    }
    if ($VersionInput -match '^\d+\.\d+\.\d+(?:-\d+)?$') {
        $threading = if ($ThreadingOverride) { $ThreadingOverride } else { (Get-PhpbrewConfig).threading }
        Assert-ValidThreading $threading
        return "$VersionInput-$threading"
    }
    if ($AllowBranch -and $VersionInput -match '^\d+\.\d+$') {
        return Resolve-LocalBranchVersionName -Branch $VersionInput -ThreadingOverride $ThreadingOverride
    }
    Exit-WithError "バージョン指定の形式が不正です: $VersionInput (例: 8.3.12, 8.3.12-1 または 8.3.12-nts)"
}

function Get-CurrentVersionName {
    if (-not (Test-Path -LiteralPath $Script:CurrentLink)) {
        return $null
    }
    $item = Get-Item -LiteralPath $Script:CurrentLink -Force
    if ($item.LinkType -ne 'Junction') {
        return $null
    }
    $target = $item.Target
    if ($target -is [array]) {
        $target = $target[0]
    }
    return Split-Path -Leaf $target
}
