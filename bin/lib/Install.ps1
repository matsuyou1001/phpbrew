# phpbrew - install / uninstall

function Find-TemplatePhpIni {
    param(
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$Threading,
        [Parameter(Mandatory)][string]$ExcludeDirName
    )
    $branch = ($Version -split '\.')[0..1] -join '.'
    $branchPattern = "^$([regex]::Escape($branch))\.\d+(?:-\d+)?-(ts|nts)$"
    $candidates = Get-InstalledVersionDirs | Where-Object {
        $_.Name -ne $ExcludeDirName -and $_.Name -match $branchPattern
    }
    $sorted = $candidates | Sort-Object -Property `
        @{Expression = { if ($_.Name -like "*-$Threading") { 0 } else { 1 } } }, `
        @{Expression = { ConvertTo-PhpVersionKey ($_.Name -replace '-(ts|nts)$', '') }; Descending = $true }
    foreach ($dir in $sorted) {
        $iniPath = Join-Path $dir.FullName 'php.ini'
        if (Test-Path -LiteralPath $iniPath) {
            return $iniPath
        }
    }
    return $null
}

function Update-PhpIniVersionDirPaths {
    <#
    .SYNOPSIS
        php.ini の中で引き継ぎ元バージョンのフォルダを指すフルパスを、新しいバージョンのフォルダに書き換える。
    .DESCRIPTION
        Apache などから phpbrew 管理下の PHP を使う場合、php.ini の extension_dir などに
        versions\<バージョン名> を含むフルパスを書くことがある。php.ini を引き継いだだけでは
        新しいバージョンが古いバージョンの ext フォルダを読みに行ってしまうため、
        SourceVersionDir を指すパスのバージョン名の部分を TargetVersionName に置き換える。

        - パスの区切りは \ と / のどちらでも、また連続していても (\\ など) 一致させる
        - 大文字小文字は区別しない (Windows のパスと同じ扱い)
        - 置き換えるのは末尾のバージョン名の部分だけで、それより前の部分 (C:/Users/... など) は
          区切り文字・大文字小文字も含めて元の書き方のまま残す
        - バージョン名の直後が英数字・'.'・'-'・'_' のときは別のフォルダ名とみなして置き換えない
          (8.5.14-ts で 8.5.14-ts_old などに一致させないため)
        - コメント行も含めてファイル全体を対象にする
        置き換えが 1 か所も無いときはファイルに書き込まない。
        エンコーディングと改行コードは元のファイルのまま保つ。
    .PARAMETER IniPath
        書き換える php.ini のパス (新しいバージョン側にコピー済みのもの)。
    .PARAMETER SourceVersionDir
        php.ini の引き継ぎ元バージョンのフォルダのフルパス (例: C:\Users\me\.phpbrew\versions\8.5.14-ts)。
    .PARAMETER TargetVersionName
        新しいバージョンのフォルダ名 (例: 8.5.15-ts)。SourceVersionDir と同じ親フォルダにあるものとする。
    .OUTPUTS
        書き換えた行ごとの LineNumber (1 始まりの行番号) と Text (書き換え後の行) を持つ PSCustomObject。
        書き換えが無ければ何も出力しない。
    #>
    param(
        [Parameter(Mandatory)][string]$IniPath,
        [Parameter(Mandatory)][string]$SourceVersionDir,
        [Parameter(Mandatory)][string]$TargetVersionName
    )
    $separatorPattern = '[\\/]+'
    $sourceVersionName = Split-Path -Leaf $SourceVersionDir
    $versionsDirSegments = (Split-Path -Parent $SourceVersionDir) -split $separatorPattern | Where-Object { $_ }
    $versionsDirPattern = ($versionsDirSegments | ForEach-Object { [regex]::Escape($_) }) -join $separatorPattern
    $sourcePathPattern = "(?<versionsDir>$versionsDirPattern$separatorPattern)$([regex]::Escape($sourceVersionName))(?![\w.-])"
    $sourcePathRegex = New-Object System.Text.RegularExpressions.Regex -ArgumentList $sourcePathPattern, ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $replacement = '${versionsDir}' + $TargetVersionName.Replace('$', '$$')

    $iniFile = Read-TextFileWithEncoding -Path $IniPath
    # CRLF の行は末尾に `r が残るので、`n で分割して `n で結合すれば改行コードは元のままになる
    $lines = $iniFile.Text -split "`n"
    $rewrittenLines = @()
    for ($index = 0; $index -lt $lines.Count; $index++) {
        $rewrittenLine = $sourcePathRegex.Replace($lines[$index], $replacement)
        if ($rewrittenLine -cne $lines[$index]) {
            $lines[$index] = $rewrittenLine
            $rewrittenLines += [pscustomobject]@{ LineNumber = $index + 1; Text = $rewrittenLine.TrimEnd("`r") }
        }
    }

    if ($rewrittenLines.Count -gt 0) {
        [System.IO.File]::WriteAllText($IniPath, ($lines -join "`n"), $iniFile.Encoding)
    }
    return $rewrittenLines
}

