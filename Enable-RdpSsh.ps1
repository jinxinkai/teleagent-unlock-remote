<#
.SYNOPSIS
    Enable Remote Desktop (RDP) and OpenSSH Server on Windows Server, idempotently.

.DESCRIPTION
    One script that turns this machine into a remotely reachable host:
      * RDP  : fDenyTSConnections=0, RDP-Tcp listener parameters, self-signed RDP
               certificate, firewall rules, TermService (auto start) and a real
               listener / X.224 handshake verification.
      * SSH  : OpenSSH Server (Windows capability first, GitHub Win32-OpenSSH
               fallback when the capability source is broken), sshd_config,
               host keys, service + firewall + banner verification.

    Every step is idempotent: re-running the script only fixes what drifted.
    Exit code is 0 when both RDP and SSH pass verification, 1 otherwise.

.PARAMETER RdpPort
    TCP port the RDP listener should use (default 3389).

.PARAMETER SshPort
    TCP port sshd should listen on (default 22).

.PARAMETER RdpServiceAccount
    Account TermService runs under. Default LocalSystem.
    NOTE: on hardened images NT AUTHORITY\NetworkService can fail to create the
    listener (Event ID 17 / 0x80070005). The script detects that and falls back
    to LocalSystem unless -NoAccountFallback is used.

.PARAMETER PasswordAuthentication
    yes/no for sshd password logon (default yes).

.PARAMETER DefaultShell
    powershell | cmd | <path to shell executable>. Applied for SSH sessions.

.PARAMETER AllowedSourceAddress
    Optional list of remote addresses (e.g. 203.0.113.10, 10.0.0.0/24) applied to
    both RDP and SSH firewall rules. Without it the ports are open to any source.

.PARAMETER OpenSshVersion
    GitHub release tag used by the Win32-OpenSSH fallback.

.PARAMETER VerifyOnly
    Do not change anything, just run the verification and report.

.EXAMPLE
    .\Enable-RdpSsh.ps1

.EXAMPLE
    .\Enable-RdpSsh.ps1 -RdpPort 13389 -SshPort 2222 -AllowedSourceAddress 203.0.113.10

.NOTES
    Part of the teleagent-unlock-remote project.
    Tested on Windows Server 2022 (10.0.20348). Must run elevated.
#>
[CmdletBinding()]
param(
    [int]$RdpPort = 3389,
    [int]$SshPort = 22,
    [ValidateSet('LocalSystem', 'NetworkService')]
    [string]$RdpServiceAccount = 'LocalSystem',
    [switch]$NoAccountFallback,
    [ValidateSet('yes', 'no')]
    [string]$PasswordAuthentication = 'yes',
    [string]$DefaultShell = 'powershell',
    [string[]]$AllowedSourceAddress = @(),
    [string]$SshInstallRoot = 'C:\Program Files\OpenSSH',
    [string]$OpenSshVersion = 'v10.4.0.0p1-Preview',
    [switch]$SkipRdp,
    [switch]$SkipSsh,
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# ---------------------------------------------------------------- infrastructure
$script:Failures = New-Object System.Collections.Generic.List[string]
$script:SshRoot = $SshInstallRoot
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$LogDir = Join-Path $env:ProgramData 'RdpSshSetup'
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
$script:LogFile = Join-Path $LogDir ('setup-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'OK', 'WARN', 'ERR', 'STEP')][string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'OK'   { Write-Host $line -ForegroundColor Green }
        'WARN' { Write-Host $line -ForegroundColor Yellow }
        'ERR'  { Write-Host $line -ForegroundColor Red }
        'STEP' { Write-Host $line -ForegroundColor Cyan }
        default { Write-Host $line }
    }
    Add-Content -Path $script:LogFile -Value $line -Encoding UTF8
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-Native {
    param([string]$FilePath, [string[]]$Arguments = @(), [switch]$AllowFail)
    $out = & $FilePath @Arguments 2>&1 | Out-String
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFail) {
        Write-Log ("{0} {1} exited {2}: {3}" -f $FilePath, ($Arguments -join ' '), $code, $out.Trim()) 'WARN'
    }
    return [pscustomobject]@{ ExitCode = $code; Output = $out.Trim() }
}

