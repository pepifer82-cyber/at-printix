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
$cacheRegressionTests = @'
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
        var actualFileTime = new DateTimeOffset(File.GetLastWriteTimeUtc(CacheFile), TimeSpan.Zero);

        Assert.Equal(actualFileTime, printer.LastObservedAt);
    }

'@
$testInsertAt = $testText.LastIndexOf("}")
if ($testInsertAt -lt 0) { throw "InventoryCacheStoreTests class terminator missing." }
$testText = $testText.Insert($testInsertAt,$lf+$cacheRegressionTests)
[IO.File]::WriteAllText($cacheTests,$testText,[Text.UTF8Encoding]::new($true))

$dedupTests = Join-Path $AgentRoot "tests/AgentCore.Tests/DeduplicatorTests.cs"
$dedupText = [IO.File]::ReadAllText($dedupTests).Replace($crlf,$lf)
$dedupInsert = @'
    [Fact]
    public void Observacion_de_red_mas_reciente_actualiza_el_registro_fusionado()
    {
        var older = Ip("HP LaserJet", "192.168.1.20", "PTM3902190", "LaserJet", "HP");
        older.LastObservedAt = new DateTimeOffset(2026, 11, 29, 17, 0, 0, TimeSpan.Zero);
        Assert.Equal("PTM3902190", SerialValidator.Normalize("PTM3902190"));
        var newer = Ip("HP LaserJet", "192.168.1.20", "PTM3902190", "LaserJet", "HP");
        newer.LastObservedAt = new DateTimeOffset(2026, 11, 29, 18, 0, 0, TimeSpan.Zero);

        var merged = PrinterDeduplicator.Merge(new[] { older }, new[] { newer });

        Assert.Equal(newer.LastObservedAt, Assert.Single(merged).LastObservedAt);
    }

'@
$dedupInsertAt = $dedupText.LastIndexOf("}")
if ($dedupInsertAt -lt 0) { throw "DeduplicatorTests class terminator missing." }
$dedupText = $dedupText.Insert($dedupInsertAt,$lf+$dedupInsert)
[IO.File]::WriteAllText($dedupTests,$dedupText,[Text.UTF8Encoding]::new($true))


# Inno Setup has no {userprofile} constant. Read Windows USERPROFILE instead.
$installerScript = Join-Path $AgentRoot "AandTPrinterAgent.iss"
$installerText = [IO.File]::ReadAllText($installerScript)
$badConstantCount = [regex]::Matches($installerText, '\{userprofile\}', [Text.RegularExpressions.RegexOptions]::IgnoreCase).Count
if ($badConstantCount -ne 2) {
  throw "Expected exactly two unsupported {userprofile} constants in AandTPrinterAgent.iss; found $badConstantCount."
}
$installerText = [regex]::Replace(
  $installerText,
  '\{userprofile\}',
  '{%USERPROFILE}',
  [Text.RegularExpressions.RegexOptions]::IgnoreCase
)
if ($installerText -match '\{userprofile\}') {
  throw "Unsupported {userprofile} constant remains in AandTPrinterAgent.iss."
}
if ([regex]::Matches($installerText, '\{%USERPROFILE\}', [Text.RegularExpressions.RegexOptions]::IgnoreCase).Count -ne 2) {
  throw "Expected two {%USERPROFILE} environment-variable expansions after correction."
}
[IO.File]::WriteAllText($installerScript, $installerText, [Text.UTF8Encoding]::new($true))

# A silent uninstall is not automatically an upgrade. Preserve activation only
# when a future, explicit upgrade caller supplies /PRESERVEAGENTDATA.
$uninstallText = [IO.File]::ReadAllText($installerScript)
$oldPreserveRule = "keepActivation := UninstallSilent() and (not HasCommandLineParam('/FULLCLEAN'));"
$newPreserveRule = "keepActivation := HasCommandLineParam('/PRESERVEAGENTDATA') and (not HasCommandLineParam('/FULLCLEAN'));"
if ($uninstallText.Contains($oldPreserveRule)) {
  $uninstallText = $uninstallText.Replace($oldPreserveRule,$newPreserveRule)
}
if (-not $uninstallText.Contains($newPreserveRule)) {
  throw "Silent-uninstall full-cleanup rule was not corrected."
}
[IO.File]::WriteAllText($installerScript,$uninstallText,[Text.UTF8Encoding]::new($true))
# Refresh the in-memory script so the following UninstallRun insertion does not overwrite cleanup-rule changes.
$installerText = [IO.File]::ReadAllText($installerScript)

Write-Host "Inno Setup profile-path constant fixed and verified: {%USERPROFILE}."


# Stop the tray/background process BEFORE uninstall deletes its executable.
# [UninstallRun] is executed as the first uninstall step (not usPostUninstall).
$uninstallRun = @'
[UninstallRun]
Filename: "{sys}\cmd.exe"; Parameters: "/C taskkill /F /T /IM ATPrinterAgent.exe >NUL 2>&1 & exit /B 0"; Flags: runhidden