function Initialize-PhpIni {
    <#
    .SYNOPSIS
        新しくインストールしたバージョンのフォルダに php.ini を用意する。
    .DESCRIPTION
        php.ini が既にあれば何もしない。無ければ次の順で作成する。
        1. 同じマイナーバージョンのインストール済みバージョンに php.ini があれば、それをコピーして引き継ぐ
           (探し方は Find-TemplatePhpIni を参照)。引き継いだ php.ini の中で引き継ぎ元バージョンの
           フォルダを指すフルパスは、Update-PhpIniVersionDirPaths で新しいバージョンのフォルダに書き換え、
           書き換えた行を表示する
        2. 引き継ぎ元が無ければ、config の ini-template で指定したテンプレート
           (php.ini-development / php.ini-production) をコピーする
    .PARAMETER TargetDir
        新しくインストールしたバージョンのフォルダのフルパス。
    .PARAMETER Version
        インストールしたバージョン (例: 8.5.15、8.5.12-1)。引き継ぎ元のマイナーバージョンの判定に使う。
    .PARAMETER Threading
        インストールした版の threading ('ts' または 'nts')。引き継ぎ元を選ぶときに同じ threading を優先する。
    .PARAMETER LocalName
        新しくインストールしたバージョンのフォルダ名 (例: 8.5.15-ts)。引き継ぎ元の候補から自分自身を除くのと、
        php.ini 内のパスの書き換え先に使う。
    #>
    param(
        [Parameter(Mandatory)][string]$TargetDir,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$Threading,
        [Parameter(Mandatory)][string]$LocalName
    )
    $iniPath = Join-Path $TargetDir 'php.ini'
    if (Test-Path -LiteralPath $iniPath) { return }

    $template = Find-TemplatePhpIni -Version $Version -Threading $Threading -ExcludeDirName $LocalName
    if ($template) {
        Copy-Item -LiteralPath $template -Destination $iniPath -Force
        Write-PhpbrewInfo "同じマイナーバージョンの php.ini を引き継ぎました: $template"

        $sourceVersionDir = Split-Path -Parent $template
        $rewrittenLines = @(Update-PhpIniVersionDirPaths -IniPath $iniPath -SourceVersionDir $sourceVersionDir -TargetVersionName $LocalName)
        if ($rewrittenLines.Count -gt 0) {
            Write-PhpbrewInfo "php.ini 内の $(Split-Path -Leaf $sourceVersionDir) のフォルダを指すパスを $LocalName に書き換えました ($($rewrittenLines.Count) 行):"
            foreach ($rewrittenLine in $rewrittenLines) {
                Write-PhpbrewInfo "  $($rewrittenLine.LineNumber): $($rewrittenLine.Text.Trim())"
            }
        }
        return
    }

    $iniTemplate = (Get-PhpbrewConfig).'ini-template'
    Assert-ValidIniTemplate $iniTemplate
    $templateIni = Join-Path $TargetDir "php.ini-$iniTemplate"
    if (Test-Path -LiteralPath $templateIni) {
        Copy-Item -LiteralPath $templateIni -Destination $iniPath -Force
        Write-PhpbrewInfo "php.ini-$iniTemplate から php.ini を作成しました。"
    }
}

