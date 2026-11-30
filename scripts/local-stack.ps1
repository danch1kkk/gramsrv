<#
.SYNOPSIS
  Runs the whole local gramsrv stack (PostgreSQL + Redis + telesrv) without Docker.

.DESCRIPTION
  Native Windows replacement for `scripts/restart-local-server.ps1` +
  `deploy/docker-compose.yml`. Everything runs as plain background processes
  under tmp\localstack:

    tmp\localstack\pgdata     PostgreSQL data directory (initdb on first start)
    tmp\localstack\redis      appendonly RDB/AOF directory
    tmp\localstack\logs       postgres.log, redis-*.log, telesrv-*.log
    tmp\localstack\run        pid files

  PostgreSQL and Redis are real installations discovered from PATH or the usual
  install roots (override with -PostgresBinDir / -RedisBinDir). Nothing is
  registered as a Windows service and nothing is written outside the repo.

.EXAMPLE
  .\scripts\local-stack.ps1 start
.EXAMPLE
  .\scripts\local-stack.ps1 start -SkipBuild -AdvertiseIP 192.168.1.10
.EXAMPLE
  .\scripts\local-stack.ps1 status
.EXAMPLE
  .\scripts\local-stack.ps1 stop
#>
[CmdletBinding()]
param(
    [ValidateSet("start", "stop", "restart", "status", "setup")]
    [string]$Action = "start",
    [string]$DataRoot,
    [string]$PostgresBinDir,
    [string]$RedisBinDir,
    [int]$PostgresPort = 15432,
    [int]$RedisPort = 6399,
    [string]$DbUser = "telesrv",
    [string]$DbPassword = "telesrv",
    [string]$RedisPassword = "",
    [string]$Listen = "0.0.0.0:2398",
    [string]$AdvertiseIP,
    [string]$ExePath,
    [string]$AdminExePath,
    [int]$AdminPort = 2600,
    [int]$AdminApiPort = 2599,
    # Admin UI bind address. When omitted, TELESRV_ADMIN_UI_ADDR from .env is
    # used; otherwise loopback. Set 0.0.0.0:2600 to expose the panel outside
    # this host (the port must also be allowed through the firewall).
    [string]$AdminListen,
    [switch]$SkipAdmin,
    [int]$HealthTimeoutSeconds = 90,
    [switch]$SkipBuild,
    # Stop/restart the server process only, leaving PostgreSQL and Redis alone.
    [switch]$OnlyServer,
    # Portable PostgreSQL/Redis versions downloaded by -Action setup.
    [string]$PostgresVersion = "17.11",
    [string]$PostgresBuild = "1",
    [string]$RedisVersion = "5.0.14.1",
    # Never download portable binaries; fail instead when they are missing.
    [switch]$NoPortable,
    # "test" installs the published test RSA identity (deploy/docker/assets)
    # that patched clients such as OwpenGram trust; "generated" keeps whatever
    # key the server creates on first start.
    [ValidateSet("test", "generated")]
    [string]$RsaIdentityMode = "test"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
if (-not $DataRoot) {
    $DataRoot = Join-Path $RepoRoot "tmp\localstack"
}
$DataRoot = [System.IO.Path]::GetFullPath($DataRoot)
$PgData = Join-Path $DataRoot "pgdata"
$RedisData = Join-Path $DataRoot "redis"
$LogDir = Join-Path $DataRoot "logs"
$RunDir = Join-Path $DataRoot "run"
$ToolsDir = Join-Path $DataRoot "tools"
if (-not $ExePath) {
    $ExePath = Join-Path $RepoRoot "bin\telesrv.exe"
}
$ExePath = [System.IO.Path]::GetFullPath($ExePath)
if (-not $AdminExePath) {
    $AdminExePath = Join-Path $RepoRoot "bin\telesrv-admin.exe"
}
$AdminExePath = [System.IO.Path]::GetFullPath($AdminExePath)

. (Join-Path $PSScriptRoot "local-stack-tools.ps1")

function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Host "== $Message =="
}

function Write-Ok {
    param([string]$Message)
    Write-Host "[ok] $Message"
}

function Invoke-External {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [switch]$AllowFailure
    )
    if ($FilePath -match '[\\/]' -and -not (Test-Path -LiteralPath $FilePath)) {
        throw "executable not found: $FilePath"
    }
    $oldErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $output = & $FilePath @Arguments 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $oldErrorActionPreference
    }
    $text = ($output | ForEach-Object { $_.ToString() }) -join "`n"
    if ($exitCode -ne 0 -and -not $AllowFailure) {
        throw "$FilePath $($Arguments -join ' ') failed with exit code ${exitCode}:`n$text"
    }
    return [pscustomobject]@{ ExitCode = $exitCode; Output = $text }
}

function Get-ListenPort {
    param([string]$Address)
    if ($Address -match '^\[.+\]:(\d+)$') { return [int]$Matches[1] }
    if ($Address -match ':(\d+)$') { return [int]$Matches[1] }
    throw "Cannot parse listen port from '$Address'"
}

function Get-PortListenerPid {
    param([int]$Port)
    $conn = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1)
    if ($conn.Count -eq 0) { return $null }
    return [int]$conn[0].OwningProcess
}

function Test-PortListening {
    param([int]$Port)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync("127.0.0.1", $Port)
        if (-not $task.Wait(1000)) { return $false }
        return $client.Connected
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Wait-PortListening {
    param([int]$Port, [int]$TimeoutSeconds, [string]$What)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-PortListening -Port $Port) { return $true }
        Start-Sleep -Milliseconds 400
    }
    throw "$What did not start listening on port $Port within ${TimeoutSeconds}s"
}

function Save-Pid {
    param([string]$Name, [int]$ProcessId)
    Set-Content -LiteralPath (Join-Path $RunDir "$Name.pid") -Value $ProcessId -Encoding ASCII
}

function Read-PidFile {
    param([string]$Name)
    $path = Join-Path $RunDir "$Name.pid"
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $raw = (Get-Content -LiteralPath $path -Raw -ErrorAction SilentlyContinue)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    $parsed = 0
    if (-not [int]::TryParse($raw.Trim(), [ref]$parsed)) { return $null }
    return $parsed
}

