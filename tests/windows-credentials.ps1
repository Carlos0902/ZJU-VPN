# Run in Windows PowerShell on an elevated runner. All accounts are synthetic,
# and the copied launcher points at a local fake client under an isolated
# LOCALAPPDATA so neither the real credential cache nor the VPN is touched.
param([Parameter(Mandatory)][string]$InstalledApp)
$ErrorActionPreference = 'Stop'
$dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
New-Item $dir -ItemType Directory | Out-Null
$originalLocalAppData = $env:LOCALAPPDATA
$env:LOCALAPPDATA = Join-Path $dir 'localappdata'
New-Item $env:LOCALAPPDATA -ItemType Directory | Out-Null
$recordFile = Join-Path $dir 'calls.log'
$env:FAKE_RECORD = $recordFile
$credFile = Join-Path $env:LOCALAPPDATA 'ZJU-VPN\credentials.dat'
$launcher = Join-Path $dir 'start-atrust.ps1'
$expectedArgs = '-protocol atrust -server vpn.zju.edu.cn -auth-type auth/psw -login-domain Radius -tun-mode -add-route -dns-hijack -fake-ip'

function Assert-True($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}
function Assert-Equal($Actual, $Expected, [string]$Message) {
    if ($Actual -cne $Expected) { throw "$Message (expected [$Expected], got [$Actual])" }
}
function Assert-BytesEqual([byte[]]$Left, [byte[]]$Right, [string]$Message) {
    Assert-Equal $Left.Length $Right.Length "${Message}: length"
    for ($i = 0; $i -lt $Left.Length; $i++) {
        if ($Left[$i] -ne $Right[$i]) { throw "${Message}: byte $i differs" }
    }
}
function Assert-NoPlaintext([string]$Path, [string]$Username, [string]$Password) {
    $text = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($Path))
    Assert-True ($text.IndexOf($Username, [StringComparison]::Ordinal) -lt 0) 'Username stored in plaintext'
    Assert-True ($text.IndexOf($Password, [StringComparison]::Ordinal) -lt 0) 'Password stored in plaintext'
}
function Clear-Calls {
    if (Test-Path -LiteralPath $recordFile) { Remove-Item -LiteralPath $recordFile -Force }
}
function Get-Calls {
    if (-not (Test-Path -LiteralPath $recordFile)) { return @() }
    $result = @()
    foreach ($line in @(Get-Content -LiteralPath $recordFile)) {
        $parts = $line -split '\|', 3
        $result += [pscustomobject]@{
            Username = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[0]))
            Password = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[1]))
            Args = $parts[2]
        }
    }
    return $result
}
function Set-Scenario([string]$Scenario, [int]$ExitCode = 0) {
    $env:FAKE_SCENARIO = $Scenario
    $env:FAKE_EXIT = [string]$ExitCode
}
function Set-Typed([string]$Username, [string]$Password) {
    $global:ZjuTestUsername = $Username
    $global:ZjuTestPassword = $Password
}
function Invoke-Vpn {
    param([string[]]$VpnArgs = @())
    $global:ZjuTestPromptCount = 0
    & $launcher @VpnArgs
    $global:ZjuTestExitCode = $LASTEXITCODE
}
function Assert-LastCall([string]$Username, [string]$Password, [string]$Message) {
    $calls = @(Get-Calls)
    Assert-Equal $calls.Count 1 "${Message}: expected one client call"
    Assert-Equal $calls[0].Username $Username "${Message}: username"
    Assert-Equal $calls[0].Password $Password "${Message}: password"
    Assert-Equal $calls[0].Args $expectedArgs "${Message}: arguments"
}

$global:ZjuTestPromptCount = 0
$global:ZjuTestUsername = ''
$global:ZjuTestPassword = ''
function Read-Host([string]$Prompt, [switch]$AsSecureString) {
    $global:ZjuTestPromptCount++
    if ($AsSecureString) {
        return ConvertTo-SecureString $global:ZjuTestPassword -AsPlainText -Force
    }
    return $global:ZjuTestUsername
}