function Install-PhpVersion {
    param(
        [Parameter(Mandatory)][string]$VersionArg,
        [string]$ThreadingFlag
    )
    Initialize-PhpbrewHome
    $threading = if ($ThreadingFlag) { $ThreadingFlag } else { (Get-PhpbrewConfig).threading }
    Assert-ValidThreading $threading

    $release = Resolve-RemoteVersion -Version $VersionArg -Threading $threading
    $localName = "$($release.Version)-$threading"
    $targetDir = Join-Path $Script:VersionsDir $localName

    if (Test-Path -LiteralPath $targetDir) {
        Write-PhpbrewInfo "PHP $localName は既にインストールされています。"
        return
    }

    $cachePath = Join-Path $Script:CacheDir $release.FileName
    if (-not (Test-Path -LiteralPath $cachePath)) {
        Write-PhpbrewInfo "ダウンロード中: $($release.Url)"
        Enable-Tls12
        try {
            Invoke-WebRequest -Uri $release.Url -OutFile $cachePath -UseBasicParsing
        } catch {
            if (Test-Path -LiteralPath $cachePath) { Remove-Item -LiteralPath $cachePath -Force }
            Exit-WithError "ダウンロードに失敗しました: $($_.Exception.Message)"
        }
    } else {
        Write-PhpbrewInfo "キャッシュ済みの zip を使用します: $cachePath"
    }

    if ($release.Sha256) {
        $actualHash = Get-Sha256Hex -Path $cachePath
        if ($actualHash -ne $release.Sha256.ToLowerInvariant()) {
            Remove-Item -LiteralPath $cachePath -Force
            Exit-WithError "チェックサムが一致しません。ダウンロードをやり直してください。"
        }
    }

    New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
    try {
        Expand-Archive -LiteralPath $cachePath -DestinationPath $targetDir -Force
    } catch {
        Remove-Item -LiteralPath $targetDir -Recurse -Force -ErrorAction SilentlyContinue
        Exit-WithError "展開に失敗しました: $($_.Exception.Message)"
    }

    Initialize-PhpIni -TargetDir $targetDir -Version $release.Version -Threading $threading -LocalName $localName

    Write-PhpbrewInfo "PHP $localName をインストールしました。'phpbrew use $($release.Version)' で切り替えられます。"
}

function Uninstall-PhpVersion {
    param(
        [Parameter(Mandatory)][string]$VersionArg,
        [string]$ThreadingFlag
    )
    Initialize-PhpbrewHome
    $localName = Resolve-LocalVersionName -VersionInput $VersionArg -ThreadingOverride $ThreadingFlag
    $targetDir = Join-Path $Script:VersionsDir $localName

    if (-not (Test-Path -LiteralPath $targetDir)) {
        Exit-WithError "PHP $localName はインストールされていません。"
    }

    $current = Get-CurrentVersionName
    if ($current -eq $localName) {
        Exit-WithError "PHP $localName は現在使用中のため削除できません。先に 'phpbrew use <別のバージョン>' で切り替えてください。"
    }

    Remove-Item -LiteralPath $targetDir -Recurse -Force
    Write-PhpbrewInfo "PHP $localName をアンインストールしました。"
}

function Protect-PhpVersion {
    <#
    .SYNOPSIS
        phpbrew protect の本体。指定したインストール済みバージョンを prune の削除対象から除外する。
    .DESCRIPTION
        バージョン指定をローカルのフォルダ名 (例: 8.5.14-ts) に解決し、インストールされていなければエラーにする。
        既に保護されていればその旨を表示して終わり、そうでなければ config.json の protected に追加して保存する。
    .PARAMETER VersionArg
        コマンドに渡されたバージョン指定。フル指定 (8.5.14、8.5.12-1、8.5.14-ts など) のみ受け付ける。
    .PARAMETER ThreadingFlag
        --ts / --nts で指定された threading。空なら config の threading を使う。
    #>
    param(
        [Parameter(Mandatory)][string]$VersionArg,
        [string]$ThreadingFlag
    )
    Initialize-PhpbrewHome
    $localName = Resolve-LocalVersionName -VersionInput $VersionArg -ThreadingOverride $ThreadingFlag
    $targetDir = Join-Path $Script:VersionsDir $localName

    if (-not (Test-Path -LiteralPath $targetDir)) {
        Exit-WithError "PHP $localName はインストールされていません。"
    }

    # 要素が 1 つだと文字列が返るため、配列に包んでから + で追加する (包まないと文字列の連結になる)
    $protected = @(Get-ProtectedVersions)
    if ($protected -contains $localName) {
        Write-PhpbrewInfo "PHP $localName は既に保護されています。"
        return
    }

    Save-ProtectedVersions -Versions ($protected + $localName)
    Write-PhpbrewInfo "PHP $localName を保護しました。'phpbrew prune' の削除対象から除外されます。"
}

