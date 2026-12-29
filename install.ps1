# Windows PowerShell 5.1+
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
# v1.3.1 lacks SID refresh. This revision also keeps refresh alive after setup.
$revision = '85a7b6d287c6cf2c084b6920039ab1542614afe0'
$shortRevision = $revision.Substring(0, 7)
$goVersion = '1.27.5'
$nativeArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
switch ($nativeArch) {
    'AMD64' { $arch = 'amd64'; $goHash = 'd32fac0b088b92c35df5c230fd5e8a71f3b68c5196c5c53dd349cbcb989e1847' }
    'ARM64' { $arch = 'arm64'; $goHash = 'b7e41817ec8dac63a69df507c489b0ea4d958e7fd14fd16e2cf3656b14abf2ef' }
    default { throw "Unsupported Windows architecture: $nativeArch" }
}

function Get-VerifiedZip($Url, $Hash, $Name) {
    $zip = Join-Path $tempDir "$Name.zip"
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $zip
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash -ne $Hash) {
        throw "Checksum mismatch: $Name"
    }
    $destination = Join-Path $tempDir $Name
    New-Item -ItemType Directory -Path $destination | Out-Null
    & "$env:SystemRoot\System32\tar.exe" -xf $zip -C $destination
    if ($LASTEXITCODE -ne 0) { throw "Cannot extract $Name" }
}

function Build-ZjuClient {
    # Keep build settings and caches local to this installation.
    $settings = @{
        GOROOT = "$tempDir\toolchain\go"; GOTOOLCHAIN = 'local'; GOENV = 'off'
        GOPATH = "$tempDir\gopath"; GOMODCACHE = "$tempDir\modules"; GOCACHE = "$tempDir\cache"
        GOOS = 'windows'; GOARCH = $arch; CGO_ENABLED = '0'; GOWORK = 'off'; GOFLAGS = ''
    }
    if (!$env:GOPROXY) { $settings.GOPROXY = 'https://proxy.golang.org|https://goproxy.cn' }
    $saved = @{}
    Push-Location -LiteralPath "$tempDir\source\zju-connect-$revision"
    try {
        foreach ($name in $settings.Keys) {
            $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
            [Environment]::SetEnvironmentVariable($name, $settings[$name], 'Process')
        }
        $go = Join-Path $env:GOROOT 'bin\go.exe'
        $flags = "-s -w -buildid= -X main.zjuConnectVersion=dev -X main.CommitID=$shortRevision"
        & $go build -trimpath -buildvcs=false -mod=readonly -ldflags $flags -o "$tempDir\zju-connect.exe" .
        if ($LASTEXITCODE -ne 0) { throw 'ZJU Connect build failed. Check network access to GOPROXY.' }
        & $go mod verify
        if ($LASTEXITCODE -ne 0) { throw 'Go module verification failed.' }
    } finally {
        foreach ($name in $saved.Keys) {
            [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process')
        }
        Pop-Location
    }
}

$app = Join-Path $env:LOCALAPPDATA 'ZJU-VPN'
$bin = Join-Path $app 'bin'
$tempDir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
New-Item -Path $tempDir -ItemType Directory | Out-Null
try {
    Write-Host "Preparing ZJU Connect dev-$shortRevision for Windows $arch..."
    Get-VerifiedZip "https://codeload.github.com/Mythologyli/zju-connect/zip/$revision" '988b8e61c36d367ac8bf319bdab8932a21912c85ccaf36fbf59887f89f2a5b82' 'source'
    Get-VerifiedZip "https://dl.google.com/go/go$goVersion.windows-$arch.zip" $goHash 'toolchain'
    Get-VerifiedZip 'https://www.wintun.net/builds/wintun-0.14.1.zip' '07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51' 'driver'
    Build-ZjuClient
    $version = & "$tempDir\zju-connect.exe" --version
    if ($LASTEXITCODE -ne 0 -or $version -ne "ZJU Connect dev-$shortRevision") { throw 'Unexpected build version.' }
    New-Item -Path $bin -ItemType Directory -Force | Out-Null
    Copy-Item -LiteralPath "$tempDir/zju-connect.exe","$tempDir/driver/wintun/bin/$arch/wintun.dll","$PSScriptRoot/start-atrust.ps1","$PSScriptRoot/credentials.ps1","$PSScriptRoot/diagnostics.ps1" -Destination $app -Force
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
