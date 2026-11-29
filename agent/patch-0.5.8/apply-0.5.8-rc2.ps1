param([Parameter(Mandatory=$true)][string]$AgentRoot)
$ErrorActionPreference = "Stop"
$crlf = ([char]13).ToString() + ([char]10).ToString()
$lf = ([char]10).ToString()

# Preserve the distinction between an omitted remote field (null) and an
# explicitly supplied empty list (clear the remote-managed targets).
$contractsPath = Join-Path $AgentRoot "src/Contracts/AgentContracts.cs"
$contracts = [IO.File]::ReadAllText($contractsPath).Replace($crlf,$lf)
$startToken = "public sealed class RemoteConfigState"
$endToken = "/// <summary>Body posted to printer-agent-sync on every cycle.</summary>"
$start = $contracts.IndexOf($startToken,[StringComparison]::Ordinal)
$end = $contracts.IndexOf($endToken,$start,[StringComparison]::Ordinal)
if ($start -lt 0 -or $end -lt 0) { throw "RemoteConfigState block boundaries not found." }
$before = $contracts.Substring(0,$start)
$section = $contracts.Substring($start,$end-$start)
$after = $contracts.Substring($end)
$propertyChanges = [ordered]@{
  'public List<string> NetworkIps { get; set; } = new();' = 'public List<string>? NetworkIps { get; set; }'
  'public string NetworkRangeStart { get; set; } = "";' = 'public string? NetworkRangeStart { get; set; }'
  'public string NetworkRangeEnd { get; set; } = "";' = 'public string? NetworkRangeEnd { get; set; }'
  'public List<string> NetworkRanges { get; set; } = new();' = 'public List<string>? NetworkRanges { get; set; }'
}
foreach ($oldProperty in $propertyChanges.Keys) {
  $newProperty = $propertyChanges[$oldProperty]
  if ($section.Contains($oldProperty)) {
    $section = $section.Replace($oldProperty,$newProperty)
  }
  elseif ($section.Contains($newProperty)) {
    # Already transformed by the earlier compatibility patch.
    continue
  }
  else {
    throw "RemoteConfigState property anchor missing: $oldProperty"
  }
}
[IO.File]::WriteAllText($contractsPath,$before+$section+$after,[Text.UTF8Encoding]::new($true))

# The release pipeline publishes SHA256_INSTALLERS.txt (in addition to the
# build-time SHA256SUMS.txt). Accept either trusted manifest filename so the
# fail-closed updater can verify the exact asset that is actually published.
$updaterPath = Join-Path $AgentRoot "src/Updates/RemoteUpdater.cs"
$updaterText = [IO.File]::ReadAllText($updaterPath).Replace($crlf,$lf)
$oldManifestCheck = 'else if (name.Equals("SHA256SUMS.txt", StringComparison.OrdinalIgnoreCase))'
$newManifestCheck = 'else if (name.Equals("SHA256SUMS.txt", StringComparison.OrdinalIgnoreCase) || name.Equals("SHA256_INSTALLERS.txt", StringComparison.OrdinalIgnoreCase))'
if ($updaterText.Contains($oldManifestCheck)) {
  $updaterText = $updaterText.Replace($oldManifestCheck,$newManifestCheck)
}
elseif (!$updaterText.Contains($newManifestCheck)) {
  throw "Updater SHA-256 manifest asset selection anchor missing."
}
[IO.File]::WriteAllText($updaterPath,$updaterText,[Text.UTF8Encoding]::new($true))

# Add regression tests for omitted-vs-empty remote configuration and true
# observation timestamps. These tests are deliberately independent of network hardware.
$testsDir = Join-Path $AgentRoot "tests/AgentCore.Tests"
if (!(Test-Path $testsDir)) { throw "AgentCore.Tests folder not found." }
$testPath = Join-Path $testsDir "ReliabilityRegressionTests.cs"
$testContent = @'
using System.Text.Json;
using AandT.Agent.Contracts;
using Xunit;

public sealed class ReliabilityRegressionTests
{
    [Fact]
    public void Remote_config_omitted_targets_remain_null_and_do_not_mean_clear()
    {
        var config = JsonSerializer.Deserialize<RemoteConfigState>("{}");

        Assert.NotNull(config);
        Assert.Null(config!.NetworkIps);
        Assert.Null(config.NetworkRangeStart);
        Assert.Null(config.NetworkRangeEnd);
        Assert.Null(config.NetworkRanges);
    }

    [Fact]
    public void Remote_config_explicit_empty_targets_remain_empty_and_can_clear()
    {
        var config = JsonSerializer.Deserialize<RemoteConfigState>(
            """{"network_ips":[],"network_range_start":"","network_range_end":"","network_ranges":[]}""");

        Assert.NotNull(config);
        Assert.NotNull(config!.NetworkIps);
        Assert.Empty(config.NetworkIps);
        Assert.Equal("", config.NetworkRangeStart);
        Assert.Equal("", config.NetworkRangeEnd);
        Assert.NotNull(config.NetworkRanges);
        Assert.Empty(config.NetworkRanges);
    }

    [Fact]
    public void Local_agent_settings_keep_non_null_target_collections()
    {
        var settings = new AgentSettings();

        Assert.NotNull(settings.NetworkIps);
        Assert.NotNull(settings.NetworkRanges);
    }

    [Fact]
    public void Snapshot_mapper_preserves_original_observation_time()
    {
        var observed = new DateTimeOffset(2026, 11, 29, 18, 0, 0, TimeSpan.Zero);
        var printer = new DiscoveredPrinter
        {
            Key = "serial:test",
            DisplayName = "Test printer",
            LastObservedAt = observed
        };

        var snapshot = PrinterSnapshotMapper.ToSnapshot(printer);

        Assert.Equal(observed.ToString("O"), snapshot.ObservedAt);
    }
}
'@
[IO.File]::WriteAllText($testPath,$testContent,[Text.UTF8Encoding]::new($true))

# Make sure the release candidate documents this additional safety fix.
$notes = @'
# A&T Printix Agent 0.5.8 — Reliability RC2

- El intervalo 30/60/120 minutos ejecuta un nuevo barrido y luego sincroniza.
- La caché conserva la fecha real de observación; los reenvíos no aparentan ser lecturas nuevas.
- La caché vacía no se considera inventario válido.
- Se completa el fabricante con el sysObjectID SNMP cuando el texto de modelo no basta.
- La configuración remota distingue los campos omitidos de las listas vacías: omitir IPs/rangos ya no borra la configuración local; una lista vacía explícita sí permite limpiarla.
- El actualizador ignora prereleases, exige SHA-256 válido y ya no ejecuta scripts mediante una tarea privilegiada heredada.
- Se agregan pruebas de regresión para configuración remota, configuración local y fecha real de observación.

Pendiente: validación física en impresoras reales. Esta versión es RC2, no estable.
'@
[IO.File]::WriteAllText((Join-Path $AgentRoot "RELEASE_NOTES_0.5.8_RC2.md"),$notes,[Text.UTF8Encoding]::new($false))
Write-Host "0.5.8 RC2 optional remote configuration and regression tests applied."
