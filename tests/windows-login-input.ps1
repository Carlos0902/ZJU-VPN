# Run in Windows PowerShell on an elevated runner. The isolated copy has a
# local test executable so no request or credentials can reach a VPN gateway.
param([Parameter(Mandatory)][string]$InstalledApp)
$ErrorActionPreference = 'Stop'
$dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
New-Item $dir -ItemType Directory | Out-Null
$originalLocalAppData = $env:LOCALAPPDATA
$env:LOCALAPPDATA = Join-Path $dir 'localappdata'
New-Item $env:LOCALAPPDATA -ItemType Directory | Out-Null
$saved = @{}
foreach ($key in 'SESSION_REFRESH_INTERVAL','BIND_INTERFACE','AUTO_DETECT_INTERFACE','LOCAL_DNS_SERVER','SOCKS_BIND','HTTP_BIND') {
    $name = "ZJU_CONNECT_$key"
    $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    [Environment]::SetEnvironmentVariable($name, $null, 'Process')
}
try {
    Copy-Item -LiteralPath (Join-Path $InstalledApp 'start-atrust.ps1'),(Join-Path $InstalledApp 'credentials.ps1') -Destination $dir
    $probe = @'
using System;
class CredentialProbe {
    static int Main(string[] args) {
        if (Environment.GetEnvironmentVariable("ZJU_CONNECT_USERNAME") != Environment.GetEnvironmentVariable("TEST_ACCOUNT")) return 10;
        if (Environment.GetEnvironmentVariable("ZJU_CONNECT_PASSWORD") != "  A$%&=\u6d59  ") return 11;
        if (String.Join(" ", args) != "-protocol atrust -server vpn.zju.edu.cn -auth-type auth/psw -login-domain Radius -tun-mode -add-route -dns-hijack -fake-ip") return 12;
        if (Environment.GetEnvironmentVariable("ZJU_CONNECT_SESSION_REFRESH_INTERVAL") != Environment.GetEnvironmentVariable("TEST_INTERVAL")) return 13;
        if (Environment.GetEnvironmentVariable("ZJU_CONNECT_SOCKS_BIND") != "127.0.0.1:1080") return 14;
        if (Environment.GetEnvironmentVariable("ZJU_CONNECT_HTTP_BIND") != "127.0.0.1:1081") return 15;
        if (Environment.GetEnvironmentVariable("ZJU_CONNECT_AUTO_DETECT_INTERFACE") != "true") return 16;
        if (Environment.GetEnvironmentVariable("ZJU_CONNECT_LOCAL_DNS_SERVER") != "192.0.2.53") return 17;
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
    # A deterministic uplink even on self-hosted runners with several adapters.
    function Get-NetRoute { [pscustomobject]@{ InterfaceIndex=42; RouteMetric=10; InterfaceMetric=5 } }
    function Get-DnsClientServerAddress([int]$InterfaceIndex) {
        if ($InterfaceIndex -ne 42) { throw 'Unexpected uplink' }
        [pscustomobject]@{ ServerAddresses=@('192.0.2.53','192.0.2.54') }
    }
    foreach ($sample in @(
        @{Account='sample@intl.zju.edu.cn'; Input=" sample@intl.zju.edu.cn`t"},
        @{Account='12345678'; Input='12345678'}
    )) {
        # First use launcher defaults, then preserve an explicit refresh override.
        if ($sample.Account -eq '12345678') {
            $env:ZJU_CONNECT_SESSION_REFRESH_INTERVAL = '180'
            $env:TEST_INTERVAL = '180'
        } else {
            $env:TEST_INTERVAL = '60'
        }
        $env:TEST_ACCOUNT = $sample.Account
        $env:TEST_TYPED_ACCOUNT = $sample.Input
        & (Join-Path $dir 'start-atrust.ps1')
        if ($LASTEXITCODE -ne 0) { throw "Credential handoff failed (probe exit $LASTEXITCODE)." }
    }
    Write-Output 'Passed login input, session refresh, DNS and proxy settings.'
} finally {
    foreach ($name in $saved.Keys) {
        [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process')
    }
    $env:LOCALAPPDATA = $originalLocalAppData
    Remove-Item Env:TEST_INTERVAL,Env:TEST_ACCOUNT,Env:TEST_TYPED_ACCOUNT -ErrorAction SilentlyContinue
    Set-Location ([IO.Path]::GetTempPath())
    Remove-Item -LiteralPath $dir -Recurse -Force
}
