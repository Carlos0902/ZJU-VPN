$ErrorActionPreference = 'Stop'
$client = Join-Path $PSScriptRoot 'zju-connect.exe'
$diagnosticLogin = $false
if ($args.Count -gt 0) {
    switch ($args[0]) {
        '--version' { & $client -version; exit $LASTEXITCODE }
        '--help' { Write-Output 'Usage: zju-vpn [--version | --help | --diagnose | --debug]'; exit 0 }
        '--diagnose' {
            . (Join-Path $PSScriptRoot 'diagnostics.ps1')
            $report = New-DiagnosticReport 'preflight'
            exit (Invoke-AuthInfo $client $report)
        }
        '--debug' { $diagnosticLogin = $true }
        default { throw "Unknown argument: $($args[0])" }
    }
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $command = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    if ($diagnosticLogin) { $command += ' --debug' }
    $process = Start-Process -FilePath "$PSHOME/powershell.exe" -ArgumentList $command -Verb RunAs -Wait -PassThru
    exit $process.ExitCode
}

Set-Location -LiteralPath $PSScriptRoot
if ($diagnosticLogin) {
    . (Join-Path $PSScriptRoot 'diagnostics.ps1')
    $report = New-DiagnosticReport 'login'
    Write-DiagnosticEvent $report 'waiting for local account input'
}
$username = Read-Host 'ZJU network account (use the same login as on macOS, including the full email address if applicable)'
if ([string]::IsNullOrWhiteSpace($username)) { throw 'Username cannot be empty.' }
$username = $username.Trim([char[]]" `t")
$secret = Read-Host 'ZJU network password' -AsSecureString
if ($secret.Length -eq 0) { throw 'Password cannot be empty.' }
$ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret)
try {
    $env:ZJU_CONNECT_USERNAME = $username
    $env:ZJU_CONNECT_PASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    $clientArgs = '-protocol','atrust','-server','vpn.zju.edu.cn','-auth-type','auth/psw','-login-domain','Radius','-tun-mode','-add-route','-dns-hijack','-fake-ip'
    if ($diagnosticLogin) {
        Write-DiagnosticEvent $report ('account=' + (ConvertTo-Json -Compress -InputObject $username))
        Write-DiagnosticEvent $report "starting client args=$($clientArgs -join ' ')"
        $code = Invoke-DiagnosticLogin $client $clientArgs $report
    } else {
        & $client @clientArgs
        $code = $LASTEXITCODE
    }
} finally {
    Remove-Item Env:ZJU_CONNECT_PASSWORD,Env:ZJU_CONNECT_USERNAME -ErrorAction SilentlyContinue
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
    $secret.Dispose()
}
exit $code
