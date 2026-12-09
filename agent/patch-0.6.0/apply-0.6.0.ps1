param([Parameter(Mandatory=$true)][string]$AgentRoot)
$ErrorActionPreference = "Stop"
$utf8 = [Text.UTF8Encoding]::new($false)
$crlf = ([char]13).ToString() + ([char]10).ToString()
$lf = ([char]10).ToString()

function Replace-Once([string]$RelativePath, [string]$Old, [string]$New, [string]$Label) {
    $path = Join-Path $AgentRoot $RelativePath
    if (-not (Test-Path $path)) { throw "Missing source file: $RelativePath" }
    $text = [IO.File]::ReadAllText($path).Replace($crlf, $lf)
    $oldText = $Old.Replace($crlf, $lf)
    $newText = $New.Replace($crlf, $lf)
    $count = ([regex]::Matches($text, [regex]::Escape($oldText))).Count
    if ($count -ne 1) { throw "Source anchor count for '$Label' must be 1, found $count ($RelativePath)" }
    [IO.File]::WriteAllText($path, $text.Replace($oldText, $newText), $utf8)
}

function Replace-Version([string]$RelativePath, [string]$Old, [string]$New) {
    $path = Join-Path $AgentRoot $RelativePath
    if (-not (Test-Path $path)) { throw "Missing version file: $RelativePath" }
    $text = [IO.File]::ReadAllText($path)
    if (-not $text.Contains($Old)) { throw "Version anchor '$Old' missing in $RelativePath" }
    [IO.File]::WriteAllText($path, $text.Replace($Old, $New), $utf8)
}

# 1) Versioned one-time migration: reactivate complete discovery on upgrade,
# while preserving activation, SNMP credentials, IP lists, ranges and interval.
Replace-Once "src/Contracts/AgentContracts.cs" @'
    [JsonPropertyName("remote_command_acks")]
    public List<CommandAck> CommandAcks { get; set; } = new();
'@ @'
    [JsonPropertyName("discovery_profile_version")]
    public int DiscoveryProfileVersion { get; set; } = 0;

    [JsonPropertyName("remote_command_acks")]
    public List<CommandAck> CommandAcks { get; set; } = new();
'@ "persist discovery profile migration version"

Replace-Once "src/Configuration/AgentSettingsStore.cs" @'
        settings.CommandAcks ??= new List<CommandAck>();

        var snmpMode = (settings.SnmpVersion ?? "").Trim().ToLowerInvariant();
'@ @'
        settings.CommandAcks ??= new List<CommandAck>();

        // 0.6.0 migration: older installations may carry a stale remote snapshot
        // with network and USB discovery disabled. Re-enable the complete
        // discovery profile exactly once, without clearing saved IPs or ranges.
        if (settings.DiscoveryProfileVersion < 1)
        {
            settings.UsbControlEnabled = true;
            settings.ScanOnStart = true;
            settings.WindowsScanEnabled = true;
            settings.NetworkScanEnabled = true;
            settings.NetworkScanOnStart = true;
            settings.DiscoveryProfileVersion = 1;
        }

        var snmpMode = (settings.SnmpVersion ?? "").Trim().ToLowerInvariant();
'@ "one-time comprehensive discovery migration"

# The 0.5.8 RC2 lifecycle code already treats USB scan as a local preference
# and receives saved network targets separately. The one-time migration above
# re-enables the network/Windows/USB discovery switches without needing to
# replace or weaken the established remote-command behavior.

# 2) Device identity in the local Windows+SNMP merge: MAC takes precedence.
# Same MAC is stronger than conflicting driver/firmware serial text; distinct
# known MACs always remain separate, even if serial/IP/model are identical.
Replace-Once "src/Discovery/PrinterDeduplicator.cs" @'
    private static bool HasIdentityConflict(DiscoveredPrinter a, DiscoveredPrinter b)
    {
        var serialA = SerialValidator.Normalize(a.Serial);
        var serialB = SerialValidator.Normalize(b.Serial);
        if (serialA is not null && serialB is not null &&
            !string.Equals(serialA, serialB, StringComparison.OrdinalIgnoreCase)) return true;

        var macA = MacAddress.Normalize(a.MacAddress);
        var macB = MacAddress.Normalize(b.MacAddress);
        if (macA is not null && macB is not null &&
            !string.Equals(macA, macB, StringComparison.OrdinalIgnoreCase)) return true;

        var pnpA = NormalizePnpId(a.UsbDeviceInstanceId);
        var pnpB = NormalizePnpId(b.UsbDeviceInstanceId);
        if (pnpA is not null && pnpB is not null &&
            !string.Equals(pnpA, pnpB, StringComparison.OrdinalIgnoreCase)) return true;

        return false;
    }
