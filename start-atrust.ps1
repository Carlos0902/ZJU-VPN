$ErrorActionPreference = 'Stop'
$client = Join-Path $PSScriptRoot 'zju-connect.exe'
$action = 'auto'
if ($args.Count -gt 1) { throw "Unexpected argument: $($args[1])" }
if ($args.Count -eq 1) {
    switch ($args[0]) {
        '--version' { & $client -version; exit $LASTEXITCODE }
        '--help' { Write-Output 'Usage: zju-vpn [--version | --help | --diagnose | --debug | --remember | --forget | --no-cache]'; exit 0 }
        '--diagnose' {
            . (Join-Path $PSScriptRoot 'diagnostics.ps1')
            $report = New-DiagnosticReport 'preflight'
            exit (Invoke-AuthInfo $client $report)
        }
        '--forget' {
            . (Join-Path $PSScriptRoot 'credentials.ps1')
            if (Remove-ZjuCredential) {
                Write-Host 'Removed saved ZJU VPN credentials.'
            } else {
                Write-Host 'No saved ZJU VPN credentials.'
            }
            exit 0
        }
        '--debug' { $action = 'debug' }
        '--remember' { $action = 'remember' }
        '--no-cache' { $action = 'no-cache' }
        default { throw "Unknown argument: $($args[0])" }
    }
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $command = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    switch ($action) {
        'debug' { $command += ' --debug' }
        'remember' { $command += ' --remember' }
        'no-cache' { $command += ' --no-cache' }
    }
    $process = Start-Process -FilePath "$PSHOME/powershell.exe" -ArgumentList $command -Verb RunAs -Wait -PassThru
    exit $process.ExitCode
}

Set-Location -LiteralPath $PSScriptRoot
$clientArgs = '-protocol','atrust','-server','vpn.zju.edu.cn','-auth-type','auth/psw','-login-domain','Radius','-tun-mode','-add-route','-dns-hijack','-fake-ip'

function Read-ZjuUsername {
    $value = Read-Host 'ZJU network account (use the same login as on macOS, including the full email address if applicable)'
    if ([string]::IsNullOrWhiteSpace($value)) { throw 'Username cannot be empty.' }
    return $value.Trim([char[]]" `t")
}

function Read-ZjuPassword {
    $secret = Read-Host 'ZJU network password' -AsSecureString
    if ($secret.Length -eq 0) { throw 'Password cannot be empty.' }
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
        $secret.Dispose()
    }
}

if ($action -eq 'debug') {
    . (Join-Path $PSScriptRoot 'diagnostics.ps1')
    $report = New-DiagnosticReport 'login'
    Write-DiagnosticEvent $report 'waiting for local account input'
    $username = Read-ZjuUsername
    $plainPassword = Read-ZjuPassword
    $env:ZJU_CONNECT_USERNAME = $username
    $env:ZJU_CONNECT_PASSWORD = $plainPassword
    try {
        Write-DiagnosticEvent $report ('account=' + (ConvertTo-Json -Compress -InputObject $username))
        Write-DiagnosticEvent $report "starting client args=$($clientArgs -join ' ')"
        $code = Invoke-DiagnosticLogin $client $clientArgs $report
    } finally {
        Remove-Item Env:ZJU_CONNECT_PASSWORD,Env:ZJU_CONNECT_USERNAME -ErrorAction SilentlyContinue
        Remove-Variable plainPassword -ErrorAction SilentlyContinue
    }
    exit $code
}

. (Join-Path $PSScriptRoot 'credentials.ps1')
$fromCache = $false
$saved = $null
if ($action -eq 'auto') {
    $saved = Get-ZjuCredential
}
if ($null -ne $saved) {
    $username = [string]$saved.Username
    $plainPassword = [string]$saved.Password
    $fromCache = $true
} else {
    $username = Read-ZjuUsername
    $plainPassword = Read-ZjuPassword
}
$onStarted = $null
if ($action -eq 'remember') {
    $onStarted = {
        param([string]$SavedUser, [string]$SavedPassword)
        try {
            Save-ZjuCredential -Username $SavedUser -Password $SavedPassword
            Write-Host 'Saved ZJU VPN credentials.'
        } catch {
            [Console]::Error.WriteLine("Could not save credentials: $($_.Exception.Message)")
        }
    }
}
$code = 0
try {
    $result = Invoke-ZjuClient -Client $client -ClientArgs $clientArgs -Username $username -Password $plainPassword -OnStarted $onStarted -OnStartedArgs @($username, $plainPassword)
    if ($fromCache -and $result.PasswordRejected) {
        [void](Remove-ZjuCredential)
        [Console]::Error.WriteLine('Saved password was rejected; removed saved credentials.')
    }
    $code = $result.ExitCode
} finally {
    Remove-Variable plainPassword -ErrorAction SilentlyContinue
}
exit $code