function Get-LiveProcess {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return $null }
    return Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
}

function Resolve-BinDir {
    param(
        [string]$Explicit,
        [string[]]$ExeNames,
        [string[]]$SearchRoots,
        [string]$Hint,
        [switch]$AllowMissing,
        [switch]$AutoInstall
    )
    if ($Explicit) {
        $dir = [System.IO.Path]::GetFullPath($Explicit)
        if (-not (Test-Path -LiteralPath $dir)) {
            throw "bin dir not found: $dir"
        }
        if ($ExeNames -contains "pg_ctl.exe" -and -not (Test-PostgresBinDir -Dir $dir)) {
            throw "Incomplete PostgreSQL installation under $dir (missing postgres.exe/initdb/share\timezonesets). Re-run '-Action setup' or point -PostgresBinDir at a complete install."
        }
        return $dir
    }

    $found = Find-BinDir -ExeNames $ExeNames -SearchRoots $SearchRoots
    if ($found) { return $found }

    if ($AutoInstall) {
        Write-Host "[..] no local PostgreSQL/Redis found; installing portable builds into $ToolsDir"
        Install-PortableStack -ToolsDir $ToolsDir -PostgresVersion $PostgresVersion -PostgresBuild $PostgresBuild -RedisVersion $RedisVersion
        $found = Find-BinDir -ExeNames $ExeNames -SearchRoots $SearchRoots
        if ($found) { return $found }
    }

    $missing = $ExeNames -join ", "
    if ($AllowMissing) {
        Write-Host "[warn] cannot find $missing ($Hint)"
        return $null
    }
    throw "Cannot find $missing. $Hint"
}

function Test-PostgresBinDir {
    # An executable under bin/ is not enough: PostgreSQL also needs the sibling
    # share/ tree (timezone sets, etc.) or postgres.exe will abort on start.
    param([string]$Dir)
    if (-not $Dir -or -not (Test-Path -LiteralPath (Join-Path $Dir "pg_ctl.exe"))) {
        return $false
    }
    $prefix = Split-Path -Parent $Dir
    return (Test-Path -LiteralPath (Join-Path $Dir "postgres.exe")) -and
           (Test-Path -LiteralPath (Join-Path $Dir "initdb.exe")) -and
           (Test-Path -LiteralPath (Join-Path $prefix "share\timezonesets")) -and
           (Test-Path -LiteralPath (Join-Path $prefix "share\timezone"))
}

function Find-BinDir {
    param(
        [string[]]$ExeNames,
        [string[]]$SearchRoots
    )
    $pathDirs = @()
    $onPath = (Get-Command $ExeNames[0] -ErrorAction SilentlyContinue)
    if ($onPath) {
        $pathDirs += (Split-Path -Parent $onPath.Source)
    }
    foreach ($dir in ($pathDirs + $SearchRoots)) {
        if (-not $dir) { continue }
        $isMatch = $false
        foreach ($name in $ExeNames) {
            if (Test-Path -LiteralPath (Join-Path $dir $name)) {
                if ($name -eq "pg_ctl.exe") {
                    $isMatch = Test-PostgresBinDir -Dir $dir
                } else {
                    $isMatch = $true
                }
                break
            }
        }
        if ($isMatch) {
            return [System.IO.Path]::GetFullPath($dir)
        }
    }
    return $null
}

function Assert-SafeIdentifier {
    param([string]$Name, [string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
        throw "$Name must be a SQL identifier (letters, digits, underscores): '$Value'"
    }
}

function Quote-SqlLiteral {
    param([string]$Value)
    return "'" + ($Value -replace "'", "''") + "'"
}

# ---------------------------------------------------------------- PostgreSQL

function Initialize-PostgresCluster {
    param([string]$InitDb)
    Write-Host "[..] initdb -> $PgData"
    $pwFile = Join-Path $DataRoot "initdb.pw"
    Set-Content -LiteralPath $pwFile -Value $DbPassword -Encoding UTF8 -NoNewline
    try {
        Invoke-External $InitDb @(
            "-D", $PgData,
            "-U", $DbUser,
            "--encoding=UTF8",
            "--auth-local=trust",
            "--auth-host=scram-sha-256",
            "--pwfile=$pwFile"
        ) | Out-Null
    } finally {
        Remove-Item -LiteralPath $pwFile -ErrorAction SilentlyContinue
    }
    Write-Ok "PostgreSQL cluster initialized"
}

function Invoke-Detached {
    # Never redirect pg_ctl's streams into pipes: the postmaster inherits those
    # handles, so ReadToEnd() would block until PostgreSQL exits. Wait only for
    # pg_ctl and read the details from the -l log file it writes.
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [string]$OutFile
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (($Arguments | ForEach-Object {
            if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
        }) -join " ")
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    $process = [System.Diagnostics.Process]::Start($psi)
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) {
        $detail = ""
        if (Test-Path -LiteralPath $OutFile) { $detail = (Get-Content -LiteralPath $OutFile -Tail 10 -ErrorAction SilentlyContinue) -join "`n" }
        throw "$FilePath $($Arguments -join ' ') failed with exit code $($process.ExitCode).`n$detail"
    }
}