function Set-RegValue {
    param([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord')
    if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
    $current = $null
    try { $current = (Get-ItemProperty -Path $Path -Name $Name -ErrorAction Stop).$Name } catch { }
    $same = $false
    if ($null -ne $current) {
        if ($Value -is [array]) { $same = (($current -join "`0") -eq ($Value -join "`0")) }
        else { $same = ("$current" -eq "$Value") }
    }
    if (-not $same) {
        if ($Type -eq 'MultiString') {
            Set-ItemProperty -Path $Path -Name $Name -Value ([string[]]$Value) -Type MultiString
        }
        elseif ($Type -eq 'Binary') {
            Set-ItemProperty -Path $Path -Name $Name -Value ([byte[]]$Value) -Type Binary
        }
        else {
            Set-ItemProperty -Path $Path -Name $Name -Value $Value -Type $Type
        }
        Write-Log "  set $Name = $($Value -join ',')"
    }
}

# ==================================================================== RDP =====
function Set-RdpRegistry {
    Write-Log 'Configuring RDP registry values' 'STEP'
    $tsRoot = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    $rdpTcp = Join-Path $tsRoot 'WinStations\RDP-Tcp'

    Set-RegValue $tsRoot 'fDenyTSConnections' 0
    Set-RegValue $tsRoot 'TSUserEnabled' 1
    Set-RegValue $rdpTcp 'PortNumber' $RdpPort
    Set-RegValue $rdpTcp 'UserAuthentication' 1
    Set-RegValue $rdpTcp 'SecurityLayer' 2
    Set-RegValue $rdpTcp 'MinEncryptionLevel' 2

    # Repair RequiredPrivileges if a previous edit turned it into REG_SZ;
    # the SCM rejects a wrong type with "The parameter is incorrect".
    $svcKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService'
    $rk = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Services\TermService', $true)
    try {
        $kind = $rk.GetValueKind('RequiredPrivileges')
        if ($kind -ne [Microsoft.Win32.RegistryValueKind]::MultiString) {
            Write-Log '  RequiredPrivileges had a wrong registry type, repairing' 'WARN'
            $rk.SetValue('RequiredPrivileges', [string[]]@(
                    'SeAssignPrimaryTokenPrivilege', 'SeAuditPrivilege', 'SeChangeNotifyPrivilege',
                    'SeCreateGlobalPrivilege', 'SeImpersonatePrivilege', 'SeIncreaseQuotaPrivilege'),
                [Microsoft.Win32.RegistryValueKind]::MultiString)
        }
    }
    catch { } # value absent -> nothing to repair
    finally { if ($rk) { $rk.Close() } }
    if (Test-Path $svcKey) { Set-RegValue $svcKey 'Start' 2 }
}

function Get-RdpCertificateKeyFile {
    param([System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate)
    $names = @()
    try {
        $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($Certificate)
        if ($rsa -and $rsa.Key -and $rsa.Key.UniqueName) { $names += [string]$rsa.Key.UniqueName }
    }
    catch { }
    try {
        if ($Certificate.PrivateKey) {
            $names += [string]$Certificate.PrivateKey.CspKeyContainerInfo.UniqueKeyContainerName
        }
    }
    catch { }

    foreach ($name in ($names | Where-Object { $_ } | Select-Object -Unique)) {
        foreach ($dir in @(
                (Join-Path $env:ProgramData 'Microsoft\Crypto\RSA\MachineKeys'),
                (Join-Path $env:ProgramData 'Microsoft\Crypto\Keys'))) {
            if (-not (Test-Path $dir)) { continue }
            $path = Join-Path $dir $name
            if (Test-Path $path) { return $path }
        }
    }
    return $null
}

function Grant-RdpCertificateKeyAccess {
    param([System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate)
    if (-not $Certificate) { return }
    $keyFile = Get-RdpCertificateKeyFile -Certificate $Certificate
    if (-not $keyFile) {
        Write-Log ("  private key file for {0} not found, ACL unchanged" -f $Certificate.Thumbprint)
        return
    }
    # A certificate created by New-SelfSignedCertificate gets a protected key ACL
    # with only SYSTEM and Administrators.  The RDP stack also reads the key as
    # NETWORK SERVICE and NT SERVICE\SessionEnv; without those ACEs the listener
    # accepts TCP but resets every X.224/TLS handshake.  Grant on the key FILE,
    # not on the parent folder (folder inheritance does not reach these files).
    $icaclsArgs = @(
        $keyFile,
        '/grant', '*S-1-5-18:(F)',
        '/grant', '*S-1-5-32-544:(F)',
        '/grant', '*S-1-5-20:(R)',
        '/grant', '*S-1-5-80-4022436659-1090538466-1613889075-870485073-3428993833:(F)',
        '/grant', '*S-1-5-80-446051430-1559341753-4161941529-1950928533-810483104:(R)',
        '/grant', '*S-1-5-80-2014626298-1656748749-3847481816-918933055-2469338456:(R)'
    )
    $result = Invoke-Native 'icacls.exe' $icaclsArgs -AllowFail
    if ($result.ExitCode -eq 0) {
        Write-Log ("  private key ACL ensured: {0}" -f (Split-Path -Leaf $keyFile))
    }
    else {
        Write-Log ("  private key ACL update failed ({0}): {1}" -f $result.ExitCode, $result.Output) 'WARN'
    }
}

function Repair-RdpCertificateBinding {
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey(
        'SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp', $true)
    if (-not $key) { return }
    try {
        if ($key.GetValueNames() -notcontains 'SSLCertificateSHA1Hash') { return }
        $kind = $key.GetValueKind('SSLCertificateSHA1Hash')
        $raw = $key.GetValue('SSLCertificateSHA1Hash', $null,
            [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $thumbprint = if ($raw -is [byte[]]) {
            ($raw | ForEach-Object { $_.ToString('X2') }) -join ''
        }
        else { ([string]$raw).Trim() }
        $known = @(Get-ChildItem 'Cert:\LocalMachine\Remote Desktop', 'Cert:\LocalMachine\My' -ErrorAction SilentlyContinue |
            Where-Object { $_.Thumbprint -eq $thumbprint -and $_.HasPrivateKey -and $_.NotAfter -gt (Get-Date) })
        if ($kind -ne [Microsoft.Win32.RegistryValueKind]::Binary -or $known.Count -eq 0) {
            Write-Log ("  stale SSLCertificateSHA1Hash '{0}' removed" -f $thumbprint) 'WARN'
            $key.DeleteValue('SSLCertificateSHA1Hash', $false)
        }
    }
    finally { $key.Close() }
}

function Ensure-RdpCertificate {
    Write-Log 'Checking RDP certificate (Remote Desktop store)' 'STEP'
    Repair-RdpCertificateBinding
    $hostname = $env:COMPUTERNAME
    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store('Remote Desktop', 'LocalMachine')
    $store.Open('ReadWrite')
    try {
        # Remove old SHA-1 certificates created by earlier versions of this
        # script: hardened Server 2022 / Schannel policy can reject SHA-1
        # certificates during the RDP TLS handshake (listener up, connection reset).
        foreach ($old in @($store.Certificates | Where-Object {
                    $_.Subject -eq "CN=$hostname" -and
                    $_.SignatureAlgorithm.Value -eq '1.2.840.113549.1.1.5'
                })) {
            Write-Log ("  removing SHA1 RDP certificate: {0}" -f $old.Thumbprint) 'WARN'
            try { $store.Remove($old) } catch { Write-Log ("  failed to remove {0}: {1}" -f $old.Thumbprint, $_.Exception.Message) 'WARN' }
        }

        $valid = @($store.Certificates | Where-Object {
                $_.HasPrivateKey -and
                $_.NotAfter -gt (Get-Date).AddDays(30) -and
                $_.Subject -eq "CN=$hostname" -and
                $_.SignatureAlgorithm.Value -ne '1.2.840.113549.1.1.5'
            })
        if ($valid.Count -gt 0) {
            # Repair the private-key ACL on every live certificate in the store:
            # certificates created by older versions of this script are missing the
            # NETWORK SERVICE / SessionEnv ACEs and cause handshake resets.
            foreach ($c in @($store.Certificates | Where-Object {
                        $_.HasPrivateKey -and $_.NotAfter -gt (Get-Date)
                    })) {
                Grant-RdpCertificateKeyAccess -Certificate $c
            }
            Write-Log ("  certificate present: {0} (expires {1:yyyy-MM-dd}, sigAlg {2})" -f
                $valid[0].Thumbprint, $valid[0].NotAfter, $valid[0].SignatureAlgorithm.FriendlyName) 'OK'
            return $valid[0]
        }
        Write-Log '  no usable certificate, creating a self-signed one' 'WARN'
        $cert = New-SelfSignedCertificate -DnsName $hostname -CertStoreLocation 'Cert:\LocalMachine\My' `
            -KeyAlgorithm RSA -KeyLength 2048 -KeyExportPolicy NonExportable `
            -Provider 'Microsoft RSA SChannel Cryptographic Provider' -HashAlgorithm SHA256 `
            -NotAfter (Get-Date).AddYears(5) -ErrorAction Stop
        $store.Add($cert)
        Write-Log ("  created and published: {0}" -f $cert.Thumbprint) 'OK'
        Grant-RdpCertificateKeyAccess -Certificate $cert

        # Pin the listener to the certificate we just created and fixed.
        $thumbBytes = New-Object byte[] ($cert.Thumbprint.Length / 2)
        for ($i = 0; $i -lt $thumbBytes.Length; $i++) {
            $thumbBytes[$i] = [Convert]::ToByte($cert.Thumbprint.Substring($i * 2, 2), 16)
        }
        Set-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' `
            'SSLCertificateSHA1Hash' $thumbBytes 'Binary'
        return $cert
    }
    finally { $store.Close() }
}

function Set-RdpFirewall {
    Write-Log 'Configuring RDP firewall rules' 'STEP'
    # '@FirewallAPI.dll,-28752' is the language neutral group id of "Remote Desktop".
    $builtin = @(Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction SilentlyContinue)
    foreach ($rule in $builtin) {
        if (-not $rule.Enabled -or $rule.Direction -ne 'Inbound' -or $rule.Action -ne 'Allow') {
            Enable-NetFirewallRule -Name $rule.Name -ErrorAction SilentlyContinue
        }
        if ($AllowedSourceAddress.Count -gt 0) {
            Set-NetFirewallRule -Name $rule.Name -RemoteAddress $AllowedSourceAddress -ErrorAction SilentlyContinue
        }
    }
    Write-Log ("  built-in Remote Desktop rules: {0}" -f $builtin.Count)

    $tcpName = "RDP-Tcp-$RdpPort"
    $existing = Get-NetFirewallRule -Name $tcpName -ErrorAction SilentlyContinue
    if (-not $existing) {
        $params = @{
            Name = $tcpName; DisplayName = "Remote Desktop - TCP $RdpPort"
            Direction = 'Inbound'; Action = 'Allow'; Protocol = 'TCP'
            LocalPort = $RdpPort; Profile = 'Any'; Enabled = 'True'
        }
        if ($AllowedSourceAddress.Count -gt 0) { $params['RemoteAddress'] = $AllowedSourceAddress }
        New-NetFirewallRule @params | Out-Null
        Write-Log "  created rule $tcpName"
    }
    else {
        if ($AllowedSourceAddress.Count -gt 0) {
            Set-NetFirewallRule -Name $tcpName -RemoteAddress $AllowedSourceAddress -ErrorAction SilentlyContinue
        }
        Enable-NetFirewallRule -Name $tcpName -ErrorAction SilentlyContinue
    }
    Get-NetFirewallProfile -ErrorAction SilentlyContinue | Where-Object { -not $_.Enabled } | ForEach-Object {
        Write-Log ("  firewall profile '{0}' is disabled" -f $_.Name) 'WARN'
    }
}

function Restart-TermService {
    param([string]$Account)
    $svcKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService'
    $objName = if ($Account -eq 'LocalSystem') { 'LocalSystem' } else { 'NT AUTHORITY\NetworkService' }
    $current = (Get-CimInstance Win32_Service -Filter "Name='TermService'").StartName
    if ($current -ne $objName) {
        Write-Log "  service account: $current -> $objName"
        Invoke-Native 'sc.exe' @('config', 'TermService', 'obj=', $objName) | Out-Null
    }
    Set-RegValue $svcKey 'Start' 2

    $svc = Get-CimInstance Win32_Service -Filter "Name='TermService'"
    $procId = [int]$svc.ProcessId
    if ($procId -gt 0) {
        Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 6
    }
    try { Start-Service TermService -ErrorAction Stop; Write-Log '  TermService started' }
    catch { Write-Log "  Start-Service failed: $($_.Exception.Message)" 'ERR' }

    # RDP certificate handling depends on these services; start them if a
    # hardened image left them stopped.
    foreach ($dep in 'SessionEnv', 'UmRdpService') {
        $s = Get-Service -Name $dep -ErrorAction SilentlyContinue
        if ($s -and $s.Status -ne 'Running') {
            try { Start-Service -Name $dep -ErrorAction Stop; Write-Log "  $dep started" }
            catch { Write-Log "  $dep could not be started: $($_.Exception.Message)" 'WARN' }
        }
    }
}

function Wait-RdpListener {
    param([int]$TimeoutSeconds = 45)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $conn = Get-NetTCPConnection -State Listen -LocalPort $RdpPort -ErrorAction SilentlyContinue
        if ($conn) { return $true }
        Start-Sleep -Seconds 3
    }
    return $false
}

function Test-RdpHandshake {
    param([int]$TimeoutMs = 5000, [string]$Target = '127.0.0.1')
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $client.Connect($Target, $RdpPort)
        $stream = $client.GetStream()
        $stream.ReadTimeout = $TimeoutMs
        # X.224 Connection Request with RDP negotiation request
        $request = [byte[]](0x03, 0x00, 0x00, 0x13, 0x0E, 0xE0, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x01, 0x00, 0x08, 0x00, 0x03, 0x00, 0x00, 0x00)
        $stream.Write($request, 0, $request.Length)
        $stream.Flush()
        $buffer = New-Object byte[] 19
        $read = $stream.Read($buffer, 0, 19)
        if ($read -ge 19 -and $buffer[5] -eq 0xD0 -and $buffer[11] -eq 0x02) {
            # TPKT(4) + X.224 CC(7) + RDP_NEG_RSP(8): selectedProtocol is bytes 15..18
            $protocol = [BitConverter]::ToUInt32([byte[]]@($buffer[15], $buffer[16], $buffer[17], $buffer[18]), 0)
            return [pscustomobject]@{ Ok = $true; Protocol = $protocol; Detail = ($buffer[0..($read - 1)] | ForEach-Object { $_.ToString('x2') }) -join ' ' }
        }
        return [pscustomobject]@{ Ok = $false; Protocol = 0; Detail = "unexpected response ($read bytes)" }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Protocol = 0; Detail = "connect/read to ${Target}:$RdpPort failed: $($_.Exception.Message)" }
    }
    finally { $client.Close() }
}

function Wait-RdpHandshake {
    param([int]$TimeoutSeconds = 30, [string[]]$Targets = @('127.0.0.1'))
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $last = $null
    do {
        $cycleFirst = $null
        foreach ($target in $Targets) {
            $attempt = Test-RdpHandshake -Target $target
            if ($attempt.Ok) { return $attempt }
            # Keep the first target's error (normally 127.0.0.1): a later
            # fallback target (e.g. ::1 on a host without IPv6 loopback) must
            # not hide the real RDP handshake error.
            if (-not $cycleFirst) { $cycleFirst = $attempt }
        }
        if ($cycleFirst) { $last = $cycleFirst }
        if ((Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
    } while ((Get-Date) -lt $deadline)
    return $last
}

function Write-RdpFailureDiagnostics {
    $since = (Get-Date).AddMinutes(-10)
    foreach ($logName in @(
            'Microsoft-Windows-TerminalServices-RemoteConnectionManager/Operational',
            'Microsoft-Windows-TerminalServices-LocalSessionManager/Operational')) {
        try {
            $events = @(Get-WinEvent -FilterHashtable @{
                    LogName = $logName; StartTime = $since
                } -ErrorAction Stop | Where-Object { $_.Level -le 3 } |
                Sort-Object TimeCreated -Descending | Select-Object -First 5)
            foreach ($e in $events) {
                Write-Log ("  {0} {1} [{2}] {3}" -f $e.TimeCreated.ToString('HH:mm:ss'), $e.Id,
                    $e.LevelDisplayName, ($e.Message -replace "`r?`n", ' ')) 'ERR'
            }
        }
        catch { }
    }
    try {
        $termdd = @(Get-WinEvent -FilterHashtable @{
                LogName = 'System'; ProviderName = 'TermDD'; StartTime = $since
            } -ErrorAction Stop | Sort-Object TimeCreated -Descending | Select-Object -First 5)
        foreach ($e in $termdd) {
            Write-Log ("  TermDD {0} {1} [{2}] {3}" -f $e.TimeCreated.ToString('HH:mm:ss'), $e.Id,
                $e.LevelDisplayName, ($e.Message -replace "`r?`n", ' ')) 'ERR'
        }
    }
    catch { }

    foreach ($c in @(Get-ChildItem 'Cert:\LocalMachine\Remote Desktop' -ErrorAction SilentlyContinue)) {
        $keyOk = $false
        try {
            $keyOk = $null -ne [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($c)
        }
        catch { }
        Write-Log ("  cert {0} {1} expires {2:yyyy-MM-dd} sigAlg={3} privateKeyReadable={4}" -f
            $c.Subject, $c.Thumbprint, $c.NotAfter, $c.SignatureAlgorithm.FriendlyName, $keyOk)
    }
    $binding = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' `
        -Name SSLCertificateSHA1Hash -ErrorAction SilentlyContinue
    if ($binding) {
        $raw = $binding.SSLCertificateSHA1Hash
        $text = if ($raw -is [byte[]]) { ($raw | ForEach-Object { $_.ToString('X2') }) -join '' } else { [string]$raw }
        Write-Log ("  SSLCertificateSHA1Hash: {0}" -f $text)
    }
    foreach ($svcName in 'TermService', 'UmRdpService', 'SessionEnv', 'CertPropSvc') {
        $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($svc) { Write-Log ("  service {0}: {1} / {2}" -f $svcName, $svc.Status, $svc.StartType) }
    }
}

function Enable-Rdp {
    Write-Log '===== Remote Desktop (RDP) =====' 'STEP'
    Set-RdpRegistry
    Ensure-RdpCertificate | Out-Null
    Set-RdpFirewall
    Restart-TermService -Account $RdpServiceAccount
    $listening = Wait-RdpListener
    if ($listening) { Write-Log "  listener on port $RdpPort" 'OK'; return }

    $event17 = Get-WinEvent -FilterHashtable @{
        LogName = 'Microsoft-Windows-TerminalServices-LocalSessionManager/Operational'
        Id = 17; StartTime = (Get-Date).AddMinutes(-3)
    } -ErrorAction SilentlyContinue | Select-Object -First 1

    Write-Log "  RDP listener did not come up (service account: $RdpServiceAccount)" 'ERR'
    if ($event17) {
        Write-Log ("  Event 17: {0}" -f ($event17.Message -replace "`r?`n", ' ')) 'ERR'
    }
    if (-not $NoAccountFallback -and $RdpServiceAccount -ne 'LocalSystem') {
        Write-Log '  known hardening issue: NETWORK SERVICE cannot create the listener -> retrying as LocalSystem' 'WARN'
        Restart-TermService -Account 'LocalSystem'
        if (Wait-RdpListener) {
            Write-Log '  listener created with LocalSystem account' 'OK'
        }
        else {
            Write-Log '  LocalSystem fallback failed too' 'ERR'
        }
    }
}

function Test-Rdp {
    $result = [pscustomobject]@{ Item = 'RDP'; Ok = $false; Detail = '' }
    $conn = Get-NetTCPConnection -State Listen -LocalPort $RdpPort -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $conn) {
        $result.Detail = "nothing listening on $RdpPort"
        return $result
    }
    # Prefer the actual bind address, then loopback as a fallback (some hosts
    # have IPv6 loopback disabled even when the listener shows '::').
    $targets = @()
    if ($conn.LocalAddress -in @('0.0.0.0', '::')) {
        $targets += '127.0.0.1'
        if ($conn.LocalAddress -eq '::') { $targets += '::1' }
    }
    else {
        $targets += $conn.LocalAddress
    }
    # TermService needs a moment after the socket starts listening before its
    # TLS/certificate path is ready; without retries the first connection often
    # gets reset on slower or freshly-restarted machines.
    $hs = Wait-RdpHandshake -TimeoutSeconds 30 -Targets $targets
    if ($hs.Ok) {
        $proto = switch ($hs.Protocol) { 0 { 'RDP' } 1 { 'TLS' } 2 { 'CredSSP/NLA' } default { "0x{0:x}" -f $hs.Protocol } }
        $result.Ok = $true
        $result.Detail = "listening on $($conn.LocalAddress):$RdpPort, X.224 negotiation ok (protocol: $proto)"
    }
    else {
        $result.Detail = "listening but handshake failed after 30s: $($hs.Detail)"
        Write-RdpFailureDiagnostics
    }
    return $result
}

# ==================================================================== SSH =====
function Get-OpenSshDownloadUrl {
    param([string]$Version)
    $candidates = @(
        "https://github.com/PowerShell/Win32-OpenSSH/releases/download/$Version/OpenSSH-Win64-$Version.zip",
        "https://github.com/PowerShell/Win32-OpenSSH/releases/download/$Version/OpenSSH-Win64.zip",
        "https://github.com/PowerShell/Win32-OpenSSH/releases/latest/download/OpenSSH-Win64.zip"
    )
    foreach ($url in $candidates) {
        try {
            $req = [System.Net.WebRequest]::Create($url)
            $req.Method = 'Head'
            $req.Timeout = 20000
            $resp = $req.GetResponse()
            $code = [int]$resp.StatusCode
            $resp.Close()
            if ($code -ge 200 -and $code -lt 400) { return $url }
        }
        catch { }
    }
    return $null
}

function Install-OpenSshFromGitHub {
    Write-Log '  falling back to GitHub Win32-OpenSSH' 'WARN'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $url = Get-OpenSshDownloadUrl -Version $OpenSshVersion
    if (-not $url) { throw "cannot resolve an OpenSSH release asset for $OpenSshVersion" }
    Write-Log "  downloading $url"
    $zip = Join-Path $env:TEMP ('openssh-{0}.zip' -f (Get-Random))
    Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
    $extract = Join-Path $env:TEMP ('openssh-{0}' -f (Get-Random))
    Expand-Archive -Path $zip -DestinationPath $extract -Force
    $inner = Get-ChildItem $extract -Directory | Select-Object -First 1
    $source = if ($inner) { $inner.FullName } else { $extract }

    if (-not (Test-Path $SshInstallRoot)) { New-Item -ItemType Directory -Path $SshInstallRoot -Force | Out-Null }
    Copy-Item -Path (Join-Path $source '*') -Destination $SshInstallRoot -Recurse -Force
    Write-Log "  extracted to $SshInstallRoot" 'OK'

    $installScript = Join-Path $SshInstallRoot 'install-sshd.ps1'
    if (Test-Path $installScript) {
        & $installScript -ErrorAction SilentlyContinue | Out-Null
        Write-Log '  install-sshd.ps1 executed'
    }
    else {
        throw "install-sshd.ps1 not found in $SshInstallRoot"
    }
    Remove-Item $zip, $extract -Recurse -Force -ErrorAction SilentlyContinue
}

function Ensure-OpenSshInstalled {
    Write-Log 'Checking OpenSSH Server installation' 'STEP'
    $capabilityRoot = Join-Path $env:SystemRoot 'System32\OpenSSH'
    $sshd = Join-Path $SshInstallRoot 'sshd.exe'
    if (Test-Path $sshd) {
        $script:SshRoot = $SshInstallRoot
        Write-Log "  found $sshd" 'OK'
    }
    elseif (Test-Path (Join-Path $capabilityRoot 'sshd.exe')) {
        $script:SshRoot = $capabilityRoot
        Write-Log "  found $capabilityRoot" 'OK'
    }
    else {
        $capability = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' -ErrorAction SilentlyContinue |
            Select-Object -First 1
        $installed = $false
        if ($capability -and $capability.State -ne 'Installed') {
            try {
                Write-Log '  Add-WindowsCapability OpenSSH.Server ...'
                Add-WindowsCapability -Online -Name $capability.Name -ErrorAction Stop | Out-Null
                $installed = $true
                Write-Log '  capability installed' 'OK'
            }
            catch {
                Write-Log "  Add-WindowsCapability failed: $($_.Exception.Message)" 'WARN'
            }
        }
        elseif ($capability -and $capability.State -eq 'Installed') {
            $installed = $true
        }
        if (-not $installed -or -not (Test-Path (Join-Path $capabilityRoot 'sshd.exe'))) {
            Install-OpenSshFromGitHub
            $script:SshRoot = $SshInstallRoot
        }
        else {
            $script:SshRoot = $capabilityRoot
        }
    }

    $sshKeygen = Join-Path $script:SshRoot 'ssh-keygen.exe'
    if (-not (Test-Path $sshKeygen)) { $sshKeygen = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh-keygen.exe' }
    if ((Test-Path $sshKeygen) -and -not (Test-Path 'C:\ProgramData\ssh\ssh_host_rsa_key')) {
        Invoke-Native $sshKeygen @('-A') -AllowFail | Out-Null
        Write-Log '  host keys generated'
    }
    return $script:SshRoot
}

function Set-SshKeyAcl {
    $sshData = 'C:\ProgramData\ssh'
    foreach ($file in @('ssh_host_rsa_key', 'ssh_host_ecdsa_key', 'ssh_host_ed25519_key', 'administrators_authorized_keys')) {
        $path = Join-Path $sshData $file
        if (-not (Test-Path $path)) {
            if ($file -eq 'administrators_authorized_keys') {
                New-Item -ItemType File -Path $path -Force | Out-Null
                Write-Log "  created $path"
            }
            else { continue }
        }
        Invoke-Native 'icacls.exe' @($path, '/inheritance:r',
            '/grant', '*S-1-5-18:F', '/grant', '*S-1-5-32-544:F') -AllowFail | Out-Null
    }
    # inherit_mask must also be reset on the folder for sshd StrictModes-style checks
    $fix = Join-Path $script:SshRoot 'FixHostFilePermissions.ps1'
    if (Test-Path $fix) {
        try { & $fix -Confirm:$false | Out-Null; Write-Log '  FixHostFilePermissions.ps1 applied' }
        catch { Write-Log "  FixHostFilePermissions.ps1: $($_.Exception.Message)" 'WARN' }
    }
}

function Write-SshdConfig {
    Write-Log 'Writing sshd_config' 'STEP'
    $configPath = 'C:\ProgramData\ssh\sshd_config'
    if (Test-Path $configPath) {
        $backup = '{0}.bak-{1}' -f $configPath, (Get-Date -Format 'yyyyMMdd-HHmmss')
        Copy-Item $configPath $backup -Force
        Write-Log "  backup: $backup"
    }

    $shellPath = switch ($DefaultShell.ToLower()) {
        'powershell' { "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" }
        'pwsh'       { 'C:\Program Files\PowerShell\7\pwsh.exe' }
        'cmd'        { "$env:SystemRoot\System32\cmd.exe" }
        default      { $DefaultShell }
    }

    $lines = @(
        '# Generated by Enable-RdpSsh.ps1',
        "Port $SshPort",
        'AddressFamily any',
        'ListenAddress 0.0.0.0',
        '',
        'HostKey __PROGRAMDATA__/ssh/ssh_host_rsa_key',
        'HostKey __PROGRAMDATA__/ssh/ssh_host_ecdsa_key',
        'HostKey __PROGRAMDATA__/ssh/ssh_host_ed25519_key',
        '',
        'SyslogFacility LOCAL0',
        'LogLevel INFO',
        '',
        'LoginGraceTime 120',
        'PermitRootLogin no',
        'StrictModes yes',
        'MaxAuthTries 5',
        'MaxSessions 10',
        '',
        'PubkeyAuthentication yes',
        "PasswordAuthentication $PasswordAuthentication",
        'PermitEmptyPasswords no',
        'KbdInteractiveAuthentication yes',
        '',
        'AllowAgentForwarding yes',
        'AllowTcpForwarding yes',
        'X11Forwarding no',
        '',
        'Subsystem sftp sftp-server.exe',
        '',
        'Match Group administrators',
        '       AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys'
    )
    Set-Content -Path $configPath -Value $lines -Encoding ASCII
    Write-Log "  sshd_config written (port $SshPort, password auth $PasswordAuthentication)"

    $regPath = 'HKLM:\SOFTWARE\OpenSSH'
    if (-not (Test-Path $regPath)) { New-Item -Path $regPath -Force | Out-Null }
    Set-RegValue $regPath 'DefaultShell' $shellPath 'String'
    Set-RegValue $regPath 'DefaultShellCommandOption' '-c' 'String'
}

function Set-SshServices {
    Write-Log 'Configuring sshd / ssh-agent services' 'STEP'
    foreach ($name in 'sshd', 'ssh-agent') {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if (-not $svc) {
            $installScript = Join-Path $script:SshRoot 'install-sshd.ps1'
            if (Test-Path $installScript) { & $installScript | Out-Null }
            Start-Sleep -Seconds 2
            $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        }
        if (-not $svc) { Write-Log "  service $name not found" 'ERR'; continue }
        Set-Service -Name $name -StartupType Automatic -ErrorAction SilentlyContinue
        if ($svc.Status -ne 'Running') { Start-Service -Name $name -ErrorAction SilentlyContinue }
        Restart-Service -Name $name -Force -ErrorAction SilentlyContinue
        $state = (Get-Service -Name $name).Status
        Write-Log ("  {0}: {1} / {2}" -f $name, (Get-Service -Name $name).StartType, $state) 'OK'
    }
}

function Set-SshFirewall {
    Write-Log 'Configuring SSH firewall rule' 'STEP'
    $ruleName = "OpenSSH-Server-In-TCP-$SshPort"
    $rule = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
    if (-not $rule) {
        $params = @{
            Name = $ruleName; DisplayName = "OpenSSH Server (sshd) TCP $SshPort"
            Direction = 'Inbound'; Action = 'Allow'; Protocol = 'TCP'
            LocalPort = $SshPort; Profile = 'Any'; Enabled = 'True'
        }
        if ($AllowedSourceAddress.Count -gt 0) { $params['RemoteAddress'] = $AllowedSourceAddress }
        New-NetFirewallRule @params | Out-Null
        Write-Log "  created rule $ruleName"
    }
    else {
        if ($AllowedSourceAddress.Count -gt 0) {
            Set-NetFirewallRule -Name $ruleName -RemoteAddress $AllowedSourceAddress -ErrorAction SilentlyContinue
        }
        Enable-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
        Write-Log "  rule $ruleName already present"
    }
    # keep the built-in rule in sync as well when it exists
    Get-NetFirewallRule -DisplayName 'OpenSSH*' -ErrorAction SilentlyContinue | ForEach-Object {
        if ($AllowedSourceAddress.Count -gt 0) {
            Set-NetFirewallRule -Name $_.Name -RemoteAddress $AllowedSourceAddress -ErrorAction SilentlyContinue
        }
        Enable-NetFirewallRule -Name $_.Name -ErrorAction SilentlyContinue
    }
}

function Test-Ssh {
    $result = [pscustomobject]@{ Item = 'SSH'; Ok = $false; Detail = '' }
    $conn = Get-NetTCPConnection -State Listen -LocalPort $SshPort -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $conn) {
        $result.Detail = "nothing listening on $SshPort"
        return $result
    }
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $client.Connect('127.0.0.1', $SshPort)
        $stream = $client.GetStream()
        $stream.ReadTimeout = 5000
        $buffer = New-Object byte[] 128
        $read = $stream.Read($buffer, 0, 128)
        $banner = [Text.Encoding]::ASCII.GetString($buffer, 0, $read).Trim()
        $result.Ok = $banner.StartsWith('SSH-')
        $result.Detail = if ($result.Ok) { "$($conn.LocalAddress):$SshPort -> $banner" } else { "unexpected banner: $banner" }
    }
    catch { $result.Detail = $_.Exception.Message }
    finally { $client.Close() }
    return $result
}

function Enable-Ssh {
    Write-Log '===== OpenSSH Server =====' 'STEP'
    $null = Ensure-OpenSshInstalled
    Set-SshKeyAcl
    Write-SshdConfig
    Set-SshFirewall
    Set-SshServices
}

# ==================================================================== main ====
if (-not (Test-Admin)) {
    Write-Host 'Elevation required, relaunching with RunAs ...' -ForegroundColor Yellow
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($key in $PSBoundParameters.Keys) {
        $value = $PSBoundParameters[$key]
        if ($value -is [System.Management.Automation.SwitchParameter]) {
            if ($value.IsPresent) { $argList += "-$key" }
        }
        elseif ($value -is [array]) { $argList += "-$key"; $argList += ($value -join ',') }
        else { $argList += "-$key"; $argList += "$value" }
    }
    Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs -ArgumentList $argList
    exit
}

Write-Log ('Enable-RdpSsh.ps1 started on {0} ({1})' -f $env:COMPUTERNAME, [Environment]::OSVersion.VersionString) 'STEP'
Write-Log "log file: $script:LogFile"

$results = @()
if ($VerifyOnly) {
    Write-Log 'Verification only, no changes will be made' 'WARN'
}
else {
    if (-not $SkipRdp) { Enable-Rdp }
    if (-not $SkipSsh) { Enable-Ssh }
}

if (-not $SkipRdp) { $results += Test-Rdp }
if (-not $SkipSsh) { $results += Test-Ssh }

Write-Host ''
Write-Log '===== summary =====' 'STEP'
foreach ($r in $results) {
    if ($r.Ok) { Write-Log ("{0}: OK  - {1}" -f $r.Item, $r.Detail) 'OK' }
    else { Write-Log ("{0}: FAIL - {1}" -f $r.Item, $r.Detail) 'ERR' }
}

$tsInfo = Get-CimInstance Win32_Service -Filter "Name='TermService'" -ErrorAction SilentlyContinue
if ($tsInfo) {
    Write-Log ("TermService: {0} / {1} (account {2})" -f $tsInfo.State, $tsInfo.StartMode, $tsInfo.StartName)
}
foreach ($name in 'sshd', 'ssh-agent') {
    $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
    if ($svc) { Write-Log ("{0}: {1} / {2}" -f $name, $svc.Status, $svc.StartType) }
}
$ip = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } | Select-Object -ExpandProperty IPAddress
if ($ip) {
    $primary = @($ip)[0]
    Write-Log ("connect with: mstsc /v {0}:{1}   |   ssh <user>@{0} -p {2}" -f $primary, $RdpPort, $SshPort)
    if (@($ip).Count -gt 1) { Write-Log ("other addresses: {0}" -f ((@($ip) | Select-Object -Skip 1) -join ', ')) }
}
Write-Log "full log: $script:LogFile"

$failed = @($results | Where-Object { -not $_.Ok })
if ($failed.Count -gt 0) { exit 1 }
exit 0