'@ @'
    private static bool HasIdentityConflict(DiscoveredPrinter a, DiscoveredPrinter b)
    {
        var macA = MacAddress.Normalize(a.MacAddress);
        var macB = MacAddress.Normalize(b.MacAddress);

        // A matching hardware MAC is the strongest network identity. Ignore a
        // contradictory serial reported by a generic Windows queue in that case.
        if (macA is not null && macB is not null)
            return !string.Equals(macA, macB, StringComparison.OrdinalIgnoreCase);

        var serialA = SerialValidator.Normalize(a.Serial);
        var serialB = SerialValidator.Normalize(b.Serial);
        if (serialA is not null && serialB is not null &&
            !string.Equals(serialA, serialB, StringComparison.OrdinalIgnoreCase)) return true;

        var pnpA = NormalizePnpId(a.UsbDeviceInstanceId);
        var pnpB = NormalizePnpId(b.UsbDeviceInstanceId);
        if (pnpA is not null && pnpB is not null &&
            !string.Equals(pnpA, pnpB, StringComparison.OrdinalIgnoreCase)) return true;

        return false;
    }
'@ "MAC-first Windows/network deduplication"

# 3) Regression tests: existing 0.5.9 Pantum tests remain in the test project.
# Add migration tests and MAC-first identity tests without modifying prior tests.
$settingsTests = Join-Path $AgentRoot "tests/AgentCore.Tests/AgentSettingsStoreTests.cs"
if (-not (Test-Path $settingsTests)) { throw "AgentSettingsStoreTests.cs missing." }
$settingsText = [IO.File]::ReadAllText($settingsTests).Replace($crlf, $lf)

# The legacy test checked persistence of a USB opt-out before a discovery-profile
# migration existed. In 0.6.0 the upgrade turns all discovery on once; this test
# now models a deliberate opt-out made after that migration and verifies it sticks.
$usbOptOutMarker = "public void Usb_deshabilitado_permanece_deshabilitado_al_guardar_y_cargar()"
$usbOptOutStart = $settingsText.IndexOf($usbOptOutMarker)
if ($usbOptOutStart -lt 0) { throw "Legacy USB opt-out regression test not found." }
$usbOptOutClose = $settingsText.IndexOf($lf + "    }", $usbOptOutStart)
if ($usbOptOutClose -lt 0) { throw "USB opt-out regression test terminator not found." }
$usbOptOutLineEnd = $settingsText.IndexOf($lf, $usbOptOutClose + 1)
if ($usbOptOutLineEnd -lt 0) { throw "USB opt-out regression test line ending not found." }
$usbOptOutReplacement = @'
public void Usb_deshabilitado_permanece_deshabilitado_al_guardar_y_cargar()
    {
        var file = Path.Combine(_tempDir, "config-usb-optout.json");
        var store = Store(file);
        store.Save(new AgentSettings
        {
            UsbControlEnabled = false,
            DiscoveryProfileVersion = 1
        });

        var loaded = store.Load();
        Assert.False(loaded.UsbControlEnabled);
        Assert.Equal(1, loaded.DiscoveryProfileVersion);
    }
'@
$settingsText = $settingsText.Substring(0, $usbOptOutStart) + $usbOptOutReplacement + $settingsText.Substring($usbOptOutLineEnd)