function Start-Postgres {
    param([string]$PgCtl, [string]$InitDb, [string]$Psql, [string]$Createdb)
    if (-not (Test-Path -LiteralPath (Join-Path $PgData "PG_VERSION"))) {
        Initialize-PostgresCluster -InitDb $InitDb
    }

    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $running = (Invoke-External $PgCtl @("-D", $PgData, "status") -AllowFailure).ExitCode -eq 0
    if ($running) {
        Write-Host "[skip] PostgreSQL already running on port $PostgresPort"
    } else {
        # Per-run log: a postmaster left behind by an earlier run keeps the old
        # file locked, and pg_ctl then fails with "Permission denied" after
        # waiting for its readiness timeout.
        $logPath = Join-Path $LogDir "postgres-$stamp.log"
        Invoke-Detached $PgCtl @(
            "-D", $PgData,
            "-l", $logPath,
            "-o", "-p $PostgresPort -h 127.0.0.1 -c max_locks_per_transaction=512",
            "-w", "-t", "60", "start"
        ) -OutFile (Join-Path $LogDir "pgctl-start-$stamp.log")
        Wait-PortListening -Port $PostgresPort -TimeoutSeconds 60 -What "PostgreSQL"
        Write-Ok "PostgreSQL listening on 127.0.0.1:$PostgresPort (log: $logPath)"
    }

    $oldPassword = $env:PGPASSWORD
    $oldSslMode = $env:PGSSLMODE
    $env:PGPASSWORD = $DbPassword
    # The local cluster has no TLS; without this psql fails certificate verification.
    $env:PGSSLMODE = "disable"
    try {
        $dsnArgs = @("-h", "127.0.0.1", "-p", "$PostgresPort", "-U", $DbUser, "-v", "ON_ERROR_STOP=1")

        Assert-SafeIdentifier "database user" $DbUser
        # ALTER ROLE takes an identifier, so $DbUser must not be quoted as a literal.
        Invoke-External $Psql ($dsnArgs + @("-d", "postgres", "-q", "-c",
                "ALTER ROLE $DbUser WITH LOGIN SUPERUSER PASSWORD $(Quote-SqlLiteral $DbPassword);")) | Out-Null
        Write-Ok "PostgreSQL role '$DbUser' password synchronized"

        foreach ($database in @("telesrv_main", "telesrv_v2")) {
            Assert-SafeIdentifier "database" $database
            $exists = (Invoke-External $Psql ($dsnArgs + @("-d", "postgres", "-At", "-c",
                    "SELECT 1 FROM pg_database WHERE datname = $(Quote-SqlLiteral $database);"))).Output.Trim()
            if ($exists -eq "1") {
                Write-Ok "database exists: $database"
            } else {
                Invoke-External $Createdb (@("-h", "127.0.0.1", "-p", "$PostgresPort", "-U", $DbUser, "-O", $DbUser, $database)) | Out-Null
                Write-Ok "database created: $database"
            }
        }
    } finally {
        if ($null -eq $oldPassword) { Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue }
        else { $env:PGPASSWORD = $oldPassword }
        if ($null -eq $oldSslMode) { Remove-Item Env:\PGSSLMODE -ErrorAction SilentlyContinue }
        else { $env:PGSSLMODE = $oldSslMode }
    }
}

function Stop-Postgres {
    param([string]$PgCtl)
    if (-not (Test-Path -LiteralPath (Join-Path $PgData "PG_VERSION"))) {
        Write-Host "[skip] no local PostgreSQL cluster in $PgData"
        return
    }
    if (-not $PgCtl) {
        throw "Cannot stop PostgreSQL: pg_ctl.exe not found. Re-run with -PostgresBinDir '<install>\bin'."
    }
    $status = Invoke-External $PgCtl @("-D", $PgData, "status") -AllowFailure
    if ($status.ExitCode -ne 0) {
        Write-Host "[skip] PostgreSQL already stopped"
        return
    }
    Invoke-External $PgCtl @("-D", $PgData, "-m", "fast", "-w", "-t", "60", "stop") | Out-Null
    Write-Ok "PostgreSQL stopped"
}

# -------------------------------------------------------------------- Redis

