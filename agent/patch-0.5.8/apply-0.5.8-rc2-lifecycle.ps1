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
Filename: "{sys}\taskkill.exe"; Parameters: "/F /T /IM ATPrinterAgent.exe"; RunOnceId: "StopATPrinterAgent"; Flags: runhidden

'@
if (-not $installerText.Contains("[UninstallRun]")) {
  $insertAt = $installerText.IndexOf("[UninstallDelete]", [StringComparison]::OrdinalIgnoreCase)
  if ($insertAt -lt 0) { throw "Inno Setup [UninstallDelete] section not found." }
  $installerText = $installerText.Insert($insertAt, $uninstallRun + [Environment]::NewLine)
}
$taskkillEntry = 'Filename: "{sys}\taskkill.exe"; Parameters: "/F /T /IM ATPrinterAgent.exe"; RunOnceId: "StopATPrinterAgent"; Flags: runhidden'
if (-not $installerText.Contains($taskkillEntry)) {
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
# after RemoveFiles during uninstall. Reschedule it after InstallInitialize.
if ($wxsText -notmatch '<InstallExecuteSequence>') {
  $sequence = @'
    <InstallExecuteSequence>
      <Custom Action="Wix4CloseApplications_X86" After="InstallInitialize" />
    </InstallExecuteSequence>
'@
  $wxsText = $wxsText.Replace('  </Package>', $sequence + [Environment]::NewLine + '  </Package>')
}
if ($wxsText -notmatch '<Custom Action="Wix4CloseApplications_X86" After="InstallInitialize"') {
  throw "WiX CloseApplications action is not scheduled after InstallInitialize."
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


# USB control must be a real local opt-out. The remote configuration snapshot
# may update network/windows scan settings, but must not silently re-enable USB
# after the user unticks the checkbox. Explicit set_usb_control commands remain supported.
Replace-InFile "src/AgentRuntime.cs" @'
        if (_settings.UsbControlEnabled != snapshot.UsbControlEnabled) { _settings.UsbControlEnabled = snapshot.UsbControlEnabled; changed = true; }
'@ @'
        // UsbControlEnabled is controlled by the local checkbox. Do not overwrite
        // the user's explicit USB opt-out with a stale cloud snapshot.
'@ "keep local USB checkbox authoritative over remote snapshots"

# DOT4 is a common USB printer port name in Windows. Classify it as USB so
# includeUsb=false excludes those queues as well as USB001/USB002.
Replace-InFile "src/Discovery/WindowsDiscovery.cs" @'
                    if (transport == "usb" && !includeUsb) continue;
                    if (transport != "usb" && !includeWindowsQueues) continue;
'@ @'
                    if (!ShouldIncludeTransport(transport, includeUsb, includeWindowsQueues)) continue;
'@ "apply USB and Windows queue discovery switches"

Replace-InFile "src/Discovery/WindowsDiscovery.cs" @'
    internal static string Classify(string? port, bool isLocal, bool isNetwork)
    {
        if (port is not null && port.StartsWith("USB", StringComparison.OrdinalIgnoreCase)) return "usb";
        if (port is not null && (port.Contains("WSD", StringComparison.OrdinalIgnoreCase) ||
                                 port.StartsWith("IP_", StringComparison.OrdinalIgnoreCase))) return "ip";
        if (isNetwork) return "ip";
        if (isLocal) return "windows";
        return "unknown";
    }
'@ @'
    internal static string Classify(string? port, bool isLocal, bool isNetwork)
    {
        if (IsUsbPort(port)) return "usb";
        if (port is not null && (port.Contains("WSD", StringComparison.OrdinalIgnoreCase) ||
                                 port.StartsWith("IP_", StringComparison.OrdinalIgnoreCase))) return "ip";
        if (isNetwork) return "ip";
        if (isLocal) return "windows";
        return "unknown";
    }

    internal static bool IsUsbPort(string? port)
    {
        var value = (port ?? "").Trim();
        return value.StartsWith("USB", StringComparison.OrdinalIgnoreCase) ||
               value.StartsWith("DOT4", StringComparison.OrdinalIgnoreCase);
    }

    internal static bool ShouldIncludeTransport(string? transport, bool includeUsb, bool includeWindowsQueues)
    {
        return string.Equals(transport, "usb", StringComparison.OrdinalIgnoreCase)
            ? includeUsb
            : includeWindowsQueues;
    }
'@ "recognize DOT4 USB ports and enforce USB opt-out"

Replace-InFile "src/UI/MainForm.cs" @'
        _chkUsbControl = new CheckBox { Text = "Control USB: incluir USB y evitar duplicados con red", AutoSize = true, Location = new Point(310, y + 90) };
'@ @'
        _chkUsbControl = new CheckBox { Text = "Buscar impresoras conectadas por USB (USB001 / DOT4)", AutoSize = true, Location = new Point(310, y + 90) };
'@ "make USB checkbox behavior explicit"

# Reduce regular screen text while preserving the large A&T title and control readability.
Replace-InFile "src/UI/ModernTheme.cs" @'
        form.Font = new Font("Segoe UI", 9.25F);
'@ @'
        form.Font = new Font("Segoe UI", 8.5F);
'@ "reduce base UI font"

Replace-InFile "src/UI/ModernTheme.cs" @'
            button.Font = new Font("Segoe UI Semibold", 8.5F, FontStyle.Bold);
'@ @'
            button.Font = new Font("Segoe UI Semibold", 8F, FontStyle.Bold);
'@ "reduce button text"

Replace-InFile "src/UI/ModernTheme.cs" @'
            textBox.Font = new Font("Segoe UI", 9F);
'@ @'
            textBox.Font = new Font("Segoe UI", 8.5F);
'@ "reduce input text"

Replace-InFile "src/UI/ModernTheme.cs" @'
            combo.Font = new Font("Segoe UI", 9F);
'@ @'
            combo.Font = new Font("Segoe UI", 8.5F);
'@ "reduce combo text"

Replace-InFile "src/UI/ModernTheme.cs" @'
            list.BorderStyle = BorderStyle.FixedSingle;
'@ @'
            list.BorderStyle = BorderStyle.FixedSingle;
            list.Font = new Font("Segoe UI", 8.5F);
'@ "reduce list text"

Replace-InFile "src/UI/ModernTheme.cs" @'
            group.Font = new Font("Segoe UI Semibold", 9F, FontStyle.Bold);
'@ @'
            group.Font = new Font("Segoe UI Semibold", 8.5F, FontStyle.Bold);
'@ "reduce group headings"

Replace-InFile "src/UI/ModernTheme.cs" @'
        else if (control is CheckBox check)
        {
            check.BackColor = Color.Transparent;
            check.ForeColor = Text;
        }
'@ @'
        else if (control is CheckBox check)
        {
            check.BackColor = Color.Transparent;
            check.ForeColor = Text;
            check.Font = new Font("Segoe UI", 8.25F, check.Font.Style);
        }
'@ "reduce checkbox text"

Replace-InFile "src/UI/ModernTheme.cs" @'
        else if (control is Label label)
        {
            label.ForeColor = Equals(label.Tag, "at-hero") ? HeroText :
                Equals(label.Tag, "at-subtitle") ? Muted :
                Equals(label.Tag, "at-version") ? Accent : Muted;
        }
'@ @'
        else if (control is Label label)
        {
            if (Equals(label.Tag, "at-subtitle"))
                label.Font = new Font("Segoe UI", 8F, FontStyle.Bold);
            else if (Equals(label.Tag, "at-version"))
                label.Font = new Font("Segoe UI Semibold", 7.75F, FontStyle.Bold);
            else if (!Equals(label.Tag, "at-hero"))
                label.Font = new Font(label.Font.FontFamily, 8.25F, label.Font.Style);

            label.ForeColor = Equals(label.Tag, "at-hero") ? HeroText :
                Equals(label.Tag, "at-subtitle") ? Muted :
                Equals(label.Tag, "at-version") ? Accent : Muted;
        }
'@ "reduce regular label text"

# Add regression coverage for DOT4 ports, USB exclusion, and saved local opt-out.
$discoveryTests = Join-Path $AgentRoot "tests/AgentCore.Tests/DiscoveryTests.cs"
$discoveryText = [IO.File]::ReadAllText($discoveryTests).Replace($crlf,$lf)
if (-not $discoveryText.Contains('[InlineData("DOT4_001", true, false, "usb")]')) {
  $discoveryText = $discoveryText.Replace(
    '[InlineData("USB001", true, false, "usb")]',
    '[InlineData("USB001", true, false, "usb")]' + $lf +
    '    [InlineData("DOT4_001", true, false, "usb")]' + $lf +
    '    [InlineData("DOT4_002", true, false, "usb")]'
  )
}
$filterTest = @'
    [Theory]
    [InlineData("usb", false, true, false)]
    [InlineData("USB", false, false, false)]
    [InlineData("ip", false, true, true)]
    [InlineData("windows", false, true, true)]
    public void Usb_off_excludes_usb_but_keeps_non_usb_windows_queues(string transport, bool includeUsb, bool includeWindows, bool expected)
        => Assert.Equal(expected, WindowsDiscovery.ShouldIncludeTransport(transport, includeUsb, includeWindows));

'@
if (-not $discoveryText.Contains("Usb_off_excludes_usb_but_keeps_non_usb_windows_queues")) {
  $insertAt = $discoveryText.LastIndexOf("}")
  if ($insertAt -lt 0) { throw "DiscoveryTests class terminator missing." }
  $discoveryText = $discoveryText.Insert($insertAt,$lf+$filterTest)
}
[IO.File]::WriteAllText($discoveryTests,$discoveryText,[Text.UTF8Encoding]::new($true))

$settingsTests = Join-Path $AgentRoot "tests/AgentCore.Tests/AgentSettingsStoreTests.cs"
$settingsText = [IO.File]::ReadAllText($settingsTests).Replace($crlf,$lf)
$usbSettingsTest = @'
    [Fact]
    public void Usb_deshabilitado_permanece_deshabilitado_al_guardar_y_cargar()
    {
        var file = Path.Combine(_tempDir, "config-usb.json");
        var store = Store(file);
        var settings = new AgentSettings { UsbControlEnabled = false };

        store.Save(settings);

        Assert.False(store.Load().UsbControlEnabled);
    }

'@
if (-not $settingsText.Contains("Usb_deshabilitado_permanece_deshabilitado_al_guardar_y_cargar")) {
  $insertAt = $settingsText.LastIndexOf("}")
  if ($insertAt -lt 0) { throw "AgentSettingsStoreTests class terminator missing." }
  $settingsText = $settingsText.Insert($insertAt,$lf+$usbSettingsTest)
}
[IO.File]::WriteAllText($settingsTests,$settingsText,[Text.UTF8Encoding]::new($true))

$releaseNotes = Join-Path $AgentRoot "RELEASE_NOTES_0.5.8_RC2.md"
$notes = [IO.File]::ReadAllText($releaseNotes)
$notes += [Environment]::NewLine +
  "- USB desactivado desde la casilla local: no se vuelve a habilitar por una instantánea remota antigua; se excluyen también los puertos Windows DOT4." + [Environment]::NewLine +
  "- Tipografía general de la interfaz reducida para una configuración más compacta." + [Environment]::NewLine
[IO.File]::WriteAllText($releaseNotes,$notes,[Text.UTF8Encoding]::new($false))
Write-Host "USB opt-out, DOT4 detection, compact typography and regression tests applied."



# Put every discovery/configuration checkbox in one aligned vertical column.
Replace-InFile "src/UI/MainForm.cs" @'
        _chkSnmp = new CheckBox { Text = "Consultar SNMP para IP: nombre, serial, contador y tóner", AutoSize = true, Location = new Point(24, y) };
        _chkStartup = new CheckBox { Text = "Iniciar automáticamente con Windows", AutoSize = true, Location = new Point(24, y + 30) };
        _chkScan = new CheckBox { Text = "Buscar automáticamente si aún no hay inventario guardado", AutoSize = true, Location = new Point(24, y + 60) };
        _chkWindowsScan = new CheckBox { Text = "Buscar también impresoras instaladas en esta PC", AutoSize = true, Location = new Point(310, y) };
        _chkNetworkScan = new CheckBox { Text = "Buscar impresoras directamente en la red", AutoSize = true, Location = new Point(310, y + 30) };
        _chkNetworkOnStart = new CheckBox { Text = "Forzar una búsqueda completa única en el próximo inicio de Windows", AutoSize = true, Location = new Point(310, y + 60) };
        _chkUsbControl = new CheckBox { Text = "Buscar impresoras conectadas por USB (USB001 / DOT4)", AutoSize = true, Location = new Point(310, y + 90) };
        panel.Controls.Add(_chkSnmp);
        panel.Controls.Add(_chkStartup);
        panel.Controls.Add(_chkScan);
        panel.Controls.Add(_chkWindowsScan);
        panel.Controls.Add(_chkNetworkScan);
        panel.Controls.Add(_chkNetworkOnStart);
        panel.Controls.Add(_chkUsbControl);
        y += 135;
'@ @'
        _chkSnmp = new CheckBox { Text = "Consultar SNMP para IP: nombre, serial, contador y tóner", AutoSize = true, Location = new Point(24, y) };
        _chkStartup = new CheckBox { Text = "Iniciar automáticamente con Windows", AutoSize = true, Location = new Point(24, y + 30) };
        _chkScan = new CheckBox { Text = "Buscar automáticamente si aún no hay inventario guardado", AutoSize = true, Location = new Point(24, y + 60) };
        _chkWindowsScan = new CheckBox { Text = "Buscar también impresoras instaladas en esta PC", AutoSize = true, Location = new Point(24, y + 90) };
        _chkNetworkScan = new CheckBox { Text = "Buscar impresoras directamente en la red", AutoSize = true, Location = new Point(24, y + 120) };
        _chkNetworkOnStart = new CheckBox { Text = "Forzar una búsqueda completa única en el próximo inicio de Windows", AutoSize = true, Location = new Point(24, y + 150) };
        _chkUsbControl = new CheckBox { Text = "Buscar impresoras conectadas por USB (USB001 / DOT4)", AutoSize = true, Location = new Point(24, y + 180) };
        panel.Controls.Add(_chkSnmp);
        panel.Controls.Add(_chkStartup);
        panel.Controls.Add(_chkScan);
        panel.Controls.Add(_chkWindowsScan);
        panel.Controls.Add(_chkNetworkScan);
        panel.Controls.Add(_chkNetworkOnStart);
        panel.Controls.Add(_chkUsbControl);
        y += 225;
'@ "stack all seven configuration checkboxes in one vertical column"

Write-Host "0.5.8 RC2 lifecycle and cache regression fixes applied."
