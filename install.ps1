# Windows PowerShell 5.1+
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
# PROCESSOR_ARCHITEW6432 identifies the native system under WOW64.
$nativeArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
switch ($nativeArch) {
    'AMD64' { $arch = 'amd64'; $digest = 'e14de6f0ede80f5ad9b6b865d33c61960206f27d02eb24f81643c709d97265c8' }
    'ARM64' { $arch = 'arm64'; $digest = '3701487b9d03b14351fd38a14f7c5137be3bc17668557a6603221e56e5be5eff' }
    default { throw "Unsupported Windows architecture: $nativeArch" }
}

function Get-VerifiedZip($Url, $Hash, $Name) {
    $zip = Join-Path $tempDir "$Name.zip"
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $zip
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash -ne $Hash) {
        throw "Checksum mismatch: $Name"
    }
    Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $tempDir $Name)
}

$app = Join-Path $env:LOCALAPPDATA 'ZJU-VPN'
$bin = Join-Path $app 'bin'
$tempDir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
New-Item -Path $tempDir -ItemType Directory | Out-Null
try {
    Get-VerifiedZip "https://github.com/Mythologyli/zju-connect/releases/download/v1.3.1/zju-connect-windows-$arch.zip" $digest 'client'
    Get-VerifiedZip 'https://www.wintun.net/builds/wintun-0.14.1.zip' '07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51' 'driver'
    New-Item -Path $bin -ItemType Directory -Force | Out-Null
    Copy-Item -LiteralPath "$tempDir/client/zju-connect.exe","$tempDir/driver/wintun/bin/$arch/wintun.dll","$PSScriptRoot/start-atrust.ps1","$PSScriptRoot/credentials.ps1","$PSScriptRoot/diagnostics.ps1" -Destination $app -Force
    Copy-Item -LiteralPath "$PSScriptRoot/zju-vpn.cmd" -Destination $bin -Force
    & "$bin/zju-vpn.cmd" --version
    if ($LASTEXITCODE -ne 0) { throw 'Client launch failed.' }
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    if (($userPath -split ';') -notcontains $bin) {
        [Environment]::SetEnvironmentVariable('Path', (@($userPath, $bin) -ne '' -join ';'), 'User')
    }
    if (($env:Path -split ';') -notcontains $bin) { $env:Path += ";$bin" }
    Write-Host 'Installed. Open a new terminal and run zju-vpn.'
} finally {
    Remove-Item -LiteralPath $tempDir -Recurse -Force
}