function Start-Redis {
    param([string]$RedisServer, [string]$RedisCli)
    $redisPid = Read-PidFile "redis"
    if (Get-LiveProcess -ProcessId $redisPid) {
        Write-Host "[skip] redis already running (PID $redisPid)"
    } else {
        $args = @(
            "--bind", "127.0.0.1",
            "--port", "$RedisPort",
            "--dir", $RedisData,
            "--appendonly", "yes",
            "--appendfsync", "everysec",
            "--protected-mode", "yes"
        )
        if ($RedisPassword) {
            $args += @("--requirepass", $RedisPassword)
        }
        $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
        $stdoutPath = Join-Path $LogDir "redis-$stamp.out.log"
        $stderrPath = Join-Path $LogDir "redis-$stamp.err.log"
        $proc = Start-Process -FilePath $RedisServer -ArgumentList $args -WorkingDirectory $RepoRoot `
            -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -PassThru -WindowStyle Hidden
        Save-Pid -Name "redis" -ProcessId $proc.Id
        Write-Ok "redis-server started (PID $($proc.Id), log: $stdoutPath)"
    }

    Wait-PortListening -Port $RedisPort -TimeoutSeconds 30 -What "Redis"

    $pingArgs = @("-h", "127.0.0.1", "-p", "$RedisPort")
    if ($RedisPassword) { $pingArgs += @("--no-auth-warning", "-a", $RedisPassword) }
    # Wait for Redis to finish loading its RDB/AOF before sending commands.
    $redisReadyDeadline = (Get-Date).AddSeconds(180)
    $pong = $null
    while ($true) {
        $pong = Invoke-External $RedisCli ($pingArgs + @("ping")) -AllowFailure
        if ($pong.Output.Trim() -eq "PONG") { break }
        if ((Get-Date) -ge $redisReadyDeadline) { break }
        if ($pong.Output.Trim() -eq "LOADING Redis is loading the dataset in memory") {
            Write-Host "[..] Redis is still loading its dataset into memory..." -ForegroundColor DarkGray
        }
        Start-Sleep -Milliseconds 500
    }
    if ($pong.ExitCode -ne 0 -or $pong.Output.Trim() -ne "PONG") {
        throw "Redis ping failed: $($pong.Output)"
    }
    Write-Ok "Redis PING -> PONG on 127.0.0.1:$RedisPort"
}

function Stop-Redis {
    param([string]$RedisCli)
    $redisPid = Read-PidFile "redis"
    $proc = Get-LiveProcess -ProcessId $redisPid
    if (-not $proc) {
        Write-Host "[skip] redis is not running"
        Remove-Item -LiteralPath (Join-Path $RunDir "redis.pid") -ErrorAction SilentlyContinue
        return
    }
    $shutdownArgs = @("-h", "127.0.0.1", "-p", "$RedisPort")
    if ($RedisPassword) { $shutdownArgs += @("--no-auth-warning", "-a", $RedisPassword) }
    if ($RedisCli) {
        Invoke-External $RedisCli ($shutdownArgs + @("shutdown", "nosave")) -AllowFailure | Out-Null
    } else {
        Write-Host "[warn] redis-cli not found; terminating PID $redisPid directly"
    }

    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-LiveProcess -ProcessId $redisPid)) {
            Write-Ok "redis stopped (PID $redisPid)"
            Remove-Item -LiteralPath (Join-Path $RunDir "redis.pid") -ErrorAction SilentlyContinue
            return
        }
        Start-Sleep -Milliseconds 250
    }
    Stop-Process -Id $redisPid -Force -ErrorAction SilentlyContinue
    Write-Ok "redis force-killed (PID $redisPid)"
    Remove-Item -LiteralPath (Join-Path $RunDir "redis.pid") -ErrorAction SilentlyContinue
}

# ------------------------------------------------------------------- server

function Get-ServerProcess {
    param([int]$Port)
    $byPid = @{}
    $recorded = Read-PidFile "telesrv"
    $proc = Get-LiveProcess -ProcessId $recorded
    if ($proc) { $byPid[[int]$proc.Id] = $proc }

    $listenerPid = Get-PortListenerPid -Port $Port
    if ($listenerPid) {
        $proc = Get-LiveProcess -ProcessId $listenerPid
        if (-not $proc) {
            throw "Port $Port is held by an unknown (unreadable) process PID $listenerPid"
        }
        $path = ""
        try { $path = $proc.Path } catch { $path = "" }
        $binDir = [System.IO.Path]::GetFullPath((Split-Path -Parent $ExePath))
        if ($path -and -not $path.StartsWith($binDir, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Port $Port is held by a non-repo process: PID $($proc.Id) ($($proc.ProcessName)) at '$path'"
        }
        $byPid[[int]$proc.Id] = $proc
    }
    return @($byPid.Values)
}

function Stop-Server {
    param([int]$Port)
    $processes = @(Get-ServerProcess -Port $Port)
    if ($processes.Count -eq 0) {
        Write-Host "[skip] no repo-local telesrv process found"
        Remove-Item -LiteralPath (Join-Path $RunDir "telesrv.pid") -ErrorAction SilentlyContinue
        return
    }
    foreach ($proc in $processes) {
        Write-Host "[stop] PID $($proc.Id) $($proc.ProcessName)"
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    }
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        if (@(Get-ServerProcess -Port $Port).Count -eq 0) { break }
        Start-Sleep -Milliseconds 250
    }
    Write-Ok "stopped telesrv: $($processes | ForEach-Object { $_.Id })"
    Remove-Item -LiteralPath (Join-Path $RunDir "telesrv.pid") -ErrorAction SilentlyContinue
}

function Start-Server {
    param([int]$Port)
    if (-not $SkipBuild) {
        Write-Host "[..] go build ./cmd/telesrv"
        # The relative package path resolves against the process working
        # directory, so the build has to run from the repo root.
        Push-Location $RepoRoot
        try { Invoke-External "go" @("build", "-o", $ExePath, ".\cmd\telesrv") | Out-Null }
        finally { Pop-Location }
        Write-Ok "built $ExePath"
    } elseif (-not (Test-Path -LiteralPath $ExePath)) {
        throw "Executable not found: $ExePath (drop -SkipBuild to build it)"
    }

    $database = Get-LocalDatabase
    $env:TELESRV_POSTGRES_DSN = "postgres://$([uri]::EscapeDataString($DbUser)):$([uri]::EscapeDataString($DbPassword))@127.0.0.1:$PostgresPort/$database`?sslmode=disable"
    $env:TELESRV_REDIS_ADDR = "127.0.0.1:$RedisPort"
    $env:TELESRV_REDIS_DB = "0"
    if ($RedisPassword) {
        $env:TELESRV_REDIS_PASSWORD = $RedisPassword
    } else {
        Remove-Item Env:\TELESRV_REDIS_PASSWORD -ErrorAction SilentlyContinue
    }
    $env:TELESRV_LISTEN = $Listen
    if ($AdvertiseIP) { $env:TELESRV_ADVERTISE_IP = $AdvertiseIP }

    # Admin API (port 2599) is disabled when TELESRV_ADMIN_API_ADDR is empty, and the
    # admin UI talks to it — gift imports, catalog edits, operator commands.
    $envFile = Join-Path $RepoRoot ".env"
    $adminToken = Get-DotEnvValue $envFile "TELESRV_ADMIN_API_TOKEN"
    if ($adminToken) { $env:TELESRV_ADMIN_API_TOKEN = $adminToken }
    $env:TELESRV_ADMIN_API_ADDR = "127.0.0.1:$AdminApiPort"
    $giftsDir = Get-DotEnvValue $envFile "TELESRV_OFFICIAL_GIFTS_DIR"
    if (-not $giftsDir) { $giftsDir = "data/official-gifts" }
    $env:TELESRV_OFFICIAL_GIFTS_DIR = (Join-Path $RepoRoot $giftsDir)

    # Clients verify the server RSA key. The published test identity is the one
    # patched clients ship, so it is the default for a local stack.
    $rsaKey = Initialize-ServerRsaKey -Mode $RsaIdentityMode
    $env:TELESRV_RSA_KEY = $rsaKey

    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $stdoutPath = Join-Path $LogDir "telesrv-$stamp.out.log"
    $stderrPath = Join-Path $LogDir "telesrv-$stamp.err.log"
    $proc = Start-Process -FilePath $ExePath -WorkingDirectory $RepoRoot `
        -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -PassThru -WindowStyle Hidden
    Save-Pid -Name "telesrv" -ProcessId $proc.Id

    $deadline = (Get-Date).AddSeconds($HealthTimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $proc.Refresh()
        if ($proc.HasExited) {
            $tail = ""
            if (Test-Path -LiteralPath $stderrPath) {
                $tail = (Get-Content -LiteralPath $stderrPath -Tail 40 -ErrorAction SilentlyContinue) -join "`n"
            }
            throw "telesrv exited during startup with code $($proc.ExitCode):`n$tail"
        }
        if (@(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
                Where-Object { $_.OwningProcess -eq $proc.Id }).Count -gt 0) {
            Write-Ok "telesrv PID $($proc.Id) listening on $Listen (db=$database)"
            Write-Ok "stdout: $stdoutPath"
            Write-Ok "stderr: $stderrPath"
            return
        }
        Start-Sleep -Milliseconds 400
    }
    throw "telesrv PID $($proc.Id) did not listen on port $Port within ${HealthTimeoutSeconds}s"
}

