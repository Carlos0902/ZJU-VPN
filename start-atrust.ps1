$ErrorActionPreference = 'Stop'
$client = Join-Path $PSScriptRoot 'zju-connect.exe'
if ($args.Count -gt 0) {
    switch ($args[0]) {
        '--version' { & $client -version; exit $LASTEXITCODE }
        '--help' { Write-Output 'Usage: zju-vpn [--version | --help]'; exit 0 }
        default { throw "Unknown argument: $($args[0])" }
    }
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $command = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    $process = Start-Process -FilePath "$PSHOME/powershell.exe" -ArgumentList $command -Verb RunAs -Wait -PassThru
    exit $process.ExitCode
}

Set-Location -LiteralPath $PSScriptRoot
$username = Read-Host 'ZJU network account (use the same login as on macOS, including the full email address if applicable)'
if ([string]::IsNullOrWhiteSpace($username)) { throw 'Username cannot be empty.' }
$username = $username.Trim([char[]]" `t")
$secret = Read-Host 'ZJU network password' -AsSecureString
if ($secret.Length -eq 0) { throw 'Password cannot be empty.' }
$ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret)
try {
    $env:ZJU_CONNECT_USERNAME = $username
    $env:ZJU_CONNECT_PASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    & $client -protocol atrust -server vpn.zju.edu.cn -auth-type auth/psw -login-domain Radius -tun-mode -add-route -dns-hijack -fake-ip
    $code = $LASTEXITCODE
} finally {
    Remove-Item Env:ZJU_CONNECT_PASSWORD,Env:ZJU_CONNECT_USERNAME -ErrorAction SilentlyContinue
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
    $secret.Dispose()
}
exit $code
