# Fork-only integration test on a disposable GitHub-hosted Windows runner.
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_REPOSITORY -ne 'yue4569/BackupX' -or
    $env:GITHUB_REF -ne 'refs/heads/test/windows-sqlserver-vdi' -or
    $env:BX_RUNNER_ENVIRONMENT -ne 'github-hosted' -or -not $IsWindows) {
    throw 'This check requires the dedicated hosted Windows job.'
}
$instance = 'BXVDI'
$service = 'MSSQL$' + $instance
$instances = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL'
if ((Get-Service -Name $service -ErrorAction SilentlyContinue) -or
    (Get-ItemPropertyValue -Path $instances -Name $instance -ErrorAction SilentlyContinue)) {
    throw 'Refusing to use a pre-existing instance.'
}
$worker = (Get-Command backupx-sqlvdi.exe -CommandType Application).Source
if ($worker -ne (Join-Path $env:RUNNER_TEMP 'vdi\Release\backupx-sqlvdi.exe')) {
    throw 'The worker on PATH does not match this build.'
}
$media = Join-Path $env:RUNNER_TEMP 'SQLEXPR_x64_ENU.exe'
$extracted = Join-Path $env:RUNNER_TEMP 'bx-sql-media'
$url = 'https://download.microsoft.com/download/dea8c210-c44a-4a9d-9d80-0c81578860c5/ENU/SQLEXPR_x64_ENU.exe'
curl.exe --fail --silent --show-error --location --retry 3 --max-time 360 $url -o $media
if ($LASTEXITCODE) { throw 'SQL Server Express download failed.' }
$signature = Get-AuthenticodeSignature -LiteralPath $media
if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '^CN=Microsoft Corporation,') {
    throw 'Microsoft signature verification failed.'
}
Write-Host "Verified Microsoft media $((Get-FileHash $media -Algorithm SHA256).Hash)"
$extract = Start-Process -FilePath $media -ArgumentList @('/q', "/x:`"$extracted`"") -WindowStyle Hidden -Wait -PassThru
if ($extract.ExitCode) { throw "Media extraction failed ($($extract.ExitCode))." }
$windowsUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$setupArgs = @(
    '/Q', '/IACCEPTSQLSERVERLICENSETERMS', '/ACTION=Install', '/FEATURES=SQLENGINE',
    '/UpdateEnabled=False', "/INSTANCENAME=$instance", "/SQLSYSADMINACCOUNTS=`"$windowsUser`"",
    '/SQLSVCSTARTUPTYPE=Automatic', '/TCPENABLED=0', '/NPENABLED=0'
)
$setup = Start-Process -FilePath (Join-Path $extracted 'setup.exe') -ArgumentList $setupArgs -WindowStyle Hidden -Wait -PassThru
if ($setup.ExitCode -notin 0,3010) {
    Get-ChildItem "$env:ProgramFiles\Microsoft SQL Server\*\Setup Bootstrap\Log\Summary.txt" |
        ForEach-Object { Select-String -LiteralPath $_.FullName -Pattern 'Final result:|Exit code|Exit message:|Error description:' }
    throw "SQL setup failed ($($setup.ExitCode))."
}
try {
    $id = Get-ItemPropertyValue -LiteralPath $instances -Name $instance
    if ($id -notmatch '^MSSQL17\.BXVDI$') { throw "Unexpected instance ID $id" }
    $engine = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$id\MSSQLServer"
    $tcp = "$engine\SuperSocketNetLib\Tcp"
    $port = 15433
    $loopback = 0
    foreach ($key in Get-ChildItem -LiteralPath $tcp) {
        if ($key.PSChildName -notmatch '^IP\d+$') { continue }
        $ip = Get-ItemPropertyValue -LiteralPath $key.PSPath -Name IpAddress
        $enable = $ip -in '127.0.0.1','::1'
        Set-ItemProperty -LiteralPath $key.PSPath -Name Enabled -Value ([int]$enable)
        if ($enable) {
            Set-ItemProperty -LiteralPath $key.PSPath -Name TcpDynamicPorts -Value ''
            Set-ItemProperty -LiteralPath $key.PSPath -Name TcpPort -Value "$port"
            $loopback++
        }
    }
    if (!$loopback) { throw 'No loopback addresses configured.' }
    Set-ItemProperty -LiteralPath $tcp -Name ListenOnAllIPs -Value 0
    Set-ItemProperty -LiteralPath $tcp -Name Enabled -Value 1
    Set-ItemProperty -LiteralPath $engine -Name LoginMode -Value 2
    Restart-Service -Name $service
    $connection = [System.Data.SqlClient.SqlConnection]::new("Server=tcp:127.0.0.1,$port;Database=master;Integrated Security=true;Encrypt=true;TrustServerCertificate=true;Connect Timeout=4;Pooling=false")
    for ($attempt = 1; $attempt -le 20; $attempt++) {
        try { $connection.Open(); break } catch {
            if ($attempt -eq 20) { throw }
            Start-Sleep -Seconds 3
        }
    }
    $sql = $connection.CreateCommand()
    $sql.CommandText = "SELECT CONVERT(nvarchar(128),SERVERPROPERTY('InstanceName'))"
    if ($sql.ExecuteScalar() -ne $instance) { throw 'Unexpected SQL Server instance.' }
    $sql.CommandText = 'SELECT @@VERSION'
    Write-Host $sql.ExecuteScalar()

    # Capture the original worker's handshake without a text reader normalizing CRLF.
    $start = [System.Diagnostics.ProcessStartInfo]::new($worker)
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.CreateNoWindow = $true
    $device = 'BackupX-' + [guid]::NewGuid().ToString()
    foreach ($arg in @('backup', $device, (Join-Path $env:RUNNER_TEMP 'probe.bak'), $instance)) {
        $start.ArgumentList.Add($arg)
    }
    $probe = [System.Diagnostics.Process]::Start($start)
    try {
        $bytes = [System.Collections.Generic.List[byte]]::new()
        $buffer = [byte[]]::new(1)
        do {
            $read = $probe.StandardOutput.BaseStream.ReadAsync($buffer, 0, 1)
            if (!$read.Wait(15000) -or $read.Result -ne 1) { throw 'No readiness message.' }
            $bytes.Add($buffer[0])
        } while ($buffer[0] -ne 10 -and $bytes.Count -lt 128)
        Write-Host "Original VDI handshake (hex): $([Convert]::ToHexString($bytes.ToArray()))"
        if ([Text.Encoding]::ASCII.GetString($bytes.ToArray()) -cne "BACKUPX_SQLVDI_READY`r`n") {
            throw 'The original worker did not reproduce the CRLF mismatch.'
        }
    } finally {
        $probe.StandardInput.Close()
        if (!$probe.WaitForExit(10000)) { $probe.Kill($true); $probe.WaitForExit() }
        $probe.Dispose()
    }

    # Change only the temporary worker's stdout translation. Keep the checkout,
    # Go parser, original integration test and SQL Server instance unchanged.
    $source = Join-Path $env:RUNNER_TEMP 'binary-source'
    $build = Join-Path $env:RUNNER_TEMP 'binary-build'
    Copy-Item -LiteralPath 'native/sqlvdi' -Destination $source -Recurse
    $cpp = Join-Path $source 'main.cpp'
    $body = [IO.File]::ReadAllText($cpp)
    $marker = 'std::thread(watchControlPipe).detach();'
    if ($body.Split($marker, [StringSplitOptions]::None).Count -ne 2) { throw 'Unexpected worker source.' }
    $change = 'if (_setmode(_fileno(stdout), _O_BINARY) == -1) throw std::runtime_error("set stdout binary failed");'
    [IO.File]::WriteAllText($cpp, $body.Replace($marker, $marker + "`n        " + $change))
    cmake -S $source -B $build -A x64 "-DSQLVDI_SDK_DIR=$env:RUNNER_TEMP/vdi/sdk"
    if ($LASTEXITCODE) { throw 'Configure failed.' }
    cmake --build $build --config Release
    if ($LASTEXITCODE) { throw 'Build failed.' }
    # Keep the original PATH and verify the selected executable by content.
    $binaryWorker = Join-Path $build 'Release\backupx-sqlvdi.exe'
    $expected = (Get-FileHash -LiteralPath $binaryWorker -Algorithm SHA256).Hash
    Copy-Item -LiteralPath $binaryWorker -Destination $worker -Force
    $selected = (Get-Command backupx-sqlvdi.exe -CommandType Application).Source
    if ((Get-FileHash -LiteralPath $selected -Algorithm SHA256).Hash -ne $expected) {
        throw 'Selected executable does not match the new build.'
    }
    Write-Host 'Testing the unchanged Go client with Windows binary stdout.'
    $password = 'Bx!9a' + [Convert]::ToHexString([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(24))
    Write-Host "::add-mask::$password"
    $sql.CommandText = "CREATE LOGIN [bxtest] WITH PASSWORD = '$password'; ALTER SERVER ROLE [sysadmin] ADD MEMBER [bxtest];"
    [void]$sql.ExecuteNonQuery()
    $env:BACKUPX_SQLSERVER_INTEGRATION = '1'
    $env:BACKUPX_SQLSERVER_TEST_INSTANCE = $instance
    $env:BACKUPX_SQLSERVER_TEST_PORT = "$port"
    $env:BACKUPX_SQLSERVER_TEST_USER = 'bxtest'
    $env:BACKUPX_SQLSERVER_TEST_PASSWORD = $password
    $env:BACKUPX_SQLSERVER_TEST_TRUST_CERTIFICATE = '1'
    Set-Location server
    go version
    $result = go test -timeout 12m -count=1 -json -run '^TestSQLServerVDIRoundTrip$' ./internal/backup
    $code = $LASTEXITCODE
    $events = $result | ConvertFrom-Json
    $events | Where-Object Action -eq 'output' | ForEach-Object { Write-Host $_.Output.TrimEnd() }
    $passed = $events | Where-Object { $_.Test -eq 'TestSQLServerVDIRoundTrip' -and $_.Action -eq 'pass' }
    if ($code -ne 0 -or !$passed) { throw 'The real VDI round trip failed or was skipped.' }
    $sql.CommandText = "SELECT COUNT(*) FROM msdb.dbo.restorehistory WHERE destination_database_name LIKE 'backupx[_]vdi[_]it[_]%'"
    if ([int]$sql.ExecuteScalar() -lt 1) { throw 'No matching restore in SQL Server history.' }
    $sql.CommandText = "SELECT COUNT(*) FROM sys.databases WHERE name LIKE 'backupx[_]vdi[_]it[_]%'"
    if ([int]$sql.ExecuteScalar() -ne 0) { throw 'The test left a database behind.' }
    Write-Host 'Verified backup, restore, probe row, DBCC CHECKDB, restore history and cleanup.'
} finally {
    $env:BACKUPX_SQLSERVER_TEST_PASSWORD = $null
    if ($connection) { $connection.Dispose() }
    Stop-Service -Name $service -ErrorAction Continue
}