# ------------------------------------------------------------------- admin

function Get-DotEnvValue {
    param([string]$Path, [string]$Key)
    if (-not (Test-Path -LiteralPath $Path)) { return "" }
    foreach ($line in (Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith("#")) { continue }
        if ($trimmed -match "^$([regex]::Escape($Key))\s*=\s*(.*)$") { return $Matches[1].Trim() }
    }
    return ""
}

function Resolve-AdminListenAddress {
    # Precedence: -AdminListen, then TELESRV_ADMIN_UI_ADDR from .env (unless the
    # operator chose a custom -AdminPort), then loopback on -AdminPort.
    param(
        [string]$Explicit,
        [int]$Port,
        [switch]$PortExplicit,
        [string]$EnvFile
    )
    if ($Explicit) { return $Explicit }
    if (-not $PortExplicit) {
        $configured = (Get-DotEnvValue $EnvFile "TELESRV_ADMIN_UI_ADDR").Trim('"')
        if ($configured) { return $configured }
    }
    return "127.0.0.1:$Port"
}

function Set-DotEnvValue {
    # Rewrites KEY in place, or appends it when the key is absent.
    param([string]$Content, [string]$Key, [string]$Value)
    $line = "$Key=$Value"
    $pattern = "(?m)^[ \t]*$([regex]::Escape($Key))[ \t]*=.*$"
    if ($Content -match $pattern) {
        return [regex]::Replace($Content, $pattern, ($line -replace '\$', '$$$$'))
    }
    if ($Content.Length -gt 0 -and -not $Content.EndsWith("`n")) { $Content += "`n" }
    return $Content + $line + "`n"
}

function New-HexSecret {
    param([int]$Bytes = 32)
    $buffer = New-Object byte[] $Bytes
    $generator = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $generator.GetBytes($buffer) }
    finally { $generator.Dispose() }
    return [BitConverter]::ToString($buffer).Replace("-", "").ToLowerInvariant()
}

function Protect-SecretFile {
    # Owner-only ACL, same policy as scripts/new-docker-env.ps1. Best effort:
    # hardening must never block a local stack start.
    param([string]$Path)
    if ($env:OS -ne "Windows_NT") { return }
    try {
        $owner = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        $identities = @(
            $owner,
            (New-Object System.Security.Principal.SecurityIdentifier("S-1-5-18")),
            (New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544"))
        )
        foreach ($identity in $identities) {
            $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                $identity,
                [System.Security.AccessControl.FileSystemRights]::FullControl,
                [System.Security.AccessControl.AccessControlType]::Allow)
            [void]$acl.AddAccessRule($rule)
        }
        Set-Acl -LiteralPath $Path -AclObject $acl
    }
    catch {
        Write-Host "[warn] could not restrict ACL on $Path ($($_.Exception.Message))"
    }
}

function Get-LocalDatabase {
    # Branch-implied local database name: main -> telesrv_main, v2 -> telesrv_v2.
    if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot ".git"))) { return "telesrv_main" }
    $branch = (Invoke-External "git" @("branch", "--show-current") -AllowFailure).Output.Trim()
    if ($branch -eq "v2") { return "telesrv_v2" }
    if ($branch -and $branch -ne "main") {
        throw "Branch '$branch' has no implicit local database. Start with an explicit TELESRV_POSTGRES_DSN instead."
    }
    return "telesrv_main"
}

function Get-PemBody {
    param([string]$Text)
    return (($Text -split "`r?`n") | Where-Object { $_ -and $_ -notmatch '^(-----|BEGIN|END)' }) -join ''
}

function Get-DerElements {
    # Elements of the outermost DER SEQUENCE, as @{ Tag = byte; Value = byte[] }.
    param([byte[]]$Der)
    $elements = @()
    $i = 0
    if ($Der.Length -lt 2 -or $Der[0] -ne 0x30) { return $elements }
    $i = 1
    $length = [int]$Der[$i]; $i++
    if ($length -band 0x80) {
        $count = $length -band 0x7f
        $length = 0
        for ($n = 0; $n -lt $count; $n++) { $length = ($length -shl 8) -bor [int]$Der[$i]; $i++ }
    }
    $end = [Math]::Min($Der.Length, $i + $length)
    while ($i + 2 -le $end) {
        $tag = $Der[$i]; $i++
        $size = [int]$Der[$i]; $i++
        if ($size -band 0x80) {
            $count = $size -band 0x7f
            $size = 0
            for ($n = 0; $n -lt $count; $n++) { $size = ($size -shl 8) -bor [int]$Der[$i]; $i++ }
        }
        if ($i + $size -gt $Der.Length) { break }
        $value = New-Object byte[] $size
        [Array]::Copy($Der, $i, $value, 0, $size)
        $i += $size
        $elements += [pscustomobject]@{ Tag = $tag; Value = $value }
    }
    return $elements
}

function Get-RsaModulusHex {
    # Modulus of a PKCS#1 RSA PEM body (private: version,n,e,...; public: n,e),
    # as hex without leading zero padding. PS 5.1 RSA objects cannot import
    # PKCS#1, so the DER is read directly.
    param([byte[]]$Der)
    $integers = @(Get-DerElements -Der $Der | Where-Object { $_.Tag -eq 0x02 })
    if ($integers.Count -eq 0) { return "" }
    $modulus = $integers[0].Value
    if ($integers.Count -gt 2) { $modulus = $integers[1].Value }
    return (($modulus | ForEach-Object { $_.ToString("x2") }) -join "").TrimStart("0")
}

