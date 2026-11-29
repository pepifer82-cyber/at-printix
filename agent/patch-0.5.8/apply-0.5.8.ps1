param([Parameter(Mandatory=$true)][string]$AgentRoot)
$ErrorActionPreference = "Stop"
function Edit-File([string]$RelativePath,[scriptblock]$Transform) {
  $path = Join-Path $AgentRoot $RelativePath
  if (!(Test-Path $path)) { throw "Missing source file: $RelativePath" }
  $text = [IO.File]::ReadAllText($path)
  $updated = & $Transform $text
  if ($updated -eq $text) { throw "Expected source anchor not found in $RelativePath" }
  [IO.File]::WriteAllText($path,$updated,[Text.UTF8Encoding]::new($true))
}
function Replace-Once([string]$Text,[string]$Old,[string]$New,[string]$Label) {
  $crlf = ([char]13).ToString() + ([char]10).ToString()
  $lf = ([char]10).ToString()
  $Text = $Text.Replace($crlf,$lf)
  $Old = $Old.Replace($crlf,$lf)
  $New = $New.Replace($crlf,$lf)
  if (!$Text.Contains($Old)) { throw "Source anchor missing: $Label" }
  return $Text.Replace($Old,$New)
}

Edit-File "src/AgentRuntime.cs" {
  param($t)
  $old = @'
        _syncTimer = new System.Windows.Forms.Timer { Interval = Math.Clamp(_settings.SyncIntervalSeconds, 1800, 7200) * 1000 };
        _syncTimer.Tick += async (_, _) => await RunSyncCycleAsync().ConfigureAwait(false);
        _syncTimer.Start();
'@
  $new = @'
        _syncTimer?.Dispose();
        _syncTimer = new System.Windows.Forms.Timer { Interval = Math.Clamp(_settings.SyncIntervalSeconds, 1800, 7200) * 1000 };
        // This interval performs a fresh discovery and then uploads the snapshot.
        _syncTimer.Tick += async (_, _) =>
        {
            if (!string.IsNullOrWhiteSpace(_settings.Serial))
                await ScanAsync().ConfigureAwait(false);
        };
        _syncTimer.Start();
'@
  Replace-Once $t $old $new "periodic discovery timer"
}

Edit-File "src/Contracts/DiscoveredPrinter.cs" {
  param($t)
  Replace-Once $t '    public string? IdentitySource { get; set; }' ('    public string? IdentitySource { get; set; }' + [Environment]::NewLine + '    public DateTimeOffset? LastObservedAt { get; set; }') "LastObservedAt property"
}
Edit-File "src/Configuration/InventoryCacheStore.cs" {
  param($t)
  $old = @'
            if (loaded is null) return new List<DiscoveredPrinter>();
            _hasUsableCache = true;
            return loaded;
'@
  $new = @'
            if (loaded is null) return new List<DiscoveredPrinter>();
            var cacheTimestamp = new DateTimeOffset(File.GetLastWriteTimeUtc(_cacheFile), TimeSpan.Zero);
            foreach (var printer in loaded)
                printer.LastObservedAt ??= cacheTimestamp;
            _hasUsableCache = loaded.Count > 0;
            return loaded;
'@
  $t = Replace-Once $t $old $new "cache timestamp migration"
  Replace-Once $t '_hasUsableCache = true;' '_hasUsableCache = printers.Count > 0;' "empty cache validity"
}
Edit-File "src/Contracts/PrinterSnapshotMapper.cs" {
  param($t)
  Replace-Once $t 'ObservedAt = (observedAt ?? DateTimeOffset.UtcNow).ToString("O"),' 'ObservedAt = (observedAt ?? printer.LastObservedAt ?? DateTimeOffset.UtcNow).ToString("O"),' "preserve observation timestamp"
}

Edit-File "src/Discovery/NetworkDiscovery.cs" {
  param($t)
  $old = @'
        if (printer is null) return null;

        await ApplyReadFallbacksAsync
'@
  $new = @'
        if (printer is null) return null;
        if (string.IsNullOrWhiteSpace(printer.Manufacturer))
        {
            printer.Manufacturer = VendorDisplayName(vendor);
            if (printer.Manufacturer is not null && string.IsNullOrWhiteSpace(printer.IdentitySource))
                printer.IdentitySource = "snmp:sysObjectID";
        }

        await ApplyReadFallbacksAsync
'@
  $t = Replace-Once $t $old $new "sysObjectID manufacturer assignment"
  $anchor = '    internal static bool HasHttpPrinterEvidence(HttpPrinterProbe.Result? result) =>'
  $method = @'
    private static string? VendorDisplayName(PrinterVendor vendor) => vendor switch
    {
        PrinterVendor.Hp => "HP",
        PrinterVendor.Ricoh => "Ricoh",
        PrinterVendor.Pantum => "Pantum",
        PrinterVendor.Samsung => "Samsung",
        PrinterVendor.Brother => "Brother",
        PrinterVendor.Canon => "Canon",
        PrinterVendor.Kyocera => "Kyocera",
        PrinterVendor.Xerox => "Xerox",
        PrinterVendor.Lexmark => "Lexmark",
        PrinterVendor.Epson => "Epson",
        PrinterVendor.Oki => "OKI",
        PrinterVendor.KonicaMinolta => "Konica Minolta",
        _ => null
    };

'@
  Replace-Once $t $anchor ($method + $anchor) "vendor display-name helper"
}