if (-not $settingsText.Contains("Discovery_profile_migration_reenables_complete_discovery_once"))
{
    $settingsTestsToAdd = @'
    [Fact]
    public void Discovery_profile_migration_reenables_complete_discovery_once()
    {
        var settings = new AgentSettings
        {
            Serial = "AT-PRESERVE-0001",
            NetworkScanEnabled = false,
            NetworkScanOnStart = false,
            WindowsScanEnabled = false,
            UsbControlEnabled = false,
            ScanOnStart = false,
            NetworkIps = new List<string> { "192.168.30.2" },
            NetworkRangeStart = "192.168.30.1",
            NetworkRangeEnd = "192.168.30.254",
            SyncIntervalSeconds = 3600
        };

        AgentSettingsStore.ApplyDefaultsAndMigrations(settings);

        Assert.Equal("AT-PRESERVE-0001", settings.Serial);
        Assert.True(settings.NetworkScanEnabled);
        Assert.True(settings.NetworkScanOnStart);
        Assert.True(settings.WindowsScanEnabled);
        Assert.True(settings.UsbControlEnabled);
        Assert.True(settings.ScanOnStart);
        Assert.Equal(new[] { "192.168.30.2" }, settings.NetworkIps);
        Assert.Equal("192.168.30.1", settings.NetworkRangeStart);
        Assert.Equal("192.168.30.254", settings.NetworkRangeEnd);
        Assert.Equal(3600, settings.SyncIntervalSeconds);
        Assert.Equal(1, settings.DiscoveryProfileVersion);
    }

    [Fact]
    public void Discovery_profile_migration_does_not_override_later_local_opt_out()
    {
        var settings = new AgentSettings
        {
            DiscoveryProfileVersion = 1,
            NetworkScanEnabled = false,
            NetworkScanOnStart = false,
            WindowsScanEnabled = true,
            UsbControlEnabled = false,
            ScanOnStart = true
        };

        AgentSettingsStore.ApplyDefaultsAndMigrations(settings);

        Assert.False(settings.NetworkScanEnabled);
        Assert.False(settings.NetworkScanOnStart);
        Assert.False(settings.UsbControlEnabled);
    }

'@
    $insertAt = $settingsText.LastIndexOf("}")
    if ($insertAt -lt 0) { throw "AgentSettingsStoreTests class terminator missing." }
    $settingsText = $settingsText.Insert($insertAt, $lf + $settingsTestsToAdd)
    [IO.File]::WriteAllText($settingsTests, $settingsText, $utf8)
}

$dedupTests = Join-Path $AgentRoot "tests/AgentCore.Tests/DeduplicatorTests.cs"
if (-not (Test-Path $dedupTests)) { throw "DeduplicatorTests.cs missing." }
$dedupText = [IO.File]::ReadAllText($dedupTests).Replace($crlf, $lf)
if (-not $dedupText.Contains("Misma_mac_con_serial_inconsistente_se_fusiona_por_identidad_fisica"))
{
    $dedupTestsToAdd = @'
    [Fact]
    public void Misma_mac_con_serial_inconsistente_se_fusiona_por_identidad_fisica()
    {
        var first = Ip("Pantum BM5100FDW", "192.168.30.2", "CR1HV00055", "BM5100FDW", "Pantum");
        first.MacAddress = "DB:8A:D1:8C:0D:67";
        var second = Ip("Pantum BM5100FDW Series PCL6", "192.168.30.2", "WRONG-SERIAL-999", "BM5100FDW", "Pantum");
        second.MacAddress = "DB8AD18C0D67";

        var merged = PrinterDeduplicator.Merge(Array.Empty<DiscoveredPrinter>(), new[] { first, second });

        Assert.Single(merged);
        Assert.Equal("DB:8A:D1:8C:0D:67", MacAddress.Normalize(merged[0].MacAddress));
    }

    [Fact]
    public void Misma_ip_y_serial_con_macs_distintas_son_dos_equipos()
    {
        var first = Ip("Pantum BM5100FDW", "192.168.30.2", "CR1HV00055", "BM5100FDW", "Pantum");
        first.MacAddress = "00:11:22:33:44:55";
        var second = Ip("Pantum BM5100FDW", "192.168.30.2", "CR1HV00055", "BM5100FDW", "Pantum");
        second.MacAddress = "00:11:22:33:44:66";

        var merged = PrinterDeduplicator.Merge(Array.Empty<DiscoveredPrinter>(), new[] { first, second });

        Assert.Equal(2, merged.Count);
    }

'@
    $insertAt = $dedupText.LastIndexOf("}")
    if ($insertAt -lt 0) { throw "DeduplicatorTests class terminator missing." }
    $dedupText = $dedupText.Insert($insertAt, $lf + $dedupTestsToAdd)
    [IO.File]::WriteAllText($dedupTests, $dedupText, $utf8)
}