function Initialize-ServerRsaKey {
    # Mirrors deploy/docker/docker-entrypoint.sh: in test mode the published
    # test identity is installed, so patched clients (OwpenGram) that ship the
    # matching public key can complete the handshake. Without it the server
    # generates a random key no client trusts.
    param([string]$Mode)

    $keyPath = Join-Path $RepoRoot "data\server_rsa.pem"
    $assetB64 = Join-Path $RepoRoot "deploy\docker\assets\test-server-rsa.pem.b64"
    $assetPub = Join-Path $RepoRoot "deploy\docker\assets\test-server-rsa.pub"
    if ($Mode -ne "test") { return $keyPath }
    if (-not (Test-Path -LiteralPath $assetB64) -or -not (Test-Path -LiteralPath $assetPub)) {
        Write-Host "[warn] published test RSA identity not found; the server will generate its own key"
        return $keyPath
    }

    $privatePem = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String((Get-Content -LiteralPath $assetB64 -Raw).Trim()))
    $testPrivate = Get-RsaModulusHex ([Convert]::FromBase64String((Get-PemBody $privatePem)))
    $testPublic = Get-RsaModulusHex ([Convert]::FromBase64String((Get-PemBody ([IO.File]::ReadAllText($assetPub)))))

    if (Test-Path -LiteralPath $keyPath) {
        $current = Get-RsaModulusHex ([Convert]::FromBase64String((Get-PemBody ([IO.File]::ReadAllText($keyPath)))))
        if ($current -eq $testPrivate) {
            Write-Ok "server RSA identity: published test key ($keyPath)"
            return $keyPath
        }
        $backup = "$keyPath.bak-$((Get-Date).ToString('yyyyMMdd-HHmmss'))"
        Move-Item -LiteralPath $keyPath -Destination $backup
        Write-Host "[warn] existing server RSA key does not match the published test identity"
        Write-Host "[warn] moved to $backup"
    }

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $keyPath) | Out-Null
    [IO.File]::WriteAllText($keyPath, $privatePem, (New-Object Text.UTF8Encoding($false)))
    Protect-SecretFile -Path $keyPath
    Write-Ok "installed the published test RSA identity ($keyPath)"
    Write-Host "     WARNING: this private key is public. Local stacks only."
    return $keyPath
}

function Initialize-DotEnv {
    # First run: copy .env.example to .env, then fill in every key the local
    # stack needs. Secrets are generated, nothing is ever overwritten.
    param([switch]$Quiet)

    $envFile = Join-Path $RepoRoot ".env"
    $template = Join-Path $RepoRoot ".env.example"
    $created = $false
    if (-not (Test-Path -LiteralPath $envFile)) {
        if (-not (Test-Path -LiteralPath $template)) {
            throw "Env template not found: $template"
        }
        [IO.File]::WriteAllText($envFile, [IO.File]::ReadAllText($template), (New-Object Text.UTF8Encoding($false)))
        Protect-SecretFile -Path $envFile
        $created = $true
        Write-Step "Create .env from .env.example"
    }

    $database = "telesrv_main"
    try { $database = Get-LocalDatabase }
    catch { Write-Host "[warn] $($_.Exception.Message)" }

    $dsn = "postgres://$([uri]::EscapeDataString($DbUser)):$([uri]::EscapeDataString($DbPassword))@127.0.0.1:$PostgresPort/${database}?sslmode=disable"
    $defaults = [ordered]@{
        TELESRV_POSTGRES_DSN           = $dsn
        TELESRV_POSTGRES_PASSWORD      = $DbPassword
        TELESRV_REDIS_ADDR             = "127.0.0.1:$RedisPort"
        TELESRV_LISTEN                 = $Listen
        TELESRV_BLOB_BACKEND           = "localfs"
        TELESRV_BLOB_DIR               = "data/blobs"
        TELESRV_BLOB_STAGING_DIR       = "data/blob-staging"
        TELESRV_ADMIN_API_TOKEN        = New-HexSecret 32
        TELESRV_ADMIN_UI_PASSWORD      = New-HexSecret 24
        TELESRV_ADMIN_SESSION_KEY      = New-HexSecret 32
    }

    $content = [IO.File]::ReadAllText($envFile)
    $filled = @()
    foreach ($entry in $defaults.GetEnumerator()) {
        # Get-DotEnvValue returns "" for a missing key and for an empty one, so a
        # value the operator typed by hand is never touched.
        if (Get-DotEnvValue $envFile $entry.Key) { continue }
        $content = Set-DotEnvValue -Content $content -Key $entry.Key -Value $entry.Value
        $filled += $entry.Key
    }
    if ($filled.Count -gt 0) {
        [IO.File]::WriteAllText($envFile, $content, (New-Object Text.UTF8Encoding($false)))
        Protect-SecretFile -Path $envFile
        Write-Ok "generated: $($filled -join ', ')"
    }
    if (-not $Quiet) {
        Write-Ok "local config: $envFile"
    }
    if ($created -or $filled -contains "TELESRV_ADMIN_UI_PASSWORD") {
        Write-Host "     admin UI password: $(Get-DotEnvValue $envFile TELESRV_ADMIN_UI_PASSWORD)"
    }
}

function Get-RepoBinProcess {
    # Any process from this repo's bin/ directory (telesrv.exe, telesrv-admin.exe).
    param([int]$Port)
    $binDir = [System.IO.Path]::GetFullPath((Split-Path -Parent $AdminExePath))
    $listenerPid = Get-PortListenerPid -Port $Port
    if (-not $listenerPid) { return @() }
    $proc = Get-LiveProcess -ProcessId $listenerPid
    if (-not $proc) { return @() }
    $path = ""
    try { $path = $proc.Path } catch { $path = "" }
    if ($path -and -not $path.StartsWith($binDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Port $Port is held by a non-repo process: PID $($proc.Id) ($($proc.ProcessName)) at '$path'"
    }
    return @($proc)
}

function Stop-Admin {
    param([int]$Port)
    $processes = @(Get-RepoBinProcess -Port $Port)
    $recorded = Read-PidFile "telesrv-admin"
    $recordedProc = Get-LiveProcess -ProcessId $recorded
    if ($recordedProc -and ($processes -notcontains $recordedProc)) { $processes += $recordedProc }
    if ($processes.Count -eq 0) {
        Write-Host "[skip] admin is not running"
        Remove-Item -LiteralPath (Join-Path $RunDir "telesrv-admin.pid") -ErrorAction SilentlyContinue
        return
    }
    foreach ($proc in $processes) {
        Write-Host "[stop] admin PID $($proc.Id) $($proc.ProcessName)"
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    }
    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline -and (Get-LiveProcess -ProcessId $processes[0].Id)) {
        Start-Sleep -Milliseconds 250
    }
    Write-Ok "stopped admin: $($processes | ForEach-Object { $_.Id })"
    Remove-Item -LiteralPath (Join-Path $RunDir "telesrv-admin.pid") -ErrorAction SilentlyContinue
}

