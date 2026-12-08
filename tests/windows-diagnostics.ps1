$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\diagnostics.ps1')
$dir = Join-Path $env:TEMP ([guid]::NewGuid().ToString())
New-Item $dir -ItemType Directory | Out-Null
try {
    $probe = @'
using System;
class Probe {
    static int Main() {
        Console.WriteLine("2026/12/08 21:00:00 Perform GET /public/manifest");
        Console.WriteLine("Perform GET /public/manifest?token=PRIVATE");
        Console.WriteLine("Login error: password authentication failed with code 75500000: PRIVATE You still have 8 attempts left");
        return 7;
    }
}
'@
    $exe = Join-Path $dir 'probe.exe'
    $path = Join-Path $dir 'probe.log'
    Add-Type -TypeDefinition $probe -OutputAssembly $exe -OutputType ConsoleApplication
    if ((Invoke-DiagnosticLogin $exe @() $path) -ne 7) { throw 'Expected client exit 7' }
    $events = @(Get-Content $path | ForEach-Object { ($_ -split ' ', 2)[1] })
    if (($events -join '|') -cne 'GET /public/manifest|Login error: password authentication failed with code 75500000: PRIVATE You still have 8 attempts left|client exit=7') {
        throw 'Unexpected diagnostic events'
    }
} finally {
    Remove-Item -LiteralPath $dir -Recurse -Force
}