try {
    Copy-Item -LiteralPath (Join-Path $InstalledApp 'start-atrust.ps1'),(Join-Path $InstalledApp 'credentials.ps1'),(Join-Path $InstalledApp 'diagnostics.ps1') -Destination $dir
    New-Item -Path (Join-Path $dir 'wintun.dll') -ItemType File | Out-Null
    $fakeClient = @'
using System;
using System.IO;
using System.Text;
using System.Threading;
class FakeClient {
    static string B64(string value) {
        return Convert.ToBase64String(Encoding.UTF8.GetBytes(value ?? ""));
    }
    static int Main(string[] args) {
        string user = Environment.GetEnvironmentVariable("ZJU_CONNECT_USERNAME") ?? "";
        string pass = Environment.GetEnvironmentVariable("ZJU_CONNECT_PASSWORD") ?? "";
        string record = Environment.GetEnvironmentVariable("FAKE_RECORD");
        if (!String.IsNullOrEmpty(record)) {
            File.AppendAllText(record, B64(user) + "|" + B64(pass) + "|" + String.Join(" ", args) + "\n");
        }
        string scenario = Environment.GetEnvironmentVariable("FAKE_SCENARIO") ?? "success";
        int code = 0;
        int.TryParse(Environment.GetEnvironmentVariable("FAKE_EXIT") ?? "0", out code);
        if (scenario == "success" || scenario == "slow-success") {
            Console.WriteLine("2026/12/30 00:00:00 Perform POST /passport/v1/auth/psw");
            Console.WriteLine("2026/12/30 00:00:00 VPN client started");
            Console.Out.Flush();
            if (scenario == "slow-success") Thread.Sleep(3000);
            return code;
        }
        if (scenario == "already") {
            Console.WriteLine("2026/12/30 00:00:00 Perform POST /passport/v1/auth/psw");
            Console.WriteLine("2026/12/30 00:00:00 Already logged in");
            Console.WriteLine("2026/12/30 00:00:00 VPN client started");
            Console.Out.Flush();
            return code;
        }
        if (scenario == "started-no-auth") {
            Console.WriteLine("2026/12/30 00:00:00 VPN client started");
            Console.Out.Flush();
            return code;
        }
        if (scenario == "reject") {
            Console.WriteLine("2026/12/30 00:00:00 Perform POST /passport/v1/auth/psw");
            Console.Out.Flush();
            Console.Error.WriteLine("2026/12/30 00:00:00 Login error: password authentication failed with code 75500000: synthetic");
            Console.Error.Flush();
            return code == 0 ? 7 : code;
        }
        if (scenario == "network") {
            Console.WriteLine("2026/12/30 00:00:00 Login error: dial tcp 192.0.2.1:443: synthetic network unreachable");
            Console.Out.Flush();
            return code == 0 ? 6 : code;
        }
        if (scenario == "fail") {
            Console.WriteLine("2026/12/30 00:00:00 Login error: synthetic failure");
            Console.Out.Flush();
            return code == 0 ? 4 : code;
        }
        return 9;
    }
}
'@
    Add-Type -TypeDefinition $fakeClient -OutputAssembly (Join-Path $dir 'zju-connect.exe') -OutputType ConsoleApplication

    # --remember stores a fresh encrypted login and does not leak plaintext.
    $specialPassword = '  P@ss "w0rd$&=' + [char]0x6d59 + '  '
    Clear-Calls
    Set-Typed (' sample@intl.zju.edu.cn' + [char]9) $specialPassword
    Set-Scenario 'success'
    Invoke-Vpn @('--remember')
    Assert-Equal $global:ZjuTestExitCode 0 '--remember success exit code'
    Assert-Equal $global:ZjuTestPromptCount 2 '--remember prompts both fields'
    Assert-LastCall 'sample@intl.zju.edu.cn' $specialPassword '--remember saves trimmed account'
    Assert-True (Test-Path -LiteralPath $credFile) 'Credential file was not created'
    Assert-NoPlaintext $credFile 'sample@intl.zju.edu.cn' $specialPassword
    $leftovers = @(Get-ChildItem -LiteralPath (Split-Path -Parent $credFile) -Filter '.credentials.*.tmp')
    Assert-Equal $leftovers.Count 0 'Temporary credential file left behind'

    # Normal startup reuses the saved pair without prompting.
    Clear-Calls
    Set-Typed 'wrong@example.invalid' 'wrong-password'
    Set-Scenario 'success'
    $before = [IO.File]::ReadAllBytes($credFile)
    Invoke-Vpn
    Assert-Equal $global:ZjuTestExitCode 0 'Cached login exit code'
    Assert-Equal $global:ZjuTestPromptCount 0 'Cached login must not prompt'
    Assert-LastCall 'sample@intl.zju.edu.cn' $specialPassword 'Cached login credentials'
    Assert-BytesEqual $before ([IO.File]::ReadAllBytes($credFile)) 'Cached login must keep the file'
    Assert-NoPlaintext $credFile 'sample@intl.zju.edu.cn' $specialPassword

    # A later successful --remember replaces both account and password together.
    $secondPassword = 'New$ecret=' + [char]0x503c
    Clear-Calls
    Set-Typed '12345678' $secondPassword
    Set-Scenario 'success'
    $oldBytes = [IO.File]::ReadAllBytes($credFile)
    Invoke-Vpn @('--remember')
    Assert-Equal $global:ZjuTestExitCode 0 'Replacement --remember exit code'
    Assert-Equal $global:ZjuTestPromptCount 2 'Replacement --remember prompts'
    Assert-LastCall '12345678' $secondPassword 'Replacement client credentials'
    $newBytes = [IO.File]::ReadAllBytes($credFile)
    Assert-True ($newBytes.Length -ne $oldBytes.Length -or (Compare-Object $oldBytes $newBytes)) 'Replacement did not update credential file'
    Assert-NoPlaintext $credFile '12345678' $secondPassword
    Clear-Calls
    Set-Typed 'wrong@example.invalid' 'wrong-password'
    Set-Scenario 'success'
    Invoke-Vpn
    Assert-Equal $global:ZjuTestExitCode 0 'Replaced cached login exit code'
    Assert-Equal $global:ZjuTestPromptCount 0 'Replaced cached login must not prompt'
    Assert-LastCall '12345678' $secondPassword 'Replaced cached account and password'

    # Failed --remember does not replace the previous saved pair or mix accounts.
    Clear-Calls
    $before = [IO.File]::ReadAllBytes($credFile)
    Set-Typed 'third@example.invalid' 'third-password'
    Set-Scenario 'fail' 3
    Invoke-Vpn @('--remember')
    Assert-Equal $global:ZjuTestExitCode 3 'Failed --remember exit code'
    Assert-Equal $global:ZjuTestPromptCount 2 'Failed --remember prompts'
    Assert-LastCall 'third@example.invalid' 'third-password' 'Failed --remember attempt'
    Assert-BytesEqual $before ([IO.File]::ReadAllBytes($credFile)) 'Failed --remember must keep old file'
    Clear-Calls
    Set-Typed 'wrong@example.invalid' 'wrong-password'
    Set-Scenario 'success'
    Invoke-Vpn
    Assert-Equal $global:ZjuTestPromptCount 0 'Old cached login must not prompt'
    Assert-LastCall '12345678' $secondPassword 'Failed --remember must not mix accounts'

    # Already logged in and failed fresh logins never create credentials.
    Remove-Item -LiteralPath $credFile -Force
    Clear-Calls
    Set-Typed 'already@example.invalid' 'already-password'
    Set-Scenario 'already' 0
    Invoke-Vpn @('--remember')
    Assert-Equal $global:ZjuTestExitCode 0 'Already logged in exit code'
    Assert-Equal $global:ZjuTestPromptCount 2 'Already logged in prompts'
    Assert-LastCall 'already@example.invalid' 'already-password' 'Already logged in call'
    Assert-True (-not (Test-Path -LiteralPath $credFile)) 'Already logged in must not save credentials'
    Clear-Calls
    Set-Typed 'noauth@example.invalid' 'noauth-password'
    Set-Scenario 'started-no-auth' 0
    Invoke-Vpn @('--remember')
    Assert-Equal $global:ZjuTestExitCode 0 'Startup without password POST exit code'
    Assert-LastCall 'noauth@example.invalid' 'noauth-password' 'Startup without password POST call'
    Assert-True (-not (Test-Path -LiteralPath $credFile)) 'Startup without password POST must not save credentials'
    Clear-Calls
    Set-Typed 'freshfail@example.invalid' 'fresh-fail-password'
    Set-Scenario 'fail' 4
    Invoke-Vpn @('--remember')
    Assert-Equal $global:ZjuTestExitCode 4 'Fresh failed --remember exit code'
    Assert-True (-not (Test-Path -LiteralPath $credFile)) 'Failed remember must not save credentials'

    # Explicit rejection of a cached password deletes the cache and stops.
    Set-Typed '12345678' $secondPassword
    Set-Scenario 'success'
    Invoke-Vpn @('--remember')
    Assert-True (Test-Path -LiteralPath $credFile) 'Setup --remember failed'
    Clear-Calls
    Set-Typed 'manual@example.invalid' 'manual-password'
    Set-Scenario 'reject' 7
    Invoke-Vpn
    Assert-Equal $global:ZjuTestExitCode 7 'Rejected cached login exit code'
    Assert-Equal $global:ZjuTestPromptCount 0 'Rejected cached login must not prompt'
    Assert-LastCall '12345678' $secondPassword 'Rejected cached login attempt'
    Assert-True (-not (Test-Path -LiteralPath $credFile)) 'Rejected cached password must delete credentials'
    Clear-Calls
    Set-Typed 'manual@example.invalid' 'manual-password'
    Set-Scenario 'success'
    Invoke-Vpn
    Assert-Equal $global:ZjuTestExitCode 0 'Manual login after rejection exit code'
    Assert-Equal $global:ZjuTestPromptCount 2 'Manual login after rejection prompts'
    Assert-LastCall 'manual@example.invalid' 'manual-password' 'Manual login after rejection'
    Assert-True (-not (Test-Path -LiteralPath $credFile)) 'Manual normal login must not save credentials'

    # Network errors preserve the cached credentials for later use.
    Clear-Calls
    Set-Typed 'keep@example.invalid' 'keep-password'
    Set-Scenario 'success'
    Invoke-Vpn @('--remember')
    $before = [IO.File]::ReadAllBytes($credFile)
    Clear-Calls
    Set-Typed 'wrong@example.invalid' 'wrong-password'
    Set-Scenario 'network' 6
    Invoke-Vpn
    Assert-Equal $global:ZjuTestExitCode 6 'Network error exit code'
    Assert-Equal $global:ZjuTestPromptCount 0 'Network error must not prompt'
    Assert-LastCall 'keep@example.invalid' 'keep-password' 'Network error cached attempt'
    Assert-BytesEqual $before ([IO.File]::ReadAllBytes($credFile)) 'Network error must keep credentials'
    Clear-Calls
    Set-Typed 'wrong@example.invalid' 'wrong-password'
    Set-Scenario 'success'
    Invoke-Vpn
    Assert-Equal $global:ZjuTestExitCode 0 'Cached login after network error exit code'
    Assert-Equal $global:ZjuTestPromptCount 0 'Cached login after network error prompts'
    Assert-LastCall 'keep@example.invalid' 'keep-password' 'Cached login after network error'

    # --no-cache always prompts manually and never reads or writes the cache.
    $before = [IO.File]::ReadAllBytes($credFile)
    Clear-Calls
    Set-Typed 'nocache@example.invalid' 'nocache-password'
    Set-Scenario 'success'
    Invoke-Vpn @('--no-cache')
    Assert-Equal $global:ZjuTestExitCode 0 '--no-cache exit code'
    Assert-Equal $global:ZjuTestPromptCount 2 '--no-cache prompts'
    Assert-LastCall 'nocache@example.invalid' 'nocache-password' '--no-cache manual credentials'
    Assert-BytesEqual $before ([IO.File]::ReadAllBytes($credFile)) '--no-cache must keep cached file'
    Clear-Calls
    Set-Typed 'reject@example.invalid' 'reject-password'
    Set-Scenario 'reject' 7
    Invoke-Vpn @('--no-cache')
    Assert-Equal $global:ZjuTestExitCode 7 '--no-cache rejection exit code'
    Assert-Equal $global:ZjuTestPromptCount 2 '--no-cache rejection prompts'
    Assert-LastCall 'reject@example.invalid' 'reject-password' '--no-cache rejection credentials'
    Assert-BytesEqual $before ([IO.File]::ReadAllBytes($credFile)) '--no-cache rejection must not delete cache'
    Remove-Item -LiteralPath $credFile -Force
    Clear-Calls
    Set-Typed 'fresh@example.invalid' 'fresh-password'
    Set-Scenario 'success'
    Invoke-Vpn @('--no-cache')
    Assert-Equal $global:ZjuTestExitCode 0 '--no-cache fresh exit code'
    Assert-Equal $global:ZjuTestPromptCount 2 '--no-cache fresh prompts'
    Assert-LastCall 'fresh@example.invalid' 'fresh-password' '--no-cache fresh credentials'
    Assert-True (-not (Test-Path -LiteralPath $credFile)) '--no-cache must not create credentials'

    # --forget deletes idempotently without contacting the client.
    Clear-Calls
    Set-Typed 'forget@example.invalid' 'forget-password'
    Set-Scenario 'success'
    Invoke-Vpn @('--remember')
    Assert-True (Test-Path -LiteralPath $credFile) 'Setup for --forget failed'
    Clear-Calls
    Set-Typed 'wrong@example.invalid' 'wrong-password'
    Set-Scenario 'success'
    Invoke-Vpn @('--forget')
    Assert-Equal $global:ZjuTestExitCode 0 '--forget exit code'
    Assert-Equal $global:ZjuTestPromptCount 0 '--forget must not prompt'
    Assert-Equal @(Get-Calls).Count 0 '--forget must not run the client'
    Assert-True (-not (Test-Path -LiteralPath $credFile)) '--forget must delete credentials'
    Invoke-Vpn @('--forget')
    Assert-Equal $global:ZjuTestExitCode 0 'Repeated --forget exit code'
    Assert-Equal $global:ZjuTestPromptCount 0 'Repeated --forget must not prompt'
    Assert-Equal @(Get-Calls).Count 0 'Repeated --forget must not run the client'

    # Unavailable or corrupt cache falls back to manual login without writing.
    [IO.Directory]::CreateDirectory((Split-Path -Parent $credFile)) | Out-Null
    [IO.File]::WriteAllBytes($credFile, [Text.Encoding]::UTF8.GetBytes('not-a-dpapi-blob'))
    $before = [IO.File]::ReadAllBytes($credFile)
    Clear-Calls
    Set-Typed 'fallback@example.invalid' 'fallback-password'
    Set-Scenario 'success'
    Invoke-Vpn
    Assert-Equal $global:ZjuTestExitCode 0 'Corrupt cache fallback exit code'
    Assert-Equal $global:ZjuTestPromptCount 2 'Corrupt cache must fall back to prompts'
    Assert-LastCall 'fallback@example.invalid' 'fallback-password' 'Corrupt cache fallback credentials'
    Assert-BytesEqual $before ([IO.File]::ReadAllBytes($credFile)) 'Corrupt cache must not be overwritten'

    # --debug stays manual and never reads or writes credentials.
    Remove-Item -LiteralPath $credFile -Force
    Clear-Calls
    Set-Typed 'debugseed@example.invalid' 'debug-seed-password'
    Set-Scenario 'success'
    Invoke-Vpn @('--remember')
    $before = [IO.File]::ReadAllBytes($credFile)
    Clear-Calls
    Set-Typed 'debug@example.invalid' 'debug-manual-password'
    Set-Scenario 'success'
    Invoke-Vpn @('--debug')
    Assert-Equal $global:ZjuTestExitCode 0 '--debug exit code'
    Assert-Equal $global:ZjuTestPromptCount 2 '--debug must prompt manually'
    Assert-LastCall 'debug@example.invalid' 'debug-manual-password' '--debug manual credentials'
    Assert-BytesEqual $before ([IO.File]::ReadAllBytes($credFile)) '--debug must keep cached file'
    Remove-Item -LiteralPath $credFile -Force
    Clear-Calls
    Set-Typed 'debugfresh@example.invalid' 'debug-fresh-password'
    Set-Scenario 'success'
    Invoke-Vpn @('--debug')
    Assert-Equal $global:ZjuTestExitCode 0 '--debug fresh exit code'
    Assert-True (-not (Test-Path -LiteralPath $credFile)) '--debug must not create credentials'

    # --remember saves as soon as the client reports startup, not at exit.
    $wrapper = Join-Path $dir 'run-remember.ps1'
    @'
function Read-Host([string]$Prompt, [switch]$AsSecureString) {
    if ($AsSecureString) { return ConvertTo-SecureString $env:TEST_TYPED_PASSWORD -AsPlainText -Force }
    return $env:TEST_TYPED_ACCOUNT
}
& (Join-Path $PSScriptRoot 'start-atrust.ps1') --remember
exit $LASTEXITCODE
'@ | Set-Content -LiteralPath $wrapper -Encoding ASCII
    Clear-Calls
    $env:TEST_TYPED_ACCOUNT = 'slow@example.invalid'
    $env:TEST_TYPED_PASSWORD = 'slow-password'
    Set-Scenario 'slow-success' 0
    $process = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$wrapper`"" -PassThru -WindowStyle Hidden
    try {
        $deadline = [DateTime]::UtcNow.AddSeconds(5)
        while (-not (Test-Path -LiteralPath $credFile) -and [DateTime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 50
        }
        $savedEarly = Test-Path -LiteralPath $credFile
        $exitedEarly = $process.HasExited
        if (-not $process.WaitForExit(10000)) { throw 'Slow --remember client did not exit' }
        Assert-True $savedEarly 'Credentials were not saved while the client was running'
        Assert-True (-not $exitedEarly) 'Credentials were only saved after the client exited'
        Assert-Equal $process.ExitCode 0 'Slow --remember exit code'
    } finally {
        if (-not $process.HasExited) { $process.Kill() }
    }
    Clear-Calls
    Set-Typed 'wrong@example.invalid' 'wrong-password'
    Set-Scenario 'success'
    Invoke-Vpn
    Assert-Equal $global:ZjuTestPromptCount 0 'Immediately saved login must not prompt'
    Assert-LastCall 'slow@example.invalid' 'slow-password' 'Immediately saved login credentials'
    Write-Output 'Passed saved credential storage, reuse, replacement, rejection, network, --no-cache, --forget, --debug and immediate-save checks.'
} finally {
    $env:LOCALAPPDATA = $originalLocalAppData
    foreach ($name in 'FAKE_RECORD','FAKE_SCENARIO','FAKE_EXIT','TEST_TYPED_ACCOUNT','TEST_TYPED_PASSWORD') {
        Remove-Item "Env:$name" -ErrorAction SilentlyContinue
    }
    Set-Location ([IO.Path]::GetTempPath())
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}