function Unprotect-PhpVersion {
    <#
    .SYNOPSIS
        phpbrew unprotect の本体。指定したバージョンの保護を解除し、prune の削除対象に戻す。
    .DESCRIPTION
        バージョン指定をローカルのフォルダ名 (例: 8.5.14-ts) に解決し、保護されていなければその旨を表示して終わる。
        保護されていれば config.json の protected から取り除いて保存する。
        インストールの有無は確認しないため、アンインストール済みのバージョンの保護も解除できる。
    .PARAMETER VersionArg
        コマンドに渡されたバージョン指定。フル指定 (8.5.14、8.5.12-1、8.5.14-ts など) のみ受け付ける。
    .PARAMETER ThreadingFlag
        --ts / --nts で指定された threading。空なら config の threading を使う。
    #>
    param(
        [Parameter(Mandatory)][string]$VersionArg,
        [string]$ThreadingFlag
    )
    Initialize-PhpbrewHome
    $localName = Resolve-LocalVersionName -VersionInput $VersionArg -ThreadingOverride $ThreadingFlag

    $protected = @(Get-ProtectedVersions)
    if ($protected -notcontains $localName) {
        Write-PhpbrewInfo "PHP $localName は保護されていません。"
        return
    }

    Save-ProtectedVersions -Versions (@($protected | Where-Object { $_ -ne $localName }))
    Write-PhpbrewInfo "PHP $localName の保護を解除しました。"
}

function Invoke-Prune {
    <#
    .SYNOPSIS
        phpbrew prune の本体。マイナーバージョン・threading ごとに最新のパッチだけを残し、古いバージョンを削除する。
    .DESCRIPTION
        インストール済みのバージョンを X.Y-ts / X.Y-nts の単位でまとめ、それぞれ最新のもの以外を削除対象にする。
        使用中 (current) のバージョンと、protect で保護したバージョンは削除対象から除外する。
        削除対象を表示したうえで確認を求め、y または yes と答えたときだけ削除する。
    .PARAMETER DryRun
        指定すると削除対象を表示するだけで、確認も削除も行わない。
    #>
    param([switch]$DryRun)
    Initialize-PhpbrewHome
    $dirs = Get-InstalledVersionDirs
    if (-not $dirs -or $dirs.Count -eq 0) {
        Write-PhpbrewInfo "インストール済みの PHP バージョンはありません。"
        return
    }
    $currentName = Get-CurrentVersionName
    $protectedVersions = @(Get-ProtectedVersions)

    $groups = $dirs | Group-Object {
        if ($_.Name -match '^(?<branch>\d+\.\d+)\.\d+(?:-\d+)?-(?<th>ts|nts)$') {
            "$($Matches['branch'])-$($Matches['th'])"
        } else {
            $_.Name
        }
    }

    $toRemove = @()
    $skippedProtected = @()
    foreach ($g in $groups) {
        if ($g.Group.Count -le 1) { continue }
        $sorted = $g.Group | Sort-Object { ConvertTo-PhpVersionKey ($_.Name -replace '-(ts|nts)$', '') } -Descending
        foreach ($d in ($sorted | Select-Object -Skip 1)) {
            if ($d.Name -eq $currentName) { continue }
            if ($protectedVersions -contains $d.Name) {
                $skippedProtected += $d
                continue
            }
            $toRemove += $d
        }
    }

    if ($skippedProtected.Count -gt 0) {
        Write-PhpbrewInfo "以下の $($skippedProtected.Count) 件は保護されているため削除対象から除外します:"
        foreach ($d in $skippedProtected) {
            Write-PhpbrewInfo "  $($d.Name)"
        }
        Write-PhpbrewInfo ''
    }

    if ($toRemove.Count -eq 0) {
        Write-PhpbrewInfo "削除対象の古いバージョンはありません（各ブランチの最新パッチのみがインストールされています）。"
        return
    }

    Write-PhpbrewInfo "以下の $($toRemove.Count) 件を削除します:"
    foreach ($d in $toRemove) {
        Write-PhpbrewInfo "  $($d.Name)"
    }

    if ($DryRun) {
        Write-PhpbrewInfo ''
        Write-PhpbrewInfo "--dry-run のため削除は行っていません。"
        return
    }

    Write-PhpbrewInfo ''
    $answer = Read-Host "削除してよろしいですか？ (y/N)"
    if ($answer -notin @('y', 'Y', 'yes', 'Yes')) {
        Write-PhpbrewInfo "キャンセルしました。"
        return
    }

    foreach ($d in $toRemove) {
        Remove-Item -LiteralPath $d.FullName -Recurse -Force
        Write-PhpbrewInfo "削除しました: $($d.Name)"
    }
    Write-PhpbrewInfo "$($toRemove.Count) 件の古いバージョンを削除しました。"
}