'@
if (-not $installerText.Contains("[UninstallRun]")) {
  $insertAt = $installerText.IndexOf("[UninstallDelete]", [StringComparison]::OrdinalIgnoreCase)
  if ($insertAt -lt 0) { throw "Inno Setup [UninstallDelete] section not found." }
  $installerText = $installerText.Insert($insertAt, $uninstallRun + [Environment]::NewLine)
}
$taskkillEntry = 'Filename: "{sys}\cmd.exe"; Parameters: "/C taskkill /F /T /IM ATPrinterAgent.exe >NUL 2>&1 & exit /B 0"; Flags: runhidden'
if (-not $installerText.Contains('Filename: "{sys}\cmd.exe"; Parameters: "/C taskkill /F /T /IM ATPrinterAgent.exe >NUL 2>&1 & exit /B 0"; Flags: runhidden')) {
  throw "Inno Setup uninstall process-stop command was not inserted."
}
[IO.File]::WriteAllText($installerScript, $installerText, [Text.UTF8Encoding]::new($true))

# MSI needs the same protection. WiX Util sends a close message and force-terminates
# only this agent executable after a short timeout, during install/uninstall.
$wxsPath = Join-Path $AgentRoot "InstallerMsi/Package.wxs"
$wxsText = [IO.File]::ReadAllText($wxsPath)
if ($wxsText -notmatch 'xmlns:util="http://wixtoolset.org/schemas/v4/wxs/util"') {
  $wxsText = $wxsText.Replace(
    '<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs">',
    '<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs" xmlns:util="http://wixtoolset.org/schemas/v4/wxs/util">'
  )
}
if ($wxsText -notmatch '<util:CloseApplication\b') {
  $wxsText = $wxsText.Replace(
    '    <MediaTemplate EmbedCab="yes" />',
    '    <MediaTemplate EmbedCab="yes" />' + [Environment]::NewLine +
    '    <util:CloseApplication Id="CloseATPrinterAgent" Target="ATPrinterAgent.exe" Description="A&amp;T Printix Agent" CloseMessage="yes" ElevatedCloseMessage="yes" Timeout="3" TerminateProcess="1" RebootPrompt="no" />'
  )
}
if ($wxsText -notmatch '<util:CloseApplication\b.*Target="ATPrinterAgent\.exe".*TerminateProcess="1".*RebootPrompt="no"') {
  throw "WiX MSI process-close action was not inserted."
}
# WiX schedules CloseApplications before InstallFiles by default, which can be
# after RemoveFiles during uninstall. Override it to run before InstallValidate.
if ($wxsText -notmatch '<InstallExecuteSequence>') {
  $sequence = @'
    <InstallExecuteSequence>
      <Custom Action="Wix4CloseApplications_X86" Before="InstallValidate" Overridable="yes" Condition="VersionNT &gt; 400" />
    </InstallExecuteSequence>
'@
  $wxsText = $wxsText.Replace('  </Package>', $sequence + [Environment]::NewLine + '  </Package>')
}
if ($wxsText -notmatch '<Custom Action="Wix4CloseApplications_X86" Before="InstallValidate" Overridable="yes" Condition="VersionNT &gt; 400"') {
  throw "WiX CloseApplications action is not scheduled before InstallValidate."
}
[IO.File]::WriteAllText($wxsPath,$wxsText,[Text.UTF8Encoding]::new($false))

$wixProject = Join-Path $AgentRoot "InstallerMsi/ATPrintixAgentMsi.wixproj"
$wixProjectText = [IO.File]::ReadAllText($wixProject)
if ($wixProjectText -notmatch 'WixToolset\.Util\.wixext') {
  $packageRef = @'
  <ItemGroup>
    <PackageReference Include="WixToolset.Util.wixext" Version="4.0.5" />
  </ItemGroup>
'@
  $wixProjectText = $wixProjectText.Replace('</Project>', $packageRef + [Environment]::NewLine + '</Project>')
}
[IO.File]::WriteAllText($wixProject,$wixProjectText,[Text.UTF8Encoding]::new($false))

$releaseNotes = Join-Path $AgentRoot "RELEASE_NOTES_0.5.8_RC2.md"
$notes = [IO.File]::ReadAllText($releaseNotes)
if ($notes -notmatch 'desinstalaci[oó]n.*proceso') {
  $notes += [Environment]::NewLine + "- La desinstalación detiene el proceso del agente antes de borrar archivos; EXE e MSI incluyen cierre del proceso en desinstalación." + [Environment]::NewLine
  [IO.File]::WriteAllText($releaseNotes,$notes,[Text.UTF8Encoding]::new($false))
}
Write-Host "Uninstall lifecycle fix applied and verified for Inno Setup EXE and WiX MSI."

Write-Host "0.5.8 RC2 lifecycle and cache regression fixes applied."
