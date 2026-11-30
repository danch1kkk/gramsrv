<#
.SYNOPSIS
  Downloads portable PostgreSQL and Redis builds into tmp\localstack\tools.

.DESCRIPTION
  Dot-sourced by local-stack.ps1 (do not run it directly). Keeps the whole
  stack self-contained: no Windows services, no installer, nothing outside the
  repository. Nothing is downloaded when real installations are already found
  in PATH or the usual install roots -- this is only the fallback.

  PostgreSQL: the official EDB "binaries" zip. It is the only self-contained
  Windows build that ships the full client set (pg_ctl, initdb, psql, createdb)
  -- the smaller embedded builds only carry postgres.exe/initdb.exe/pg_ctl.exe,
  and the script needs psql/createdb to create the branch databases.
  Redis: the tporadowski Windows build.

  Both URLs are version-pinned; pass -PostgresVersion / -PostgresBuild /
  -RedisVersion to change them. Expect ~330 MB for the PostgreSQL download.
#>

function Get-PortablePostgresUrl {
    param([string]$Version = "17.11", [string]$Build = "1")
    return "https://get.enterprisedb.com/postgresql/postgresql-$Version-$Build-windows-x64-binaries.zip"
}

function Get-PortableRedisUrl {
    param([string]$Version = "5.0.14.1")
    return "https://github.com/tporadowski/redis/releases/download/v$Version/Redis-x64-$Version.zip"
}

function Invoke-Download {
    param([string]$Url, [string]$OutFile)
    Write-Host "[..] downloading $Url"
    $oldProgress = $ProgressPreference
    $ProgressPreference = "SilentlyContinue"
    try {
        Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $OutFile -TimeoutSec 600
    } finally {
        $ProgressPreference = $oldProgress
    }
    $sizeMb = [math]::Round((Get-Item -LiteralPath $OutFile).Length / 1MB, 1)
    Write-Host "[ok] downloaded $OutFile ($sizeMb MB)"
}

function Install-PortablePostgres {
    param([string]$Target, [string]$Version, [string]$Build)
    $url = Get-PortablePostgresUrl -Version $Version -Build $Build
    $staging = Join-Path (Split-Path -Parent $Target) (".staging-" + (Split-Path -Leaf $Target))
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $staging | Out-Null

    $zip = Join-Path $staging "postgres.zip"
    Invoke-Download -Url $url -OutFile $zip

    $tarExe = (Get-Command tar.exe -ErrorAction SilentlyContinue)
    if (-not $tarExe) {
        throw "tar.exe not found. Windows 10 1803+ ships bsdtar; update Windows or install the binaries manually."
    }

    Write-Host "[..] unpacking postgres binaries (~330 MB, this takes a minute)"
    Invoke-External $tarExe.Source @("-xf", $zip, "-C", $staging) | Out-Null

    # The archive nests everything under pgsql/.
    $payload = Join-Path $staging "pgsql"
    if (-not (Test-Path -LiteralPath $payload)) { $payload = $staging }
    foreach ($exe in @("pg_ctl.exe", "initdb.exe", "psql.exe", "createdb.exe")) {
        if (-not (Test-Path -LiteralPath (Join-Path $payload "bin\$exe"))) {
            throw "postgres extraction failed: bin\$exe missing in $payload"
        }
    }
    foreach ($rel in @("bin\postgres.exe", "share\timezone", "share\timezonesets")) {
        if (-not (Test-Path -LiteralPath (Join-Path $payload $rel))) {
            throw "postgres extraction failed: $rel missing in $payload"
        }
    }

    if (Test-Path -LiteralPath $Target) {
        $backup = "$Target.broken-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Move-Item -LiteralPath $Target -Destination $backup
        Write-Host "[warn] previous PostgreSQL tools moved to $backup"
    }
    Move-Item -LiteralPath $payload -Destination $Target
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    $versionText = (Invoke-External (Join-Path $Target "bin\pg_ctl.exe") @("--version")).Output.Trim()
    Write-Ok "portable PostgreSQL ready: $Target ($versionText)"
}

function Install-PortableRedis {
    param([string]$Target, [string]$Version)
    $url = Get-PortableRedisUrl -Version $Version
    $staging = Join-Path (Split-Path -Parent $Target) (".staging-" + (Split-Path -Leaf $Target))
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $staging | Out-Null

    $zip = Join-Path $staging "redis.zip"
    Invoke-Download -Url $url -OutFile $zip

    Write-Host "[..] unpacking redis"
    Expand-Archive -LiteralPath $zip -DestinationPath $staging -Force

    $server = @(Get-ChildItem -LiteralPath $staging -Filter "redis-server.exe" -Recurse -ErrorAction SilentlyContinue |
        Select-Object -First 1)
    if ($server.Count -eq 0) {
        throw "redis extraction failed: redis-server.exe missing under $staging"
    }

    # The zip may nest the binaries in a versioned folder; copy that folder so
    # redis-server.exe and redis-cli.exe always end up side by side.
    $binDir = Split-Path -Parent $server[0].FullName
    if (Test-Path -LiteralPath $Target) {
        $backup = "$Target.broken-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Move-Item -LiteralPath $Target -Destination $backup
        Write-Host "[warn] previous Redis tools moved to $backup"
    }
    New-Item -ItemType Directory -Force -Path $Target | Out-Null
    Copy-Item -Path (Join-Path $binDir "*") -Destination $Target -Recurse -Force
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue

    $version = (Invoke-External (Join-Path $Target "redis-server.exe") @("--version")).Output.Trim()
    Write-Ok "portable Redis ready: $Target ($version)"
}

function Install-PortableStack {
    param(
        [string]$ToolsDir,
        [string]$PostgresVersion = "17.11",
        [string]$PostgresBuild = "1",
        [string]$RedisVersion = "5.0.14.1"
    )
    New-Item -ItemType Directory -Force -Path $ToolsDir | Out-Null
    Install-PortablePostgres -Target (Join-Path $ToolsDir "postgres") -Version $PostgresVersion -Build $PostgresBuild
    Install-PortableRedis -Target (Join-Path $ToolsDir "redis") -Version $RedisVersion
    Write-Host ""
    Write-Ok "portable stack installed under $ToolsDir"
}