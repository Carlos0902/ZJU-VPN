# Optional saved login for Windows, encrypted with the current user's DPAPI key.
function Initialize-ZjuDpapi {
    if (-not ('System.Security.Cryptography.ProtectedData' -as [type])) {
        Add-Type -AssemblyName System.Security
    }
}

function Get-ZjuCredentialPath {
    return (Join-Path (Join-Path $env:LOCALAPPDATA 'ZJU-VPN') 'credentials.dat')
}

function Save-ZjuCredential {
    param(
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][string]$Password
    )
    Initialize-ZjuDpapi
    $path = Get-ZjuCredentialPath
    $dir = Split-Path -Parent $path
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    $json = [ordered]@{ version = 1; username = $Username; password = $Password } | ConvertTo-Json -Compress
    $plain = [Text.Encoding]::UTF8.GetBytes($json)
    try {
        $blob = [Security.Cryptography.ProtectedData]::Protect($plain, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    } finally {
        [Array]::Clear($plain, 0, $plain.Length)
    }
    $temp = Join-Path $dir ('.credentials.{0}.tmp' -f [Guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllBytes($temp, $blob)
        if ([IO.File]::Exists($path)) {
            [IO.File]::Replace($temp, $path, [NullString]::Value)
        } else {
            [IO.File]::Move($temp, $path)
        }
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

function Get-ZjuCredential {
    $path = Get-ZjuCredentialPath
    if (-not [IO.File]::Exists($path)) { return $null }
    $plain = $null
    try {
        Initialize-ZjuDpapi
        $blob = [IO.File]::ReadAllBytes($path)
        $plain = [Security.Cryptography.ProtectedData]::Unprotect($blob, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
        $value = ([Text.Encoding]::UTF8.GetString($plain)) | ConvertFrom-Json
        if ($null -eq $value -or $value.version -ne 1) { return $null }
        $username = [string]$value.username
        $password = [string]$value.password
        if ([string]::IsNullOrWhiteSpace($username) -or [string]::IsNullOrEmpty($password)) { return $null }
        return [pscustomobject]@{ Username = $username; Password = $password }
    } catch {
        return $null
    } finally {
        if ($null -ne $plain) { [Array]::Clear($plain, 0, $plain.Length) }
    }
}

function Remove-ZjuCredential {
    $path = Get-ZjuCredentialPath
    if ([IO.File]::Exists($path)) {
        [IO.File]::Delete($path)
        return $true
    }
    return $false
}

function Initialize-ZjuClientRunner {
    if ('ZjuVpn.ClientRun' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace ZjuVpn {
    public sealed class ClientRun : IDisposable {
        private readonly Process process;
        private readonly Thread outThread;
        private readonly Thread errThread;
        private readonly object gate = new object();
        private static readonly Regex Timestamp = new Regex(@"^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} ", RegexOptions.Compiled);
        private bool started;
        private bool alreadyLoggedIn;
        private bool passwordSubmitted;
        private bool passwordRejected;

        public ClientRun(string fileName, string arguments, string username, string password) {
            ProcessStartInfo info = new ProcessStartInfo();
            info.FileName = fileName;
            info.Arguments = arguments;
            info.UseShellExecute = false;
            info.RedirectStandardOutput = true;
            info.RedirectStandardError = true;
            info.RedirectStandardInput = false;
            info.EnvironmentVariables["ZJU_CONNECT_USERNAME"] = username;
            info.EnvironmentVariables["ZJU_CONNECT_PASSWORD"] = password;
            process = new Process();
            process.StartInfo = info;
            if (!process.Start()) throw new InvalidOperationException("Could not start client.");
            outThread = new Thread(delegate() { Pump(process.StandardOutput.BaseStream, Console.OpenStandardOutput()); });
            errThread = new Thread(delegate() { Pump(process.StandardError.BaseStream, Console.OpenStandardError()); });
            outThread.IsBackground = true;
            errThread.IsBackground = true;
            outThread.Start();
            errThread.Start();
        }

        public bool Started { get { lock (gate) { return started; } } }
        public bool AlreadyLoggedIn { get { lock (gate) { return alreadyLoggedIn; } } }
        public bool PasswordSubmitted { get { lock (gate) { return passwordSubmitted; } } }
        public bool PasswordRejected { get { lock (gate) { return passwordRejected; } } }
        public bool HasExited {
            get {
                try { return process.HasExited; } catch { return true; }
            }
        }

        public int Complete() {
            process.WaitForExit();
            outThread.Join();
            errThread.Join();
            return process.ExitCode;
        }

        private void Pump(Stream source, Stream target) {
            byte[] buffer = new byte[4096];
            Decoder decoder = Encoding.UTF8.GetDecoder();
            char[] chars = new char[Encoding.UTF8.GetMaxCharCount(buffer.Length)];
            StringBuilder pending = new StringBuilder();
            try {
                int read;
                while ((read = source.Read(buffer, 0, buffer.Length)) > 0) {
                    try {
                        target.Write(buffer, 0, read);
                        target.Flush();
                    } catch { }
                    int count = decoder.GetChars(buffer, 0, read, chars, 0);
                    for (int i = 0; i < count; i++) {
                        char c = chars[i];
                        if (c == '\n') {
                            string line = pending.ToString();
                            pending.Length = 0;
                            if (line.EndsWith("\r")) line = line.Substring(0, line.Length - 1);
                            Observe(line);
                        } else {
                            pending.Append(c);
                            if (pending.Length > 8192) {
                                Observe(pending.ToString());
                                pending.Length = 0;
                            }
                        }
                    }
                }
                if (pending.Length > 0) Observe(pending.ToString());
            } catch { }
        }

        private void Observe(string line) {
            string message = Timestamp.Replace(line, "");
            if (message == "Perform POST /passport/v1/auth/psw") { lock (gate) { passwordSubmitted = true; } }
            if (message == "VPN client started") { lock (gate) { started = true; } }
            if (message == "Already logged in") { lock (gate) { alreadyLoggedIn = true; } }
            if (message.IndexOf("password authentication failed", StringComparison.OrdinalIgnoreCase) >= 0 ||
                message.IndexOf("75500000", StringComparison.Ordinal) >= 0) {
                lock (gate) { passwordRejected = true; }
            }
        }

        public void Dispose() {
            try { if (!process.HasExited) process.Kill(); } catch { }
            try { process.WaitForExit(2000); } catch { }
            try { outThread.Join(2000); } catch { }
            try { errThread.Join(2000); } catch { }
            try { process.Dispose(); } catch { }
        }
    }
}
'@
}

function Invoke-ZjuClient {
    param(
        [Parameter(Mandatory)][string]$Client,
        [Parameter(Mandatory)][string[]]$ClientArgs,
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][string]$Password,
        [scriptblock]$OnStarted,
        [object[]]$OnStartedArgs = @()
    )
    Initialize-ZjuClientRunner
    $run = New-Object ZjuVpn.ClientRun -ArgumentList $Client, ($ClientArgs -join ' '), $Username, $Password
    $saved = $false
    try {
        while (-not $run.HasExited) {
            if ($null -ne $OnStarted -and -not $saved -and $run.PasswordSubmitted -and $run.Started -and -not $run.AlreadyLoggedIn -and -not $run.PasswordRejected) {
                & $OnStarted @OnStartedArgs
                $saved = $true
            }
            Start-Sleep -Milliseconds 50
        }
        $code = $run.Complete()
        if ($null -ne $OnStarted -and -not $saved -and $run.PasswordSubmitted -and $run.Started -and -not $run.AlreadyLoggedIn -and -not $run.PasswordRejected) {
            & $OnStarted @OnStartedArgs
        }
        return [pscustomobject]@{
            ExitCode = $code
            Started = $run.Started
            AlreadyLoggedIn = $run.AlreadyLoggedIn
            PasswordSubmitted = $run.PasswordSubmitted
            PasswordRejected = $run.PasswordRejected
        }
    } finally {
        $run.Dispose()
    }
}