# 4) Version all binaries and installer metadata. Keep the native x86/x64 EXE
# installer and the x86 MSI compatible with the existing deployment workflow.
Replace-Version "src/ATPrinterAgent.csproj" "0.5.9" "0.6.0"
Replace-Version "AandTPrinterAgent.iss" "0.5.9" "0.6.0"
Replace-Version "InstallerMsi/ATPrintixAgentMsi.wixproj" "0.5.9" "0.6.0"
Replace-Version "InstallerMsi/Package.wxs" "0.5.9.0" "0.6.0.0"
Replace-Version "build.bat" "Instalar_ATPrinterAgent_v0.5.9.exe" "Instalar_ATPrinterAgent_v0.6.0.exe"
Replace-Version "verify-build.ps1" "0.5.9" "0.6.0"
Replace-Version "README.txt" "A&T PRINTIX AGENT 0.5.9" "A&T PRINTIX AGENT 0.6.0"
Replace-Version "README.txt" "Instalar_ATPrinterAgent_v0.5.9.exe" "Instalar_ATPrinterAgent_v0.6.0.exe"

$releaseNotes = @'
# A&T Printix Agent 0.6.0 — Comprehensive Discovery

- Upgrade migration re-enables SNMP, network discovery, Windows queues, USB discovery and first-run scanning once, while preserving activation, SNMP credentials, saved IPs/ranges and the 30/60/120-minute schedule.
- Local subnet discovery is used automatically when network scanning is enabled; configured single IPs and ranges are kept and scanned as well.
- Old remote snapshots cannot silently turn a local discovery option off. Explicit scan commands and the local checkboxes remain available.
- Pantum BM5100FDW compatibility from 0.5.9 is retained: HTTP GET / preflight before SNMP, a bounded SNMP retry, vendor text identification, the Pantum Global Counter OID and the scalar .0 fallback.
- The discovered MAC for an IP is mapped through the matching interface index; ambiguous interface-table MACs are not guessed.
- Local Windows/network deduplication now treats a matching MAC as the strongest network identity and keeps different MACs separate even when serial, IP or model strings coincide.
- The existing SNMP, IPP, PJL/9100, HTTP/HTTPS and Windows/USB discovery paths are retained.
- Added regression tests for one-time full-discovery migration and MAC-first device identity.

Physical validation on the Pantum BM5100FDW at 192.168.30.2 is still required before calling this build production-verified. The server must also receive a fresh reading from the installed agent to confirm real-world operation.
'@
[IO.File]::WriteAllText((Join-Path $AgentRoot "RELEASE_NOTES_0.6.0.md"), $releaseNotes, $utf8)

# Final patch-time assertions fail CI before compilation if a required change is absent.
$contracts = [IO.File]::ReadAllText((Join-Path $AgentRoot "src/Contracts/AgentContracts.cs"))
$runtime = [IO.File]::ReadAllText((Join-Path $AgentRoot "src/AgentRuntime.cs"))
$settingsStore = [IO.File]::ReadAllText((Join-Path $AgentRoot "src/Configuration/AgentSettingsStore.cs"))
$dedup = [IO.File]::ReadAllText((Join-Path $AgentRoot "src/Discovery/PrinterDeduplicator.cs"))
foreach ($required in @("DiscoveryProfileVersion", "1.3.6.1.4.1.40093.10.3.1.1")) {
    if (-not ($contracts + $runtime + $settingsStore + [IO.File]::ReadAllText((Join-Path $AgentRoot "src/Snmp/PrinterOidRegistry.cs"))).Contains($required)) {
        throw "0.6.0 verification failed: missing $required"
    }
}
if (-not $dedup.Contains("var macA = MacAddress.Normalize(a.MacAddress);")) { throw "MAC-first deduplication check missing." }
if (-not (Test-Path (Join-Path $AgentRoot "tests/AgentCore.Tests/PantumWakeupRegressionTests.cs"))) { throw "Pantum regression tests missing." }
Write-Host "A&T Printix Agent 0.6.0 comprehensive discovery patch applied and verified."
