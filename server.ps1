param(
    [int]$Port = 8765,
    [switch]$NoBrowser
)

$ErrorActionPreference = "Stop"

# Ensure TLS 1.2 for GitHub, GitLab, and Google downloads on Windows PowerShell 5.1
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 -bor 3072

Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.Net.Http

$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$WebDir = Join-Path $RootDir "web"
$DataDir = Join-Path $RootDir "data"
$ToolsDir = Join-Path $RootDir "tools"
$DownloadsDir = Join-Path $RootDir "downloads"
$BackupsDir = Join-Path $RootDir "backups"
$DevicesFile = Join-Path $DataDir "devices.json"
$PackagesFile = Join-Path $DataDir "packages.json"
$AppsFile = Join-Path $DataDir "apps.json"

foreach ($d in @($DataDir, $ToolsDir, $DownloadsDir, $BackupsDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# Compile lightweight C# helper for fast parallel TCP subnet scan and non-deadlocking process execution
$csharpCode = @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading.Tasks;

public class MiProcResult {
    public int ExitCode;
    public string StdOut;
    public string StdErr;
    public bool TimedOut;
}

public class MiHttpContext {
    private TcpClient _client;
    private NetworkStream _stream;
    public string Method;
    public string Path;
    public Dictionary<string, string> Query = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
    public string Body = "";

    public MiHttpContext(TcpClient client, NetworkStream stream) {
        _client = client;
        _stream = stream;
    }

    public void SendBytes(int statusCode, string contentType, byte[] data) {
        try {
            string reason = statusCode == 200 ? "OK" : statusCode == 400 ? "Bad Request" : statusCode == 404 ? "Not Found" : "Internal Server Error";
            string header = "HTTP/1.1 " + statusCode + " " + reason + "\r\n"
                + "Content-Type: " + contentType + "\r\n"
                + "Content-Length: " + data.Length + "\r\n"
                + "Cache-Control: no-store\r\n"
                + "Connection: close\r\n\r\n";
            byte[] headerBytes = Encoding.ASCII.GetBytes(header);
            _stream.Write(headerBytes, 0, headerBytes.Length);
            if (data.Length > 0) {
                _stream.Write(data, 0, data.Length);
            }
            _stream.Flush();
        } catch {
            // Client disconnected early
        } finally {
            try { _stream.Close(); } catch {}
            try { _client.Close(); } catch {}
        }
    }
}

public class MiHttpServer {
    private TcpListener _listener;
    public int Port { get; private set; }
    public bool IsListening { get; private set; }

    public MiHttpServer(int port) {
        Port = port;
        _listener = new TcpListener(IPAddress.Loopback, port);
    }

    public void Start() {
        _listener.Start();
        IsListening = true;
    }

    public void Stop() {
        IsListening = false;
        try { _listener.Stop(); } catch {}
    }

    public MiHttpContext AcceptContext() {
        while (IsListening) {
            TcpClient client = _listener.AcceptTcpClient();
            client.ReceiveTimeout = 10000;
            client.SendTimeout = 15000;
            NetworkStream stream = client.GetStream();
            try {
                // Read headers until \r\n\r\n
                var headerBuf = new MemoryStream();
                int b;
                int state = 0;
                while ((b = stream.ReadByte()) != -1) {
                    headerBuf.WriteByte((byte)b);
                    if (headerBuf.Length > 65536) break;
                    if (state == 0 && b == '\r') state = 1;
                    else if (state == 1 && b == '\n') state = 2;
                    else if (state == 2 && b == '\r') state = 3;
                    else if (state == 3 && b == '\n') break;
                    else state = (b == '\r') ? 1 : 0;
                }
                if (headerBuf.Length == 0) {
                    client.Close();
                    continue;
                }
                string headerText = Encoding.ASCII.GetString(headerBuf.ToArray());
                string[] lines = headerText.Split(new[] { "\r\n" }, StringSplitOptions.None);
                if (lines.Length == 0 || string.IsNullOrWhiteSpace(lines[0])) {
                    client.Close();
                    continue;
                }
                string[] reqParts = lines[0].Split(' ');
                if (reqParts.Length < 2) {
                    client.Close();
                    continue;
                }

                var ctx = new MiHttpContext(client, stream);
                ctx.Method = reqParts[0].ToUpperInvariant();
                string rawTarget = reqParts[1];
                int qIdx = rawTarget.IndexOf('?');
                if (qIdx >= 0) {
                    ctx.Path = Uri.UnescapeDataString(rawTarget.Substring(0, qIdx));
                    string qs = rawTarget.Substring(qIdx + 1);
                    foreach (string pair in qs.Split('&')) {
                        if (string.IsNullOrEmpty(pair)) continue;
                        int eq = pair.IndexOf('=');
                        if (eq >= 0) {
                            string k = Uri.UnescapeDataString(pair.Substring(0, eq).Replace('+', ' '));
                            string v = Uri.UnescapeDataString(pair.Substring(eq + 1).Replace('+', ' '));
                            ctx.Query[k] = v;
                        } else {
                            ctx.Query[Uri.UnescapeDataString(pair)] = "";
                        }
                    }
                } else {
                    ctx.Path = Uri.UnescapeDataString(rawTarget);
                }

                int contentLength = 0;
                for (int i = 1; i < lines.Length; i++) {
                    int colon = lines[i].IndexOf(':');
                    if (colon > 0) {
                        string hName = lines[i].Substring(0, colon).Trim();
                        string hVal = lines[i].Substring(colon + 1).Trim();
                        if (hName.Equals("Content-Length", StringComparison.OrdinalIgnoreCase)) {
                            int.TryParse(hVal, out contentLength);
                        }
                    }
                }

                if (contentLength > 0 && contentLength < 10485760) {
                    byte[] bodyBytes = new byte[contentLength];
                    int readTotal = 0;
                    while (readTotal < contentLength) {
                        int n = stream.Read(bodyBytes, readTotal, contentLength - readTotal);
                        if (n <= 0) break;
                        readTotal += n;
                    }
                    ctx.Body = Encoding.UTF8.GetString(bodyBytes, 0, readTotal);
                }

                return ctx;
            } catch {
                try { client.Close(); } catch {}
            }
        }
        return null;
    }
}

public static class MiTvNetHelper {
    public static string[] ScanSubnet(string prefix, int port, int timeoutMs) {
        var found = new List<string>();
        var lockObj = new object();
        var tasks = new List<Task>();

        for (int i = 1; i <= 254; i++) {
            string ip = prefix + "." + i.ToString();
            tasks.Add(Task.Run(async () => {
                try {
                    using (var client = new TcpClient()) {
                        var connectTask = client.ConnectAsync(ip, port);
                        var delayTask = Task.Delay(timeoutMs);
                        var completed = await Task.WhenAny(connectTask, delayTask);
                        if (completed == connectTask && client.Connected) {
                            lock (lockObj) {
                                found.Add(ip);
                            }
                        }
                    }
                } catch {
                    // Host unreachable or port closed
                }
            }));
        }

        Task.WhenAll(tasks).Wait();
        found.Sort((a, b) => {
            var pa = a.Split('.');
            var pb = b.Split('.');
            int la = int.Parse(pa[3]);
            int lb = int.Parse(pb[3]);
            return la.CompareTo(lb);
        });
        return found.ToArray();
    }

    public static MiProcResult RunProcess(string fileName, string arguments, int timeoutMs) {
        var result = new MiProcResult();
        var psi = new ProcessStartInfo();
        psi.FileName = fileName;
        psi.Arguments = arguments;
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        psi.StandardOutputEncoding = Encoding.UTF8;
        psi.StandardErrorEncoding = Encoding.UTF8;

        var stdout = new StringBuilder();
        var stderr = new StringBuilder();

        using (var proc = new Process()) {
            proc.StartInfo = psi;
            proc.OutputDataReceived += (s, e) => { if (e.Data != null) stdout.AppendLine(e.Data); };
            proc.ErrorDataReceived += (s, e) => { if (e.Data != null) stderr.AppendLine(e.Data); };
            proc.Start();
            proc.BeginOutputReadLine();
            proc.BeginErrorReadLine();

            bool exited = proc.WaitForExit(timeoutMs);
            if (!exited) {
                result.TimedOut = true;
                try { proc.Kill(); } catch {}
                result.ExitCode = -1;
            } else {
                proc.WaitForExit();
                result.ExitCode = proc.ExitCode;
                result.TimedOut = false;
            }
        }

        result.StdOut = stdout.ToString().Trim();
        result.StdErr = stderr.ToString().Trim();
        return result;
    }
}
"@

if (-not ("MiTvNetHelper" -as [type])) {
    Add-Type -TypeDefinition $csharpCode -Language CSharp
}

# Helper to decode unicode escapes cleanly while keeping server.ps1 pure ASCII
function U([string]$s) {
    if ($null -eq $s) { return "" }
    return [regex]::Replace($s, '\\u([0-9a-fA-F]{4})', {
        param($m)
        [char][convert]::ToInt32($m.Groups[1].Value, 16)
    })
}

function Read-Utf8Json([string]$path) {
    $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    return $raw | ConvertFrom-Json
}

function Write-Utf8Json([string]$path, $obj) {
    $json = ConvertTo-Json -InputObject $obj -Depth 12
    [System.IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding $false))
}

function Get-AdbPath {
    $localAdb = Join-Path $ToolsDir "platform-tools\adb.exe"
    if (Test-Path $localAdb) { return $localAdb }
    $cmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Invoke-Adb {
    param(
        [string[]]$ArgsList,
        [int]$TimeoutMs = 15000
    )
    $adb = Get-AdbPath
    if (-not $adb) {
        return @{
            ok = $false
            exitCode = -1
            stdout = ""
            stderr = (U "ADB n\u00e3o encontrado. Clique em 'Instalar ADB Autom\u00e1tico' no topo do painel.")
            timedOut = $false
        }
    }
    $escaped = @()
    foreach ($a in $ArgsList) {
        if ($a -match '[\s"]') {
            $escaped += ('"' + ($a -replace '"', '\"') + '"')
        } else {
            $escaped += $a
        }
    }
    $argStr = $escaped -join " "
    $res = [MiTvNetHelper]::RunProcess($adb, $argStr, $TimeoutMs)
    return @{
        ok = (-not $res.TimedOut -and $res.ExitCode -eq 0)
        exitCode = $res.ExitCode
        stdout = $res.StdOut
        stderr = $res.StdErr
        timedOut = $res.TimedOut
        command = "adb $argStr"
    }
}

function Invoke-AdbShell {
    param(
        [string]$Serial,
        [string]$ShellCmd,
        [int]$TimeoutMs = 15000
    )
    return Invoke-Adb -ArgsList @("-s", $Serial, "shell", $ShellCmd) -TimeoutMs $TimeoutMs
}

function Get-LocalSubnets {
    $subnets = New-Object System.Collections.ArrayList
    try {
        $ifaces = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()
        foreach ($ni in $ifaces) {
            if ($ni.OperationalStatus -ne "Up") { continue }
            if ($ni.NetworkInterfaceType -eq "Loopback") { continue }
            $desc = ($ni.Description + " " + $ni.Name).ToLower()
            if ($desc -match "virtual|vmware|vbox|hyper-v|wsl|loopback|tailscale|zerotier|wireguard|openvpn") { continue }
            $props = $ni.GetIPProperties()
            foreach ($ua in $props.UnicastAddresses) {
                if ($ua.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                    $ipStr = $ua.Address.IPAddressToString
                    if ($ipStr -match '^(\d+\.\d+\.\d+)\.\d+$') {
                        $prefix = $Matches[1]
                        if (-not ($subnets | Where-Object { $_.prefix -eq $prefix })) {
                            [void]$subnets.Add(@{
                                prefix = $prefix
                                localIp = $ipStr
                                iface = $ni.Name
                            })
                        }
                    }
                }
            }
        }
    } catch {}
    return @($subnets)
}

function Get-SavedDevices {
    if (-not (Test-Path $DevicesFile)) {
        return @()
    }
    try {
        $data = Read-Utf8Json $DevicesFile
        if ($null -eq $data) { return @() }
        if ($data -is [System.Array]) { return @($data) }
        return @($data)
    } catch {
        return @()
    }
}

function Save-DeviceEntry($entry) {
    $list = New-Object System.Collections.ArrayList
    foreach ($d in (Get-SavedDevices)) { [void]$list.Add($d) }
    $id = if ($entry.id) { [string]$entry.id } else { ($entry.ip + ":" + $entry.port) }
    $existingIdx = -1
    for ($i = 0; $i -lt $list.Count; $i++) {
        if ($list[$i].id -eq $id -or ($list[$i].ip -eq $entry.ip -and [int]$list[$i].port -eq [int]$entry.port)) {
            $existingIdx = $i
            break
        }
    }
    $record = [ordered]@{
        id = $id
        name = if ($entry.name) { [string]$entry.name } else { "Android TV ($($entry.ip))" }
        ip = [string]$entry.ip
        port = if ($entry.port) { [int]$entry.port } else { 5555 }
        lastModel = if ($entry.lastModel) { [string]$entry.lastModel } else { "" }
        lastFriendlyModel = if ($entry.lastFriendlyModel) { [string]$entry.lastFriendlyModel } else { "" }
        lastAndroid = if ($entry.lastAndroid) { [string]$entry.lastAndroid } else { "" }
        lastSdk = if ($entry.lastSdk) { [int]$entry.lastSdk } else { 0 }
        updatedAt = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    }
    if ($existingIdx -ge 0) {
        $prev = $list[$existingIdx]
        if (-not $record.lastModel -and $prev.lastModel) { $record.lastModel = $prev.lastModel }
        if (-not $record.lastFriendlyModel -and $prev.lastFriendlyModel) { $record.lastFriendlyModel = $prev.lastFriendlyModel }
        if (-not $record.lastAndroid -and $prev.lastAndroid) { $record.lastAndroid = $prev.lastAndroid }
        if ($record.lastSdk -eq 0 -and $prev.lastSdk) { $record.lastSdk = [int]$prev.lastSdk }
        $list[$existingIdx] = $record
    } else {
        [void]$list.Add($record)
    }
    Write-Utf8Json $DevicesFile @($list)
    return $record
}

function Delete-DeviceEntry([string]$id) {
    $list = New-Object System.Collections.ArrayList
    foreach ($d in (Get-SavedDevices)) {
        if ($d.id -ne $id) { [void]$list.Add($d) }
    }
    Write-Utf8Json $DevicesFile @($list)
}

function Get-FriendlyXiaomiModel([string]$model, [string]$deviceCode, [string]$manufacturer) {
    $m = ($model + " " + $deviceCode).ToLower()
    if ($m -match "mibox3|once|mdz-16-ab") { return "Xiaomi Mi Box 3" }
    if ($m -match "mibox4|mdz-22-ab|oneday|mitv-axso0|mibox s") { return "Xiaomi Mi Box 4 / S" }
    if ($m -match "aquaman|mitv-aesp0|mitv-afkr0|mistick|mi tv stick|mdz-24-aa") { return "Xiaomi Mi TV Stick" }
    if ($m -match "mibox") { return "Xiaomi Mi Box ($model)" }
    $combined = ($manufacturer.Trim() + " " + $model.Trim()).Trim()
    if ($combined) { return $combined }
    return "Android TV"
}

function Get-AdbDeviceState([string]$serial) {
    $res = Invoke-Adb -ArgsList @("devices", "-l") -TimeoutMs 8000
    if (-not $res.ok) { return "error" }
    $lines = $res.stdout -split "`r?`n"
    foreach ($line in $lines) {
        $t = $line.Trim()
        if ($t -match "^$([regex]::Escape($serial))\s+(\S+)") {
            return $Matches[1]
        }
    }
    return "disconnected"
}

function Get-SettingValue([string]$serial, [string]$namespace, [string]$key) {
    $r = Invoke-AdbShell -Serial $serial -ShellCmd "settings get $namespace $key" -TimeoutMs 8000
    if (-not $r.ok) { return $null }
    $v = $r.stdout.Trim()
    if ($v -eq "" -or $v -eq "null") { return $null }
    return $v
}

function Get-DeviceSnapshot([string]$serial) {
    $model = (Invoke-AdbShell -Serial $serial -ShellCmd "getprop ro.product.model").stdout.Trim()
    $manufacturer = (Invoke-AdbShell -Serial $serial -ShellCmd "getprop ro.product.manufacturer").stdout.Trim()
    $deviceCode = (Invoke-AdbShell -Serial $serial -ShellCmd "getprop ro.product.device").stdout.Trim()
    $androidVer = (Invoke-AdbShell -Serial $serial -ShellCmd "getprop ro.build.version.release").stdout.Trim()
    $sdkStr = (Invoke-AdbShell -Serial $serial -ShellCmd "getprop ro.build.version.sdk").stdout.Trim()
    $abiList = (Invoke-AdbShell -Serial $serial -ShellCmd "getprop ro.product.cpu.abilist").stdout.Trim()
    $sdk = 0
    [void][int]::TryParse($sdkStr, [ref]$sdk)
    $friendly = Get-FriendlyXiaomiModel $model $deviceCode $manufacturer

    # Memory info
    $memRes = Invoke-AdbShell -Serial $serial -ShellCmd "cat /proc/meminfo"
    $memTotalMb = 0
    $memAvailMb = 0
    if ($memRes.ok) {
        if ($memRes.stdout -match "MemTotal:\s+(\d+)\s+kB") { $memTotalMb = [math]::Round([double]$Matches[1] / 1024) }
        if ($memRes.stdout -match "MemAvailable:\s+(\d+)\s+kB") { $memAvailMb = [math]::Round([double]$Matches[1] / 1024) }
        elseif ($memRes.stdout -match "MemFree:\s+(\d+)\s+kB") { $memAvailMb = [math]::Round([double]$Matches[1] / 1024) }
    }

    # Storage info (/data)
    $dfRes = Invoke-AdbShell -Serial $serial -ShellCmd "df -h /data"
    $storageText = ""
    if ($dfRes.ok) {
        $dfLines = ($dfRes.stdout -split "`r?`n") | Where-Object { $_.Trim() -ne "" }
        if ($dfLines.Count -ge 2) {
            $parts = $dfLines[$dfLines.Count - 1].Trim() -split "\s+"
            if ($parts.Count -ge 5) {
                $storageText = "$($parts[3]) livres de $($parts[1]) ($($parts[4]) usado)"
            }
        }
    }

    # Package lists
    $allRes = Invoke-AdbShell -Serial $serial -ShellCmd "pm list packages" -TimeoutMs 20000
    $disRes = Invoke-AdbShell -Serial $serial -ShellCmd "pm list packages -d" -TimeoutMs 20000
    $enRes = Invoke-AdbShell -Serial $serial -ShellCmd "pm list packages -e" -TimeoutMs 20000

    $allPkgs = New-Object System.Collections.ArrayList
    $disPkgs = New-Object System.Collections.ArrayList
    $enPkgs = New-Object System.Collections.ArrayList

    foreach ($line in ($allRes.stdout -split "`r?`n")) {
        if ($line.Trim() -match "^package:(.+)$") { [void]$allPkgs.Add($Matches[1].Trim()) }
    }
    foreach ($line in ($disRes.stdout -split "`r?`n")) {
        if ($line.Trim() -match "^package:(.+)$") { [void]$disPkgs.Add($Matches[1].Trim()) }
    }
    foreach ($line in ($enRes.stdout -split "`r?`n")) {
        if ($line.Trim() -match "^package:(.+)$") { [void]$enPkgs.Add($Matches[1].Trim()) }
    }

    $settings = [ordered]@{
        window_animation_scale = Get-SettingValue $serial "global" "window_animation_scale"
        transition_animation_scale = Get-SettingValue $serial "global" "transition_animation_scale"
        animator_duration_scale = Get-SettingValue $serial "global" "animator_duration_scale"
        private_dns_mode = Get-SettingValue $serial "global" "private_dns_mode"
        private_dns_specifier = Get-SettingValue $serial "global" "private_dns_specifier"
        activity_manager_constants = Get-SettingValue $serial "global" "activity_manager_constants"
        send_action_app_error = Get-SettingValue $serial "global" "send_action_app_error"
        wifi_scan_always_enabled = Get-SettingValue $serial "global" "wifi_scan_always_enabled"
        ble_scan_always_enabled = Get-SettingValue $serial "global" "ble_scan_always_enabled"
        dropbox_max_files = Get-SettingValue $serial "global" "dropbox_max_files"
    }

    return [ordered]@{
        serial = $serial
        model = $model
        manufacturer = $manufacturer
        deviceCode = $deviceCode
        friendlyModel = $friendly
        androidVersion = $androidVer
        sdk = $sdk
        supportsPrivateDns = ($sdk -ge 28)
        abiList = $abiList
        memTotalMb = $memTotalMb
        memAvailMb = $memAvailMb
        storageText = $storageText
        installedPackages = @($allPkgs)
        disabledPackages = @($disPkgs)
        enabledPackages = @($enPkgs)
        settings = $settings
    }
}

function Get-SafeDeviceKey([string]$serial) {
    return ($serial -replace '[^a-zA-Z0-9_-]', '_')
}

function Save-DeviceBackup([string]$serial, $snapshot, [string]$label) {
    $safeKey = Get-SafeDeviceKey $serial
    $baselinePath = Join-Path $BackupsDir "${safeKey}_baseline.json"
    $ts = (Get-Date).ToString("yyyyMMdd_HHmmss")
    $snapPath = Join-Path $BackupsDir "${safeKey}_${ts}.json"

    $payload = [ordered]@{
        id = "${safeKey}_${ts}"
        serial = $serial
        friendlyModel = $snapshot.friendlyModel
        model = $snapshot.model
        androidVersion = $snapshot.androidVersion
        sdk = $snapshot.sdk
        createdAt = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        label = $label
        isBaseline = $false
        enabledPackages = @($snapshot.enabledPackages)
        disabledPackages = @($snapshot.disabledPackages)
        settings = $snapshot.settings
    }

    if (-not (Test-Path $baselinePath)) {
        $basePayload = [ordered]@{}
        foreach ($k in $payload.Keys) { $basePayload[$k] = $payload[$k] }
        $basePayload.id = "${safeKey}_baseline"
        $basePayload.isBaseline = $true
        $basePayload.label = (U "Backup Original (antes da primeira altera\u00e7\u00e3o)")
        Write-Utf8Json $baselinePath $basePayload
        return $basePayload.id
    } else {
        Write-Utf8Json $snapPath $payload
        return $payload.id
    }
}

function Get-BackupsList([string]$serialFilter = "") {
    $items = New-Object System.Collections.ArrayList
    $files = Get-ChildItem -Path $BackupsDir -Filter "*.json" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    foreach ($f in $files) {
        try {
            $b = Read-Utf8Json $f.FullName
            if ($serialFilter -and $b.serial -ne $serialFilter) { continue }
            [void]$items.Add([ordered]@{
                id = $b.id
                fileName = $f.Name
                serial = $b.serial
                friendlyModel = $b.friendlyModel
                androidVersion = $b.androidVersion
                createdAt = $b.createdAt
                label = $b.label
                isBaseline = [bool]$b.isBaseline
                enabledCount = @($b.enabledPackages).Count
                disabledCount = @($b.disabledPackages).Count
            })
        } catch {}
    }
    return @($items)
}

function Install-PlatformTools {
    $url = "https://dl.google.com/android/repository/platform-tools-latest-windows.zip"
    $zipPath = Join-Path $DownloadsDir "platform-tools-latest-windows.zip"
    $extractRoot = $ToolsDir

    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add("User-Agent", "MiTvOptimizer/1.0")
    $wc.DownloadFile($url, $zipPath)

    $destDir = Join-Path $ToolsDir "platform-tools"
    if (Test-Path $destDir) {
        # Stop any running adb daemon from previous local installation before overwriting
        $oldAdb = Join-Path $destDir "adb.exe"
        if (Test-Path $oldAdb) {
            try { [void][MiTvNetHelper]::RunProcess($oldAdb, "kill-server", 5000) } catch {}
        }
        Remove-Item -Path $destDir -Recurse -Force
    }
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $extractRoot)

    $adb = Get-AdbPath
    if (-not $adb) {
        throw (U "Download conclu\u00eddo, mas adb.exe n\u00e3o foi encontrado ap\u00f3s extra\u00e7\u00e3o.")
    }
    $ver = Invoke-Adb -ArgsList @("version") -TimeoutMs 8000
    return @{
        ok = $true
        adbPath = $adb
        version = $ver.stdout
    }
}

function Resolve-AppDownloadUrl($appSpec, [string]$abiList) {
    $headers = @{ "User-Agent" = "MiTvOptimizer/1.0" }
    $is64Only = ($abiList -match "arm64-v8a") -and (-not ($abiList -match "armeabi-v7a"))
    $prefer32 = ($abiList -match "armeabi-v7a") -and (-not ($abiList -match "arm64-v8a"))
    # Most Mi Box 3/4 and Mi Stick 1080p run 32-bit Android TV (armeabi-v7a)
    if (-not $abiList) { $prefer32 = $true }

    if ($appSpec.sourceType -eq "github") {
        $apiUrl = "https://api.github.com/repos/$($appSpec.repo)/releases"
        $releases = Invoke-RestMethod -Uri $apiUrl -Headers $headers -TimeoutSec 25
        foreach ($rel in $releases) {
            if ($rel.draft) { continue }
            if (-not $appSpec.includePrerelease -and $rel.prerelease) { continue }
            $apkAssets = @($rel.assets | Where-Object { $_.name -match "\.apk$" })
            if ($apkAssets.Count -eq 0) { continue }

            $chosen = $null
            if ($appSpec.preferAbi) {
                if ($prefer32) {
                    $chosen = $apkAssets | Where-Object { $_.name -match "armeabi-v7a" } | Select-Object -First 1
                } elseif ($is64Only) {
                    $chosen = $apkAssets | Where-Object { $_.name -match "arm64-v8a" } | Select-Object -First 1
                }
                if (-not $chosen) {
                    $chosen = $apkAssets | Where-Object { $_.name -match "armeabi-v7a|universal" } | Select-Object -First 1
                }
            }
            if (-not $chosen -and $appSpec.assetPattern) {
                foreach ($pat in ($appSpec.assetPattern -split "\|")) {
                    $chosen = $apkAssets | Where-Object { $_.name -match $pat } | Select-Object -First 1
                    if ($chosen) { break }
                }
            }
            if (-not $chosen) { $chosen = $apkAssets[0] }

            return @{
                url = $chosen.browser_download_url
                fileName = $chosen.name
                version = $rel.tag_name
            }
        }
        throw (U "Nenhum APK encontrado nos releases oficiais do GitHub para $($appSpec.name).")
    } elseif ($appSpec.sourceType -eq "gitlab") {
        $apiUrl = "https://gitlab.com/api/v4/projects/$($appSpec.projectId)/releases"
        $releases = Invoke-RestMethod -Uri $apiUrl -Headers $headers -TimeoutSec 25
        foreach ($rel in $releases) {
            $candidates = New-Object System.Collections.ArrayList
            if ($rel.assets -and $rel.assets.links) {
                foreach ($lnk in $rel.assets.links) {
                    if ($lnk.url -match "\.apk$" -or $lnk.name -match "\.apk$") {
                        [void]$candidates.Add(@{ name = $lnk.name; url = $lnk.url })
                    }
                }
            }
            if ($candidates.Count -eq 0 -and $rel.description) {
                $matches = [regex]::Matches($rel.description, 'https?://[^\s\)\"<>]+\.apk')
                foreach ($m in $matches) {
                    $u = $m.Value
                    $fn = [System.IO.Path]::GetFileName(($u -split '\?')[0])
                    [void]$candidates.Add(@{ name = $fn; url = $u })
                }
                if ($candidates.Count -eq 0) {
                    $relMatches = [regex]::Matches($rel.description, '/uploads/[^\s\)\"<>]+\.apk')
                    foreach ($m in $relMatches) {
                        $u = "https://gitlab.com/flauncher/flauncher" + $m.Value
                        $fn = [System.IO.Path]::GetFileName($m.Value)
                        [void]$candidates.Add(@{ name = $fn; url = $u })
                    }
                }
            }
            if ($candidates.Count -eq 0) { continue }

            $chosen = $null
            if ($appSpec.assetPattern) {
                foreach ($pat in ($appSpec.assetPattern -split "\|")) {
                    $chosen = $candidates | Where-Object { $_.name -match $pat -or $_.url -match $pat } | Select-Object -First 1
                    if ($chosen) { break }
                }
            }
            if (-not $chosen) { $chosen = $candidates[0] }
            $fnClean = if ($chosen.name -match "\.apk$") { $chosen.name } else { "$($appSpec.id)_$($rel.tag_name).apk" }
            $fnClean = $fnClean -replace '[^a-zA-Z0-9._-]', '_'
            return @{
                url = $chosen.url
                fileName = $fnClean
                version = $rel.tag_name
            }
        }
        throw (U "Nenhum APK encontrado nos releases oficiais do GitLab para $($appSpec.name).")
    }
    throw "Unsupported sourceType"
}

function Send-JsonResponse($ctx, $obj, [int]$statusCode = 200) {
    $json = ConvertTo-Json -InputObject $obj -Depth 12
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $ctx.SendBytes($statusCode, "application/json; charset=utf-8", $bytes)
}

function Send-StaticFile($ctx, [string]$filePath) {
    if (-not (Test-Path $filePath)) {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes("Not Found")
        $ctx.SendBytes(404, "text/plain; charset=utf-8", $bytes)
        return
    }
    $ext = [System.IO.Path]::GetExtension($filePath).ToLower()
    $ct = switch ($ext) {
        ".html" { "text/html; charset=utf-8" }
        ".css"  { "text/css; charset=utf-8" }
        ".js"   { "application/javascript; charset=utf-8" }
        ".json" { "application/json; charset=utf-8" }
        ".svg"  { "image/svg+xml" }
        default { "application/octet-stream" }
    }
    $bytes = [System.IO.File]::ReadAllBytes($filePath)
    $ctx.SendBytes(200, $ct, $bytes)
}

function Read-RequestJson($ctx) {
    $body = $ctx.Body
    if (-not $body -or $body.Trim() -eq "") { return @{} }
    return ($body | ConvertFrom-Json)
}

# Start pure TCP loopback HTTP server on first available port starting at $Port
$listener = $null
$boundPort = $Port
for ($p = $Port; $p -lt ($Port + 15); $p++) {
    $tryListener = New-Object MiHttpServer($p)
    try {
        $tryListener.Start()
        $listener = $tryListener
        $boundPort = $p
        break
    } catch {
        try { $tryListener.Stop() } catch {}
    }
}

if (-not $listener) {
    Write-Host "ERRO: Nao foi possivel iniciar o servidor local nas portas $Port-$($Port+14)." -ForegroundColor Red
    exit 1
}

$url = "http://127.0.0.1:$boundPort/"
Write-Host ""
Write-Host "=====================================================" -ForegroundColor Cyan
Write-Host "   Mi TV Optimizer - Painel Local Android TV (ADB)   " -ForegroundColor Cyan
Write-Host "=====================================================" -ForegroundColor Cyan
Write-Host "  Servidor ativo em: $url" -ForegroundColor Green
Write-Host "  Mantenha esta janela aberta enquanto usa o painel." -ForegroundColor Gray
Write-Host "  Pressione Ctrl+C para encerrar." -ForegroundColor Gray
Write-Host ""

if (-not $NoBrowser) {
    Start-Process $url
}

$running = $true
$hardProtected = @(
    "com.android.systemui",
    "com.android.tv.settings",
    "com.android.bluetooth",
    "com.google.android.gms",
    "com.google.android.gsf",
    "com.google.android.tv.remote.service",
    "com.google.android.webview"
)

try {
    while ($running -and $listener.IsListening) {
        $ctx = $listener.AcceptContext()
        if ($null -eq $ctx) { break }
        $method = $ctx.Method
        $path = $ctx.Path

        try {
            if ($method -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
                Send-StaticFile $ctx (Join-Path $WebDir "index.html")
                continue
            }
            if ($method -eq "GET" -and $path -match "^/(styles\.css|app\.js)$") {
                Send-StaticFile $ctx (Join-Path $WebDir $Matches[1])
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/health") {
                Send-JsonResponse $ctx @{ ok = $true; port = $boundPort }
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/status") {
                $adb = Get-AdbPath
                $adbVer = ""
                if ($adb) {
                    $vRes = Invoke-Adb -ArgsList @("version") -TimeoutMs 5000
                    if ($vRes.ok) { $adbVer = ($vRes.stdout -split "`r?`n")[0] }
                }
                Send-JsonResponse $ctx @{
                    ok = $true
                    port = $boundPort
                    adbReady = [bool]$adb
                    adbPath = if ($adb) { $adb } else { "" }
                    adbVersion = $adbVer
                    subnets = @(Get-LocalSubnets)
                    devices = @(Get-SavedDevices)
                    backups = @(Get-BackupsList)
                }
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/catalog") {
                $pkgCat = Read-Utf8Json $PackagesFile
                $appCat = Read-Utf8Json $AppsFile
                Send-JsonResponse $ctx @{
                    ok = $true
                    packages = $pkgCat
                    apps = $appCat.apps
                }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/adb/install") {
                $res = Install-PlatformTools
                Send-JsonResponse $ctx $res
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/network/scan") {
                $body = Read-RequestJson $ctx
                $prefixes = New-Object System.Collections.ArrayList
                if ($body.prefix) {
                    $pClean = ($body.prefix.Trim() -replace '\.$', '')
                    if ($pClean -match '^\d+\.\d+\.\d+$') { [void]$prefixes.Add($pClean) }
                } else {
                    foreach ($s in (Get-LocalSubnets)) { [void]$prefixes.Add($s.prefix) }
                }
                $portToScan = if ($body.port) { [int]$body.port } else { 5555 }
                $foundHosts = New-Object System.Collections.ArrayList
                foreach ($pref in $prefixes) {
                    $ips = [MiTvNetHelper]::ScanSubnet($pref, $portToScan, 350)
                    foreach ($ip in $ips) {
                        [void]$foundHosts.Add(@{ ip = $ip; port = $portToScan })
                    }
                }
                Send-JsonResponse $ctx @{
                    ok = $true
                    scannedPrefixes = @($prefixes)
                    port = $portToScan
                    hosts = @($foundHosts)
                }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/devices/save") {
                $body = Read-RequestJson $ctx
                if (-not $body.ip) {
                    Send-JsonResponse $ctx @{ ok = $false; error = "IP obrigatorio." } 400
                    continue
                }
                $saved = Save-DeviceEntry $body
                Send-JsonResponse $ctx @{ ok = $true; device = $saved; devices = @(Get-SavedDevices) }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/devices/delete") {
                $body = Read-RequestJson $ctx
                if ($body.id) { Delete-DeviceEntry ([string]$body.id) }
                Send-JsonResponse $ctx @{ ok = $true; devices = @(Get-SavedDevices) }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/device/connect") {
                $body = Read-RequestJson $ctx
                $ip = ([string]$body.ip).Trim()
                $devPort = if ($body.port) { [int]$body.port } else { 5555 }
                $serial = "${ip}:${devPort}"
                $conn = Invoke-Adb -ArgsList @("connect", $serial) -TimeoutMs 10000
                Start-Sleep -Milliseconds 350
                $state = Get-AdbDeviceState $serial
                $msg = ""
                if ($state -eq "device") {
                    $msg = (U "Conectado com sucesso em $serial")
                } elseif ($state -eq "unauthorized") {
                    $msg = (U "Aguardando autoriza\u00e7\u00e3o na TV: marque 'Sempre permitir deste computador' e clique em OK na tela da TV, depois clique em Reconectar.")
                } elseif ($state -eq "offline") {
                    $msg = (U "Aparelho apareceu como offline. Verifique se a TV est\u00e1 ligada e com Depura\u00e7\u00e3o ADB ativa.")
                } else {
                    $msg = if ($conn.stdout) { $conn.stdout } elseif ($conn.stderr) { $conn.stderr } else { (U "N\u00e3o foi poss\u00edvel conectar em $serial. Verifique o IP e se a Depura\u00e7\u00e3o ADB est\u00e1 ativada.") }
                }
                Send-JsonResponse $ctx @{
                    ok = ($state -eq "device")
                    serial = $serial
                    state = $state
                    message = $msg
                    raw = $conn.stdout
                }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/device/disconnect") {
                $body = Read-RequestJson $ctx
                $serial = [string]$body.serial
                $res = Invoke-Adb -ArgsList @("disconnect", $serial) -TimeoutMs 8000
                Send-JsonResponse $ctx @{ ok = $true; raw = $res.stdout }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/device/inspect") {
                $body = Read-RequestJson $ctx
                $serial = [string]$body.serial
                $state = Get-AdbDeviceState $serial
                if ($state -ne "device") {
                    Send-JsonResponse $ctx @{
                        ok = $false
                        state = $state
                        error = (U "Dispositivo n\u00e3o est\u00e1 autorizado/conectado (estado: $state).")
                    } 400
                    continue
                }
                $snap = Get-DeviceSnapshot $serial

                # Update saved device metadata if saved
                $parts = $serial -split ":"
                if ($parts.Count -eq 2) {
                    $existing = (Get-SavedDevices) | Where-Object { $_.ip -eq $parts[0] -and [int]$_.port -eq [int]$parts[1] } | Select-Object -First 1
                    if ($existing) {
                        Save-DeviceEntry @{
                            id = $existing.id
                            name = $existing.name
                            ip = $existing.ip
                            port = $existing.port
                            lastModel = $snap.model
                            lastFriendlyModel = $snap.friendlyModel
                            lastAndroid = $snap.androidVersion
                            lastSdk = $snap.sdk
                        } | Out-Null
                    }
                }

                $backups = @(Get-BackupsList $serial)
                Send-JsonResponse $ctx @{
                    ok = $true
                    snapshot = $snap
                    backups = $backups
                    devices = @(Get-SavedDevices)
                }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/device/apply") {
                $body = Read-RequestJson $ctx
                $serial = [string]$body.serial
                $state = Get-AdbDeviceState $serial
                if ($state -ne "device") {
                    Send-JsonResponse $ctx @{ ok = $false; error = (U "Dispositivo n\u00e3o conectado (estado: $state).") } 400
                    continue
                }

                $catalog = Read-Utf8Json $PackagesFile
                $snapBefore = Get-DeviceSnapshot $serial
                $backupId = Save-DeviceBackup $serial $snapBefore (U "Antes de aplicar otimiza\u00e7\u00f5es")

                $logs = New-Object System.Collections.ArrayList
                [void]$logs.Add(@{
                    step = "backup"
                    status = "ok"
                    message = (U "Backup autom\u00e1tico salvo com seguran\u00e7a ($backupId).")
                })

                $stockLaunchers = @($catalog.stockLaunchers)
                $protectedIds = @($catalog.protectedPackages | ForEach-Object { $_.id })

                # 1. Disable selected packages (Safe & 100% Reversible mode)
                $pkgsToDisable = @($body.disablePackages)
                $installedSet = @{}
                foreach ($p in $snapBefore.installedPackages) { $installedSet[$p] = $true }
                $disabledSet = @{}
                foreach ($p in $snapBefore.disabledPackages) { $disabledSet[$p] = $true }

                foreach ($pkg in $pkgsToDisable) {
                    $pkgId = [string]$pkg
                    if (-not $pkgId) { continue }
                    if ($hardProtected -contains $pkgId -or $protectedIds -contains $pkgId) {
                        [void]$logs.Add(@{ step = "debloat"; target = $pkgId; status = "skipped"; message = (U "Protegido pelo sistema: $pkgId ignorado por seguran\u00e7a.") })
                        continue
                    }
                    if ($stockLaunchers -contains $pkgId) {
                        [void]$logs.Add(@{ step = "debloat"; target = $pkgId; status = "skipped"; message = (U "Launcher padr\u00e3o ($pkgId) deve ser alterado apenas na aba de Launcher com trava de seguran\u00e7a.") })
                        continue
                    }
                    if (-not $installedSet.ContainsKey($pkgId)) {
                        [void]$logs.Add(@{ step = "debloat"; target = $pkgId; status = "skipped"; message = (U "$pkgId n\u00e3o est\u00e1 instalado neste aparelho.") })
                        continue
                    }
                    if ($disabledSet.ContainsKey($pkgId)) {
                        [void]$logs.Add(@{ step = "debloat"; target = $pkgId; status = "skipped"; message = (U "$pkgId j\u00e1 estava desativado.") })
                        continue
                    }

                    $r = Invoke-AdbShell -Serial $serial -ShellCmd "pm disable-user --user 0 $pkgId" -TimeoutMs 12000
                    if ($r.ok -and ($r.stdout -match "disabled" -or $r.exitCode -eq 0)) {
                        [void]$logs.Add(@{ step = "debloat"; target = $pkgId; status = "ok"; message = (U "Desativado (revers\u00edvel): $pkgId") })
                    } else {
                        $errMsg = if ($r.stderr) { $r.stderr } else { $r.stdout }
                        [void]$logs.Add(@{ step = "debloat"; target = $pkgId; status = "error"; message = (U "N\u00e3o foi poss\u00edvel desativar ${pkgId}: $errMsg") })
                    }
                }

                # 2. Animation scales
                if ($body.animations -and $body.animations.enabled) {
                    $scale = [string]$body.animations.scale
                    if ($scale -notin @("0", "0.25", "0.5", "1")) { $scale = "0.5" }
                    foreach ($k in @("window_animation_scale", "transition_animation_scale", "animator_duration_scale")) {
                        $r = Invoke-AdbShell -Serial $serial -ShellCmd "settings put global $k $scale"
                        $st = if ($r.ok) { "ok" } else { "error" }
                        [void]$logs.Add(@{ step = "animations"; target = $k; status = $st; message = (U "Escala $k definida para ${scale}x") })
                    }
                }

                # 3. Private DNS (AdGuard DNS) on Android 9+ (SDK >= 28)
                if ($body.privateDns -and $body.privateDns.enabled) {
                    $dnsHost = if ($body.privateDns.hostname) { ([string]$body.privateDns.hostname).Trim() } else { "dns.adguard-dns.com" }
                    if ($snapBefore.sdk -lt 28) {
                        [void]$logs.Add(@{
                            step = "dns"
                            status = "skipped"
                            message = (U "DNS Privado ignorado: este aparelho roda Android $($snapBefore.androidVersion) (SDK $($snapBefore.sdk)). O recurso exige Android 9+.")
                        })
                    } else {
                        $r1 = Invoke-AdbShell -Serial $serial -ShellCmd "settings put global private_dns_mode hostname"
                        $r2 = Invoke-AdbShell -Serial $serial -ShellCmd "settings put global private_dns_specifier $dnsHost"
                        if ($r1.ok -and $r2.ok) {
                            [void]$logs.Add(@{ step = "dns"; status = "ok"; message = (U "DNS Privado configurado para $dnsHost (bloqueio de an\u00fancios/telemetria ativo).") })
                        } else {
                            [void]$logs.Add(@{ step = "dns"; status = "error"; message = (U "Falha ao configurar DNS Privado: $($r1.stderr) $($r2.stderr)") })
                        }
                    }
                }

                # 4. Memory & Privacy tweaks
                if ($body.memoryPrivacy) {
                    if ($body.memoryPrivacy.trimCaches) {
                        $r = Invoke-AdbShell -Serial $serial -ShellCmd "pm trim-caches 1024M" -TimeoutMs 25000
                        $st = if ($r.ok) { "ok" } else { "error" }
                        [void]$logs.Add(@{ step = "memory"; status = $st; message = (U "Limpeza de cache de aplicativos executada (pm trim-caches).") })
                    }
                    if ($body.memoryPrivacy.limitBackground) {
                        $maxProc = if ($body.memoryPrivacy.maxCachedProcesses) { [int]$body.memoryPrivacy.maxCachedProcesses } else { 4 }
                        if ($maxProc -lt 2) { $maxProc = 2 }
                        if ($maxProc -gt 16) { $maxProc = 16 }
                        $r = Invoke-AdbShell -Serial $serial -ShellCmd "settings put global activity_manager_constants max_cached_processes=$maxProc"
                        $st = if ($r.ok) { "ok" } else { "error" }
                        [void]$logs.Add(@{ step = "memory"; status = $st; message = (U "Limite de processos em cache ajustado para $maxProc (mais RAM livre).") })
                    }
                    if ($body.memoryPrivacy.disableTelemetry) {
                        $tweaks = @(
                            @{ k = "send_action_app_error"; v = "0"; label = "Envio de relatorios de erro" },
                            @{ k = "wifi_scan_always_enabled"; v = "0"; label = "Varredura Wi-Fi em segundo plano" },
                            @{ k = "ble_scan_always_enabled"; v = "0"; label = "Varredura Bluetooth BLE em segundo plano" },
                            @{ k = "dropbox_max_files"; v = "0"; label = "Logs internos DropBoxManager" }
                        )
                        foreach ($tw in $tweaks) {
                            $r = Invoke-AdbShell -Serial $serial -ShellCmd "settings put global $($tw.k) $($tw.v)"
                            $st = if ($r.ok) { "ok" } else { "error" }
                            [void]$logs.Add(@{ step = "privacy"; target = $tw.k; status = $st; message = (U "$($tw.label): desativado ($($tw.k)=$($tw.v))") })
                        }
                    }
                }

                $snapAfter = Get-DeviceSnapshot $serial
                Send-JsonResponse $ctx @{
                    ok = $true
                    backupId = $backupId
                    logs = @($logs)
                    snapshot = $snapAfter
                    backups = @(Get-BackupsList $serial)
                }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/device/app/install") {
                $body = Read-RequestJson $ctx
                $serial = [string]$body.serial
                $appId = [string]$body.appId
                $state = Get-AdbDeviceState $serial
                if ($state -ne "device") {
                    Send-JsonResponse $ctx @{ ok = $false; error = (U "Dispositivo n\u00e3o conectado (estado: $state).") } 400
                    continue
                }
                $appsData = Read-Utf8Json $AppsFile
                $appSpec = $appsData.apps | Where-Object { $_.id -eq $appId } | Select-Object -First 1
                if (-not $appSpec) {
                    Send-JsonResponse $ctx @{ ok = $false; error = "App desconhecido: $appId" } 404
                    continue
                }

                $abiList = (Invoke-AdbShell -Serial $serial -ShellCmd "getprop ro.product.cpu.abilist").stdout.Trim()
                $dlInfo = Resolve-AppDownloadUrl $appSpec $abiList
                $localApk = Join-Path $DownloadsDir $dlInfo.fileName

                if (-not (Test-Path $localApk) -or (Get-Item $localApk).Length -lt 100000 -or $body.forceRefresh) {
                    $wc = New-Object System.Net.WebClient
                    $wc.Headers.Add("User-Agent", "MiTvOptimizer/1.0")
                    $wc.DownloadFile($dlInfo.url, $localApk)
                }

                $inst = Invoke-Adb -ArgsList @("-s", $serial, "install", "-r", "-g", $localApk) -TimeoutMs 120000
                if (-not $inst.ok -and $inst.stderr -match "Unknown option: -g") {
                    $inst = Invoke-Adb -ArgsList @("-s", $serial, "install", "-r", $localApk) -TimeoutMs 120000
                }

                $success = ($inst.ok -and ($inst.stdout -match "Success"))
                $snapAfter = Get-DeviceSnapshot $serial
                Send-JsonResponse $ctx @{
                    ok = $success
                    app = $appSpec.name
                    version = $dlInfo.version
                    fileName = $dlInfo.fileName
                    sourceUrl = $dlInfo.url
                    message = if ($success) { (U "$($appSpec.name) ($($dlInfo.version)) instalado com sucesso!") } else { (U "Falha na instala\u00e7\u00e3o: $($inst.stdout) $($inst.stderr)") }
                    snapshot = $snapAfter
                }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/device/launcher/switch") {
                $body = Read-RequestJson $ctx
                $serial = [string]$body.serial
                $action = [string]$body.action  # "enable_alt" or "restore_stock"
                $targetPkg = [string]$body.targetPackage
                $targetActivity = [string]$body.homeActivity

                $state = Get-AdbDeviceState $serial
                if ($state -ne "device") {
                    Send-JsonResponse $ctx @{ ok = $false; error = (U "Dispositivo n\u00e3o conectado.") } 400
                    continue
                }

                $catalog = Read-Utf8Json $PackagesFile
                $stockLaunchers = @($catalog.stockLaunchers)
                $snapBefore = Get-DeviceSnapshot $serial
                $backupId = Save-DeviceBackup $serial $snapBefore (U "Antes de alterar Launcher ($action)")
                $logs = New-Object System.Collections.ArrayList

                if ($action -eq "enable_alt") {
                    # Strict safety interlock: verify alternative launcher is installed AND enabled!
                    if (-not $targetPkg -or ($snapBefore.enabledPackages -notcontains $targetPkg)) {
                        Send-JsonResponse $ctx @{
                            ok = $false
                            error = (U "Trava de seguran\u00e7a ativada: o launcher alternativo ($targetPkg) n\u00e3o est\u00e1 instalado e ativo neste aparelho. Instale-o primeiro antes de desativar o launcher padr\u00e3o.")
                        } 400
                        continue
                    }

                    if ($targetActivity) {
                        $rHome = Invoke-AdbShell -Serial $serial -ShellCmd "cmd package set-home-activity $targetActivity"
                        [void]$logs.Add(@{
                            step = "launcher"
                            status = if ($rHome.ok) { "ok" } else { "skipped" }
                            message = (U "Tentativa de definir Home padr\u00e3o para $targetActivity")
                        })
                    }

                    if ($body.disableStock) {
                        foreach ($stock in $stockLaunchers) {
                            if ($snapBefore.installedPackages -contains $stock) {
                                $rDis = Invoke-AdbShell -Serial $serial -ShellCmd "pm disable-user --user 0 $stock"
                                [void]$logs.Add(@{
                                    step = "launcher"
                                    status = if ($rDis.ok) { "ok" } else { "error" }
                                    message = if ($rDis.ok) { (U "Launcher padr\u00e3o desativado com seguran\u00e7a: $stock") } else { (U "Erro ao desativar ${stock}: $($rDis.stderr)") }
                                })
                            }
                        }
                    }

                    # Launch the new launcher immediately so the TV screen updates
                    if ($targetActivity) {
                        Invoke-AdbShell -Serial $serial -ShellCmd "am start -n $targetActivity" | Out-Null
                    } else {
                        Invoke-AdbShell -Serial $serial -ShellCmd "monkey -p $targetPkg -c android.intent.category.LAUNCHER 1" | Out-Null
                    }
                    [void]$logs.Add(@{ step = "launcher"; status = "ok"; message = (U "Novo launcher ($targetPkg) aberto na TV.") })
                } elseif ($action -eq "restore_stock") {
                    foreach ($stock in $stockLaunchers) {
                        if ($snapBefore.installedPackages -contains $stock) {
                            $rEn = Invoke-AdbShell -Serial $serial -ShellCmd "pm enable $stock"
                            [void]$logs.Add(@{
                                step = "launcher"
                                status = if ($rEn.ok) { "ok" } else { "error" }
                                message = if ($rEn.ok) { (U "Launcher padr\u00e3o reativado: $stock") } else { (U "Erro ao reativar ${stock}: $($rEn.stderr)") }
                            })
                        }
                    }
                    Invoke-AdbShell -Serial $serial -ShellCmd "input keyevent KEYCODE_HOME" | Out-Null
                }

                $snapAfter = Get-DeviceSnapshot $serial
                Send-JsonResponse $ctx @{
                    ok = $true
                    backupId = $backupId
                    logs = @($logs)
                    snapshot = $snapAfter
                    backups = @(Get-BackupsList $serial)
                }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/device/packages/toggle") {
                $body = Read-RequestJson $ctx
                $serial = [string]$body.serial
                $pkgId = [string]$body.packageId
                $enable = [bool]$body.enable

                $state = Get-AdbDeviceState $serial
                if ($state -ne "device") {
                    Send-JsonResponse $ctx @{ ok = $false; error = (U "Dispositivo n\u00e3o conectado.") } 400
                    continue
                }

                $catalog = Read-Utf8Json $PackagesFile
                $stockLaunchers = @($catalog.stockLaunchers)
                if (-not $enable) {
                    if ($hardProtected -contains $pkgId) {
                        Send-JsonResponse $ctx @{ ok = $false; error = (U "Pacote cr\u00edtico do sistema ($pkgId) bloqueado contra desativa\u00e7\u00e3o.") } 400
                        continue
                    }
                    if ($stockLaunchers -contains $pkgId) {
                        Send-JsonResponse $ctx @{ ok = $false; error = (U "Use a aba 'Launcher' para alterar o launcher padr\u00e3o com trava de seguran\u00e7a.") } 400
                        continue
                    }
                }

                $snapBefore = Get-DeviceSnapshot $serial
                Save-DeviceBackup $serial $snapBefore (U "Toggle individual: $pkgId") | Out-Null

                $cmd = if ($enable) { "pm enable $pkgId" } else { "pm disable-user --user 0 $pkgId" }
                $r = Invoke-AdbShell -Serial $serial -ShellCmd $cmd -TimeoutMs 12000
                $snapAfter = Get-DeviceSnapshot $serial
                Send-JsonResponse $ctx @{
                    ok = $r.ok
                    message = if ($r.ok) {
                        if ($enable) { (U "Reativado: $pkgId") } else { (U "Desativado: $pkgId") }
                    } else {
                        (U "Falha: $($r.stderr) $($r.stdout)")
                    }
                    snapshot = $snapAfter
                    backups = @(Get-BackupsList $serial)
                }
                continue
            }

            if ($method -eq "GET" -and $path -eq "/api/backups") {
                $serialFilter = if ($ctx.Query.ContainsKey("serial")) { $ctx.Query["serial"] } else { "" }
                Send-JsonResponse $ctx @{ ok = $true; backups = @(Get-BackupsList $serialFilter) }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/device/restore") {
                $body = Read-RequestJson $ctx
                $serial = [string]$body.serial
                $backupId = [string]$body.backupId

                $state = Get-AdbDeviceState $serial
                if ($state -ne "device") {
                    Send-JsonResponse $ctx @{ ok = $false; error = (U "Dispositivo n\u00e3o conectado.") } 400
                    continue
                }

                $backupFile = Join-Path $BackupsDir ($backupId + ".json")
                if (-not (Test-Path $backupFile)) {
                    Send-JsonResponse $ctx @{ ok = $false; error = (U "Arquivo de backup n\u00e3o encontrado: $backupId") } 404
                    continue
                }

                $bk = Read-Utf8Json $backupFile
                $snapCurrent = Get-DeviceSnapshot $serial
                $logs = New-Object System.Collections.ArrayList

                $currDisabled = @{}
                foreach ($p in $snapCurrent.disabledPackages) { $currDisabled[$p] = $true }

                # Re-enable every package that was enabled in the backup and is currently disabled
                $reenabledCount = 0
                foreach ($pkg in @($bk.enabledPackages)) {
                    if ($currDisabled.ContainsKey($pkg)) {
                        $r = Invoke-AdbShell -Serial $serial -ShellCmd "pm enable $pkg" -TimeoutMs 12000
                        if ($r.ok) {
                            $reenabledCount++
                            [void]$logs.Add(@{ step = "restore"; target = $pkg; status = "ok"; message = (U "Pacote reativado: $pkg") })
                        } else {
                            [void]$logs.Add(@{ step = "restore"; target = $pkg; status = "error"; message = (U "Erro ao reativar ${pkg}: $($r.stderr)") })
                        }
                    }
                }
                if ($reenabledCount -eq 0) {
                    [void]$logs.Add(@{ step = "restore"; status = "ok"; message = (U "Todos os pacotes do backup j\u00e1 estavam ativos.") })
                }

                # Restore global settings
                if ($bk.settings) {
                    $settingNames = @(
                        "window_animation_scale",
                        "transition_animation_scale",
                        "animator_duration_scale",
                        "private_dns_mode",
                        "private_dns_specifier",
                        "activity_manager_constants",
                        "send_action_app_error",
                        "wifi_scan_always_enabled",
                        "ble_scan_always_enabled",
                        "dropbox_max_files"
                    )
                    foreach ($sName in $settingNames) {
                        $val = $bk.settings.$sName
                        if ($null -eq $val -or [string]$val -eq "" -or [string]$val -eq "null") {
                            $r = Invoke-AdbShell -Serial $serial -ShellCmd "settings delete global $sName"
                            [void]$logs.Add(@{ step = "restore"; target = $sName; status = if ($r.ok) { "ok" } else { "skipped" }; message = (U "Configura\u00e7\u00e3o restaurada para padr\u00e3o: $sName") })
                        } else {
                            $r = Invoke-AdbShell -Serial $serial -ShellCmd "settings put global $sName $val"
                            [void]$logs.Add(@{ step = "restore"; target = $sName; status = if ($r.ok) { "ok" } else { "error" }; message = (U "Configura\u00e7\u00e3o restaurada: $sName = $val") })
                        }
                    }
                }

                $snapAfter = Get-DeviceSnapshot $serial
                Send-JsonResponse $ctx @{
                    ok = $true
                    logs = @($logs)
                    snapshot = $snapAfter
                }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/device/reboot") {
                $body = Read-RequestJson $ctx
                $serial = [string]$body.serial
                $r = Invoke-Adb -ArgsList @("-s", $serial, "reboot") -TimeoutMs 10000
                Send-JsonResponse $ctx @{
                    ok = $r.ok
                    message = if ($r.ok) { (U "Comando de reinicializa\u00e7\u00e3o enviado para $serial.") } else { $r.stderr }
                }
                continue
            }

            if ($method -eq "POST" -and $path -eq "/api/shutdown") {
                Send-JsonResponse $ctx @{ ok = $true; message = "Encerrando servidor..." }
                $running = $false
                continue
            }

            Send-JsonResponse $ctx @{ ok = $false; error = "Rota nao encontrada: $method $path" } 404
        } catch {
            $errText = $_.Exception.Message
            try {
                Send-JsonResponse $ctx @{ ok = $false; error = $errText } 500
            } catch {}
        }
    }
} finally {
    if ($listener) {
        try { $listener.Stop() } catch {}
    }
}