function Start-Admin {
    param([int]$Port, [string]$Listen)
    if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot "cmd\telesrv-admin\web\dist"))) {
        Write-Host "[warn] cmd\telesrv-admin\web\dist is missing; the UI will not be served."
        Write-Host "[warn] build it once with: cd cmd\telesrv-admin\web; npm ci; npm run build"
    }

    $envFile = Join-Path $RepoRoot ".env"
    # Never fail on a fresh clone: create .env and generate the secrets first.
    Initialize-DotEnv -Quiet
    $uiPassword = Get-DotEnvValue $envFile "TELESRV_ADMIN_UI_PASSWORD"
    $apiToken = Get-DotEnvValue $envFile "TELESRV_ADMIN_API_TOKEN"
    $sessionKey = Get-DotEnvValue $envFile "TELESRV_ADMIN_SESSION_KEY"
    $missing = @()
    if (-not $uiPassword) { $missing += "TELESRV_ADMIN_UI_PASSWORD" }
    if (-not $apiToken) { $missing += "TELESRV_ADMIN_API_TOKEN" }
    if (-not $sessionKey) { $missing += "TELESRV_ADMIN_SESSION_KEY" }
    if ($missing.Count -gt 0) {
        throw "Admin UI is not configured: set $($missing -join ', ') in $envFile"
    }

    if (-not $SkipBuild) {
        Write-Host "[..] go build ./cmd/telesrv-admin"
        Push-Location $RepoRoot
        try { Invoke-External "go" @("build", "-o", $AdminExePath, ".\cmd\telesrv-admin") | Out-Null }
        finally { Pop-Location }
        Write-Ok "built $AdminExePath"
    } elseif (-not (Test-Path -LiteralPath $AdminExePath)) {
        throw "Admin executable not found: $AdminExePath (drop -SkipBuild to build it)"
    }

    if (-not $Listen) { $Listen = "127.0.0.1:$Port" }
    $env:TELESRV_ADMIN_UI_ADDR = $Listen
    $env:TELESRV_ADMIN_API_ADDR = "127.0.0.1:$AdminApiPort"
    $env:TELESRV_ADMIN_UI_PASSWORD = $uiPassword
    $env:TELESRV_ADMIN_API_TOKEN = $apiToken
    $env:TELESRV_ADMIN_SESSION_KEY = $sessionKey
    $env:TELESRV_BLOB_BACKEND = (Get-DotEnvValue $envFile "TELESRV_BLOB_BACKEND")
    if (-not $env:TELESRV_BLOB_BACKEND) { $env:TELESRV_BLOB_BACKEND = "localfs" }
    $blobDir = Get-DotEnvValue $envFile "TELESRV_BLOB_DIR"
    if (-not $blobDir) { $blobDir = "data/blobs" }
    $stagingDir = Get-DotEnvValue $envFile "TELESRV_BLOB_STAGING_DIR"
    if (-not $stagingDir) { $stagingDir = "data/blob-staging" }
    $env:TELESRV_BLOB_DIR = (Join-Path $RepoRoot $blobDir)
    $env:TELESRV_BLOB_STAGING_DIR = (Join-Path $RepoRoot $stagingDir)

    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $stdoutPath = Join-Path $LogDir "telesrv-admin-$stamp.out.log"
    $stderrPath = Join-Path $LogDir "telesrv-admin-$stamp.err.log"
    $proc = Start-Process -FilePath $AdminExePath -WorkingDirectory $RepoRoot `
        -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -PassThru -WindowStyle Hidden
    Save-Pid -Name "telesrv-admin" -ProcessId $proc.Id

    $deadline = (Get-Date).AddSeconds($HealthTimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $proc.Refresh()
        if ($proc.HasExited) {
            Start-Sleep -Milliseconds 500
            $errText = ""
            if (Test-Path -LiteralPath $stderrPath) {
                $errText = (Get-Content -LiteralPath $stderrPath -Tail 30 -ErrorAction SilentlyContinue) -join "`n"
            }
            throw "telesrv-admin exited during startup (code $($proc.ExitCode)):`n$errText"
        }
        if (@(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
                Where-Object { $_.OwningProcess -eq $proc.Id }).Count -gt 0) {
            Write-Ok "telesrv-admin PID $($proc.Id) listening on $Listen (API $AdminApiPort)"
            Write-Ok "stderr: $stderrPath"
            return
        }
        Start-Sleep -Milliseconds 400
    }
    throw "telesrv-admin PID $($proc.Id) did not listen on $Listen within ${HealthTimeoutSeconds}s"
}

# -------------------------------------------------------------------- status

function Show-Status {
    param([int]$Port, [string]$AdminListen)
    Write-Host "telesrv  port ${Port}: $(if (Test-PortListening -Port $Port) { 'listening, PID ' + (Get-PortListenerPid -Port $Port) } else { 'stopped' })"
    if (-not $SkipAdmin) {
        $adminPort = Get-ListenPort $AdminListen
        $adminPid = Get-PortListenerPid -Port $adminPort
        Write-Host "admin UI ${AdminListen}: $(if ($adminPid) { "listening, PID $adminPid" } else { 'stopped' })"
        $adminApiPid = Get-PortListenerPid -Port $AdminApiPort
        Write-Host "adminAPI port ${AdminApiPort}: $(if ($adminApiPid) { "listening, PID $adminApiPid" } else { 'stopped' })"
    }
    $pgPid = Get-PortListenerPid -Port $PostgresPort
    Write-Host "postgres port ${PostgresPort}: $(if ($pgPid) { "listening, PID $pgPid" } else { 'stopped' })"
    $redisPid = Get-PortListenerPid -Port $RedisPort
    Write-Host "redis    port ${RedisPort}: $(if ($redisPid) { "listening, PID $redisPid" } else { 'stopped' })"
    Write-Host "data root: $DataRoot"
}

