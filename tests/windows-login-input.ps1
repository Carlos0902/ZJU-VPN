# Run in Windows PowerShell on an elevated runner. The isolated copy has a
# local test executable so no request or credentials can reach a VPN gateway.
param([Parameter(Mandatory)][string]$InstalledApp)
$ErrorActionPreference = 'Stop'
$dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
New-Item $dir -ItemType Directory | Out-Null
$originalLocalAppData = $env:LOCALAPPDATA
$env:LOCALAPPDATA = Join-Path $dir 'localappdata'
New-Item $env:LOCALAPPDATA -ItemType Directory | Out-Null
try {
    Copy-Item -LiteralPath (Join-Path $InstalledApp 'start-atrust.ps1'),(Join-Path $InstalledApp 'credentials.ps1') -Destination $dir
    $probe = @'
using System;
class CredentialProbe {
    static int Main(string[] args) {
        if (Environment.GetEnvironmentVariable("ZJU_CONNECT_USERNAME") != Environment.GetEnvironmentVariable("TEST_ACCOUNT")) return 10;
        if (Environment.GetEnvironmentVariable("ZJU_CONNECT_PASSWORD") != "  A$%&=\u6d59  ") return 11;
        if (String.Join(" ", args) != "-protocol atrust -server vpn.zju.edu.cn -auth-type auth/psw -login-domain Radius -tun-mode -add-route -dns-hijack -fake-ip") return 12;
        return 0;
    }
}
'@
    Add-Type -TypeDefinition $probe -OutputAssembly (Join-Path $dir 'zju-connect.exe') -OutputType ConsoleApplication
    # Supply synthetic keystroke values at the UI boundary. The installed
    # script still converts SecureString and invokes a separate process.
    function Read-Host([string]$Prompt, [switch]$AsSecureString) {
        if ($AsSecureString) {
            return ConvertTo-SecureString ('  A$%&=' + [char]0x6d59 + '  ') -AsPlainText -Force
        }
        return $env:TEST_TYPED_ACCOUNT
    }
    foreach ($sample in @(
        @{Account='sample@intl.zju.edu.cn'; Input=" sample@intl.zju.edu.cn`t"},
        @{Account='12345678'; Input='12345678'}
    )) {
        $env:TEST_ACCOUNT = $sample.Account
        $env:TEST_TYPED_ACCOUNT = $sample.Input
        & (Join-Path $dir 'start-atrust.ps1')
        if ($LASTEXITCODE -ne 0) { throw "Credential handoff failed (probe exit $LASTEXITCODE)." }
    }
    Write-Output 'Passed email with surrounding whitespace, numeric account and exact password handoff.'
} finally {
    $env:LOCALAPPDATA = $originalLocalAppData
    Remove-Item Env:TEST_ACCOUNT,Env:TEST_TYPED_ACCOUNT -ErrorAction SilentlyContinue
    Set-Location ([IO.Path]::GetTempPath())
    Remove-Item -LiteralPath $dir -Recurse -Force
}
