# Only fixed event names and numeric status fields enter the report.
function Get-LoginEvent([string]$Line) {
    $message = $Line -replace '^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} ', ''
    switch -Regex ($message) {
        '^Perform (GET /public/manifest|GET /passport/v1/public/(authConfig|checkCode)|POST /passport/v1/auth/psw)$' { return $Matches[1] }
        '^Starting login with auth type: auth/psw, login domain: Radius$' { return 'login domain=Radius type=auth/psw' }
        '^Captcha server started at http://127\.0\.0\.1:\d+/?$' { return 'captcha opened' }
        '^Captcha code received from browser$' { return 'captcha submitted' }
        '^Login error: password authentication failed with code (\d{1,10}):' {
            $event = "password authentication rejected code=$($Matches[1])"
            if ($message -match 'You still have (\d{1,3}) attempts left') { $event += " remaining=$($Matches[1])" }
            return $event
        }
        '^VPN client setup error:' { return 'client setup failed' }
    }
}

function Write-DiagnosticEvent([string]$Path, [string]$Event) {
    Add-Content -LiteralPath $Path -Encoding UTF8 -Value ("{0:o} {1}" -f [DateTime]::UtcNow, $Event)
}

function New-DiagnosticReport([string]$Mode) {
    $dir = Join-Path $env:LOCALAPPDATA 'ZJU-VPN\logs'
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    $path = Join-Path $dir ("{0}-{1:yyyyMMdd-HHmmss}-{2}.log" -f $Mode, [DateTime]::UtcNow, $PID)
    Write-Host "Diagnostic log: $path"
    Write-DiagnosticEvent $path "mode=$Mode windows=$([Environment]::OSVersion.Version) arch=$env:PROCESSOR_ARCHITECTURE powershell=$($PSVersionTable.PSVersion)"
    foreach ($file in 'start-atrust.ps1','zju-connect.exe','wintun.dll','diagnostics.ps1') {
        $hash = (Get-FileHash -LiteralPath (Join-Path $PSScriptRoot $file)).Hash
        Write-DiagnosticEvent $path "$file sha256=$hash"
    }
    Write-DiagnosticEvent $path 'server=vpn.zju.edu.cn protocol=atrust domain=Radius type=auth/psw'
    return $path
}

function Invoke-AuthInfo([string]$Client, [string]$Path) {
    $output = & $Client -protocol atrust -server vpn.zju.edu.cn -auth-info
    $code = $LASTEXITCODE
    Write-DiagnosticEvent $Path "auth-info exit=$code"
    if ($code -eq 0) {
        $options = ($output -join "`n") | ConvertFrom-Json
        foreach ($domain in 'Radius','local') {
            $found = @($options | Where-Object { $_.loginDomain -ceq $domain -and $_.authType -ceq 'auth/psw' }).Count -gt 0
            Write-DiagnosticEvent $Path "advertised domain=$domain type=auth/psw present=$found"
        }
    }
    return $code
}

function Invoke-DiagnosticLogin([string]$Client, [string[]]$ClientArgs, [string]$Path) {
    $proc = New-Object Diagnostics.Process
    $proc.StartInfo.FileName = $Client
    # All arguments come from the launcher's fixed options. Credentials use inherited environment variables.
    $proc.StartInfo.Arguments = $ClientArgs -join ' '
    $proc.StartInfo.UseShellExecute = $false
    $proc.StartInfo.RedirectStandardOutput = $true
    $proc.StartInfo.StandardOutputEncoding = [Text.Encoding]::UTF8
    $started = $false
    try {
        $started = $proc.Start()
        $buffer = New-Object char[] 4096
        $line = ''
        while (($n = $proc.StandardOutput.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = [string]::new($buffer, 0, $n)
            [Console]::Write($chunk)
            $parts = ($line + $chunk).Split([char]10)
            for ($i = 0; $i -lt $parts.Length - 1; $i++) {
                $event = Get-LoginEvent $parts[$i].TrimEnd([char]13)
                if ($event) { Write-DiagnosticEvent $Path $event }
            }
            $line = $parts[-1]
            if ($line.Length -gt 8192) { $line = '[truncated]' }
        }
        $proc.WaitForExit()
        Write-DiagnosticEvent $Path "client exit=$($proc.ExitCode)"
        return $proc.ExitCode
    } finally {
        if ($started -and !$proc.HasExited) { $proc.Kill() }
        $proc.Dispose()
    }
}
