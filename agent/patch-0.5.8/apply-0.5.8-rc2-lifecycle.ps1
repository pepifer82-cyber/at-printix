param([Parameter(Mandatory=$true)][string]$AgentRoot)
$ErrorActionPreference = "Stop"
$crlf = ([char]13).ToString() + ([char]10).ToString()
$lf = ([char]10).ToString()

function Replace-InFile([string]$RelativePath,[string]$Old,[string]$New,[string]$Label) {
  $path = Join-Path $AgentRoot $RelativePath
  $text = [IO.File]::ReadAllText($path).Replace($crlf,$lf)
  $oldText = $Old.Replace($crlf,$lf)
  $newText = $New.Replace($crlf,$lf)
  if (!$text.Contains($oldText)) { throw "Missing source anchor: $Label ($RelativePath)" }
  [IO.File]::WriteAllText($path,$text.Replace($oldText,$newText),[Text.UTF8Encoding]::new($true))
}

Replace-InFile "src/Discovery/PrinterDeduplicator.cs" @'
        target.IdentitySource = FirstText(source.IdentitySource, target.IdentitySource);
        target.SnmpSystemName = FirstText(source.SnmpSystemName, target.SnmpSystemName);
'@ @'
        target.IdentitySource = FirstText(source.IdentitySource, target.IdentitySource);
        target.LastObservedAt = source.LastObservedAt ?? target.LastObservedAt;
        target.SnmpSystemName = FirstText(source.SnmpSystemName, target.SnmpSystemName);
'@ "preserve newest observation through deduplication"

Replace-InFile "src/AgentRuntime.cs" @'
    public void Stop()
    {
        _shutdown.Cancel();
        _syncTimer?.Stop();
        _remoteTimer?.Stop();
    }

    public void RestartTimers()
    {
        _syncTimer?.Stop();
        StartTimers();
    }

    private void StartTimers()
    {
        _syncTimer?.Dispose();
        _syncTimer = new System.Windows.Forms.Timer { Interval = Math.Clamp(_settings.SyncIntervalSeconds, 1800, 7200) * 1000 };
        // This interval performs a fresh discovery and then uploads the snapshot.
        _syncTimer.Tick += async (_, _) =>
        {
            if (!string.IsNullOrWhiteSpace(_settings.Serial))
                await ScanAsync().ConfigureAwait(false);
        };
        _syncTimer.Start();

        _remoteTimer = new System.Windows.Forms.Timer { Interval = 30_000 };
        _remoteTimer.Tick += async (_, _) => await PollRemoteAsync().ConfigureAwait(false);
        _remoteTimer.Start();
    }
'@ @'
    public void Stop()
    {
        _shutdown.Cancel();
        _syncTimer?.Stop();
        _syncTimer?.Dispose();
        _syncTimer = null;
        _remoteTimer?.Stop();
        _remoteTimer?.Dispose();
        _remoteTimer = null;
    }

    public void RestartTimers()
    {
        StartTimers();
    }

    private void StartTimers()
    {
        _syncTimer?.Stop();
        _syncTimer?.Dispose();
        _remoteTimer?.Stop();
        _remoteTimer?.Dispose();

        _syncTimer = new System.Windows.Forms.Timer { Interval = Math.Clamp(_settings.SyncIntervalSeconds, 1800, 7200) * 1000 };
        // This interval performs a fresh discovery and then uploads the snapshot.
        _syncTimer.Tick += async (_, _) =>
        {
            if (!string.IsNullOrWhiteSpace(_settings.Serial))
                await ScanAsync().ConfigureAwait(false);
        };
        _syncTimer.Start();

        _remoteTimer = new System.Windows.Forms.Timer { Interval = 30_000 };
        _remoteTimer.Tick += async (_, _) => await PollRemoteAsync().ConfigureAwait(false);
        _remoteTimer.Start();
    }
'@ "dispose timers without multiplying remote polls"

$cacheTests = Join-Path $AgentRoot "tests/AgentCore.Tests/InventoryCacheStoreTests.cs"
$testText = [IO.File]::ReadAllText($cacheTests).Replace($crlf,$lf)
$insertBefore = @'
    [Fact]
    public void Missing_cache_is_not_reported_as_usable()
'@
$test = @'
    [Fact]
    public void Empty_inventory_is_not_reported_as_usable()
    {
        var store = new InventoryCacheStore(CacheFile);
        store.Save(Array.Empty<DiscoveredPrinter>());

        Assert.False(store.HasCache);

        var reloaded = new InventoryCacheStore(CacheFile);
        Assert.Empty(reloaded.Load());
        Assert.False(reloaded.HasCache);
    }

    [Fact]
    public void Legacy_cache_entries_receive_file_observation_time()
    {
        var source = new InventoryCacheStore(CacheFile);
        source.Save(new[]
        {
            new DiscoveredPrinter { Key = "k", DisplayName = "Printer", LastObservedAt = null }
        });
        var expected = new DateTimeOffset(2026, 11, 29, 18, 0, 0, TimeSpan.Zero);
        File.SetLastWriteTimeUtc(CacheFile, expected.UtcDateTime);

        var reloaded = new InventoryCacheStore(CacheFile);
        var printer = Assert.Single(reloaded.Load());

        Assert.Equal(expected, printer.LastObservedAt);
    }

'@
if (!$testText.Contains($insertBefore)) { throw "InventoryCacheStoreTests insertion point missing." }
$testText = $testText.Replace($insertBefore,$test+$insertBefore)
[IO.File]::WriteAllText($cacheTests,$testText,[Text.UTF8Encoding]::new($true))

$dedupTests = Join-Path $AgentRoot "tests/AgentCore.Tests/DeduplicatorTests.cs"
$dedupText = [IO.File]::ReadAllText($dedupTests).Replace($crlf,$lf)
$dedupInsert = @'
    [Fact]
    public void Observacion_de_red_mas_reciente_actualiza_el_registro_fusionado()
    {
        var older = Ip("HP LaserJet", "192.168.1.20", "SN123", "LaserJet", "HP");
        older.LastObservedAt = new DateTimeOffset(2026, 11, 29, 17, 0, 0, TimeSpan.Zero);
        var newer = Ip("HP LaserJet", "192.168.1.20", "SN123", "LaserJet", "HP");
        newer.LastObservedAt = new DateTimeOffset(2026, 11, 29, 18, 0, 0, TimeSpan.Zero);

        var merged = PrinterDeduplicator.Merge(new[] { older }, new[] { newer });

        Assert.Equal(newer.LastObservedAt, Assert.Single(merged).LastObservedAt);
    }

'@
$dedupAnchor = @'
    [Fact]
    public void Misma_serial_usb_y_ip_se_fusionan()
'@
if (!$dedupText.Contains($dedupAnchor)) { throw "DeduplicatorTests insertion point missing." }
$dedupText = $dedupText.Replace($dedupAnchor,$dedupInsert+$dedupAnchor)
[IO.File]::WriteAllText($dedupTests,$dedupText,[Text.UTF8Encoding]::new($true))

Write-Host "0.5.8 RC2 lifecycle and cache regression fixes applied."