Edit-File "src/Contracts/AgentContracts.cs" {
  param($t)
  $old = @'
    public List<string> NetworkIps { get; set; } = new();

    [JsonPropertyName("network_range_start")]
    public string NetworkRangeStart { get; set; } = "";

    [JsonPropertyName("network_range_end")]
    public string NetworkRangeEnd { get; set; } = "";

    [JsonPropertyName("network_ranges")]
    public List<string> NetworkRanges { get; set; } = new();
'@
  $new = @'
    public List<string>? NetworkIps { get; set; }

    [JsonPropertyName("network_range_start")]
    public string? NetworkRangeStart { get; set; }

    [JsonPropertyName("network_range_end")]
    public string? NetworkRangeEnd { get; set; }

    [JsonPropertyName("network_ranges")]
    public List<string>? NetworkRanges { get; set; }
'@
  Replace-Once $t $old $new "nullable remote network settings"
}

Edit-File "src/Updates/RemoteUpdater.cs" {
  param($t)
  $old = '            if (item.TryGetProperty("draft", out var draft) && draft.ValueKind == JsonValueKind.True) continue;'
  $new = $old + [Environment]::NewLine + '            if (item.TryGetProperty("prerelease", out var prerelease) && prerelease.ValueKind == JsonValueKind.True) continue;'
  $t = Replace-Once $t $old $new "skip prereleases"
  $old = @'
        var expected = await ReadExpectedSha256Async(release.SumsUrl, release.InstallerName, ct).ConfigureAwait(false);
        var installerPath = Path.Combine(CacheDir, release.InstallerName);

        await DownloadToFileAsync(release.InstallerUrl, installerPath, ct).ConfigureAwait(false);
        if (expected is not null)
        {
'@
  $new = @'
        var expected = await ReadExpectedSha256Async(release.SumsUrl, release.InstallerName, ct).ConfigureAwait(false);
        if (expected is null || !System.Text.RegularExpressions.Regex.IsMatch(expected, "^[0-9a-fA-F]{64}$"))
            return null;
        var installerPath = Path.Combine(CacheDir, release.InstallerName);

        await DownloadToFileAsync(release.InstallerUrl, installerPath, ct).ConfigureAwait(false);
        {
'@
  Replace-Once $t $old $new "fail-closed SHA-256"
}

$files = @("src/ATPrinterAgent.csproj","AandTPrinterAgent.iss","InstallerMsi/Package.wxs",
           "InstallerMsi/ATPrintixAgentMsi.wixproj","verify-build.ps1","build.bat",
           "COMPILAR_EXE_Y_MSI.bat","README.txt","GUIA_COMPILACION_AUTOMATICA.txt")
foreach ($file in $files) {
  $path = Join-Path $AgentRoot $file
  $text = [IO.File]::ReadAllText($path)
  $updated = $text.Replace("0.5.7","0.5.8")
  if ($updated -ne $text) { [IO.File]::WriteAllText($path,$updated,[Text.UTF8Encoding]::new($true)) }
}

$iss = Join-Path $AgentRoot "AandTPrinterAgent.iss"
$issText = [IO.File]::ReadAllText($iss)
$issText = [regex]::Replace($issText,'(?m)^Filename: "\{sys\}\\cmd\.exe"; Parameters: "/C schtasks /Create.*\r?\n','')
$oldTaskStep = '  if (CurStep = ssInstall) and FullCleanRequested then' + [Environment]::NewLine + '    WipeAgentArtifacts(False);'
$newTaskStep = '  if CurStep = ssInstall then' + [Environment]::NewLine + '  begin' + [Environment]::NewLine + '    DeleteUpdateTask();' + [Environment]::NewLine + '    if FullCleanRequested then' + [Environment]::NewLine + '      WipeAgentArtifacts(False);' + [Environment]::NewLine + '  end;'
if ($issText.Contains($oldTaskStep)) { $issText = $issText.Replace($oldTaskStep,$newTaskStep) }
[IO.File]::WriteAllText($iss,$issText,[Text.UTF8Encoding]::new($true))

$notes = @'
# A&T Printix Agent 0.5.8 — Reliability RC1

- El intervalo 30/60/120 minutos ejecuta un nuevo barrido y luego sincroniza.
- La caché conserva la fecha real de observación; los reenvíos no aparentan ser lecturas nuevas.
- La caché vacía no se considera inventario válido.
- Se completa el fabricante con el sysObjectID SNMP cuando el texto de modelo no basta.
- La configuración remota puede omitir IPs/rangos sin borrar la configuración local.
- El actualizador ignora prereleases y exige SHA-256 válido.
- El instalador elimina la tarea privilegiada heredada y deja de crearla.

Pendiente: compilación automatizada y validación física en impresoras reales. Esta versión es RC1, no estable.
'@
[IO.File]::WriteAllText((Join-Path $AgentRoot "RELEASE_NOTES_0.5.8_RC1.md"),$notes,[Text.UTF8Encoding]::new($false))
Write-Host "0.5.8 source transformations completed."