# ---------------------------------------------------------------------- main

New-Item -ItemType Directory -Force -Path $DataRoot, $RedisData, $LogDir, $RunDir | Out-Null
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $ExePath) | Out-Null
$ListenPort = Get-ListenPort $Listen
$AdminListenAddress = Resolve-AdminListenAddress -Explicit $AdminListen -Port $AdminPort `
    -PortExplicit:($PSBoundParameters.ContainsKey("AdminPort")) -EnvFile (Join-Path $RepoRoot ".env")
$AdminListenPort = Get-ListenPort $AdminListenAddress

$pgDir = $null
$redisDir = $null
if ($Action -eq "setup") {
    Write-Step "Install portable PostgreSQL $PostgresVersion-$PostgresBuild and Redis $RedisVersion (~330 MB, once)"
    Install-PortableStack -ToolsDir $ToolsDir -PostgresVersion $PostgresVersion -PostgresBuild $PostgresBuild -RedisVersion $RedisVersion
    Write-Host ""
    Write-Ok "action 'setup' finished"
    exit 0
}

$portableDirs = @((Join-Path $ToolsDir "postgres\bin"), (Join-Path $ToolsDir "redis"))

try {
# Everything below runs from the repo root: git, go and the relative paths used
# by the binaries depend on it, no matter where the script was launched from.
Push-Location $RepoRoot
try {
if ($Action -eq "start" -or $Action -eq "restart") {
    Initialize-DotEnv
    Write-Step "Locate native PostgreSQL / Redis"
    $pgDir = Resolve-BinDir -Explicit $PostgresBinDir -ExeNames @("pg_ctl.exe") `
        -SearchRoots (@(
            "C:\Program Files\PostgreSQL\17\bin",
            "C:\Program Files\PostgreSQL\16\bin",
            "C:\Program Files\PostgreSQL\15\bin"
        ) + $portableDirs) -Hint "Run '-Action setup' to install portable binaries, or pass -PostgresBinDir '<install>\bin'" `
        -AllowMissing:$NoPortable.IsPresent -AutoInstall:$(-not $NoPortable.IsPresent)
    if ($pgDir) { Write-Ok "postgres: $pgDir" }
    $redisDir = Resolve-BinDir -Explicit $RedisBinDir -ExeNames @("redis-server.exe") `
        -SearchRoots (@(
            "C:\Program Files\Redis",
            "C:\Program Files\Redis-x64",
            "C:\Redis",
            "C:\ProgramData\chocolatey\bin"
        ) + $portableDirs) -Hint "Run '-Action setup' to install portable binaries, or pass -RedisBinDir '<install>'" `
        -AllowMissing:$NoPortable.IsPresent -AutoInstall:$(-not $NoPortable.IsPresent)
    if ($redisDir) { Write-Ok "redis: $redisDir" }
    if (-not $pgDir -or -not $redisDir) {
        throw "PostgreSQL and Redis are required for '$Action'. Run '-Action setup' first, or pass -PostgresBinDir / -RedisBinDir."
    }
} elseif ($Action -eq "stop") {
    Write-Step "Locate native PostgreSQL / Redis"
    $pgDir = Resolve-BinDir -Explicit $PostgresBinDir -ExeNames @("pg_ctl.exe") `
        -SearchRoots (@("C:\Program Files\PostgreSQL") + $portableDirs) -Hint "Pass -PostgresBinDir '<install>\bin'" -AllowMissing
    $redisDir = Resolve-BinDir -Explicit $RedisBinDir -ExeNames @("redis-server.exe") `
        -SearchRoots (@("C:\Program Files\Redis", "C:\Program Files\Redis-x64", "C:\Redis") + $portableDirs) `
        -Hint "Pass -RedisBinDir '<install>'" -AllowMissing
}

switch ($Action) {
        "start" {
            Write-Step "Start PostgreSQL"
            Start-Postgres -PgCtl (Join-Path $pgDir "pg_ctl.exe") -InitDb (Join-Path $pgDir "initdb.exe") `
                -Psql (Join-Path $pgDir "psql.exe") -Createdb (Join-Path $pgDir "createdb.exe")

            Write-Step "Start Redis"
            Start-Redis -RedisServer (Join-Path $redisDir "redis-server.exe") -RedisCli (Join-Path $redisDir "redis-cli.exe")

            Write-Step "Build and start telesrv"
            Stop-Server -Port $ListenPort
            Start-Server -Port $ListenPort

            if ($SkipAdmin) {
                Write-Host "[skip] telesrv-admin (-SkipAdmin)"
            } else {
                Write-Step "Build and start telesrv-admin"
                Stop-Admin -Port $AdminListenPort
                Start-Admin -Port $AdminListenPort -Listen $AdminListenAddress
            }
        }
        "stop" {
            Write-Step "Stop telesrv"
            Stop-Server -Port $ListenPort
            if (-not $OnlyServer) {
                if (-not $SkipAdmin) {
                    Write-Step "Stop telesrv-admin"
                    Stop-Admin -Port $AdminListenPort
                }
                Write-Step "Stop Redis"
                if ($redisDir) { Stop-Redis -RedisCli (Join-Path $redisDir "redis-cli.exe") }
                else { Stop-Redis -RedisCli $null }
                Write-Step "Stop PostgreSQL"
                if ($pgDir) { Stop-Postgres -PgCtl (Join-Path $pgDir "pg_ctl.exe") }
                else { Stop-Postgres -PgCtl $null }
            }
        }
        "restart" {
            $forwarded = @{}
            foreach ($entry in $PSBoundParameters.GetEnumerator()) {
                if ($entry.Key -ne "Action") { $forwarded[$entry.Key] = $entry.Value }
            }
            $forwarded["Action"] = "start"
            & $PSCommandPath @forwarded
        }
"status" {
        Show-Status -Port $ListenPort -AdminListen $AdminListenAddress
    }
}
} finally {
    Pop-Location
}
} catch {
    Write-Host ""
    Write-Host "[error] $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "[error] logs: $LogDir" -ForegroundColor DarkGray
    exit 1
}

Write-Host ""
Write-Ok "action '$Action' finished"