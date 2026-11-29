param([Parameter(Mandatory=$true)][string]$AgentRoot)
$ErrorActionPreference = "Stop"
function Replace-Source([string]$File,[string]$Old,[string]$New,[string]$Label) {
  $path = Join-Path $AgentRoot $File
  $text = [IO.File]::ReadAllText($path)
  if (!$text.Contains($Old)) { throw "Missing source anchor: $Label ($File)" }
  [IO.File]::WriteAllText($path,$text.Replace($Old,$New),[Text.UTF8Encoding]::new($true))
}

# Stamp every freshly discovered row before it is cached or synchronized.
Replace-Source "src/AgentRuntime.cs" @'
            _printers = PrinterDeduplicator.Merge(_lastWindows, network);
            _inventoryCache.Save(_printers);
'@ @'
            var observedAt = DateTimeOffset.UtcNow;
            foreach (var printer in windows) printer.LastObservedAt = observedAt;
            foreach (var printer in network) printer.LastObservedAt = observedAt;
            _printers = PrinterDeduplicator.Merge(_lastWindows, network);
            _inventoryCache.Save(_printers);
'@ "stamp new scan results"

# Apply the remote IP/range values when they are actually present in the response.
Replace-Source "src/AgentRuntime.cs" @'
        if (_settings.SyncIntervalSeconds != snapshot.SyncIntervalSeconds)
        {
            _settings.SyncIntervalSeconds = Math.Clamp(snapshot.SyncIntervalSeconds, 1800, 7200);
            StartTimers();
            changed = true;
        }
'@ @'
        if (_settings.SyncIntervalSeconds != snapshot.SyncIntervalSeconds)
        {
            _settings.SyncIntervalSeconds = Math.Clamp(snapshot.SyncIntervalSeconds, 1800, 7200);
            StartTimers();
            changed = true;
        }

        if (snapshot.NetworkIps is not null)
        {
            var ips = snapshot.NetworkIps.Select(x => x?.Trim() ?? "")
                .Where(TargetPlanner.IsValidIPv4)
                .Distinct(StringComparer.OrdinalIgnoreCase).ToList();
            if (!_settings.NetworkIps.SequenceEqual(ips, StringComparer.OrdinalIgnoreCase))
            {
                _settings.NetworkIps = ips;
                changed = true;
                _rescanRequested = true;
            }
        }
        if (snapshot.NetworkRanges is not null)
        {
            var ranges = snapshot.NetworkRanges.Select(x => x?.Trim() ?? "")
                .Where(x => TargetPlanner.ExpandRange(x).Any())
                .Distinct(StringComparer.OrdinalIgnoreCase).ToList();
            if (!_settings.NetworkRanges.SequenceEqual(ranges, StringComparer.OrdinalIgnoreCase))
            {
                _settings.NetworkRanges = ranges;
                changed = true;
                _rescanRequested = true;
            }
        }
        if (snapshot.NetworkRangeStart is not null && snapshot.NetworkRangeEnd is not null)
        {
            var start = snapshot.NetworkRangeStart.Trim();
            var end = snapshot.NetworkRangeEnd.Trim();
            if ((start.Length == 0 && end.Length == 0) || TargetPlanner.ExpandRange(start + " - " + end).Any())
            {
                if (_settings.NetworkRangeStart != start || _settings.NetworkRangeEnd != end)
                {
                    _settings.NetworkRangeStart = start;
                    _settings.NetworkRangeEnd = end;
                    changed = true;
                    _rescanRequested = true;
                }
            }
        }
'@ "apply remote IP and range settings"

# Never use the old highest-privilege scheduled task that ran a user-writable update.cmd.
Replace-Source "src/Updates/RemoteUpdater.cs" @'
            if (TryRunViaScheduledTask(installerPath)) return true;
            if (!allowUacPrompt) return false;
'@ @'
            if (!allowUacPrompt) return false;
'@ "remove unsafe scheduled task execution"

# Clarify that the interval means a fresh scan plus synchronization.
$ui = Join-Path $AgentRoot "src/UI/MainForm.cs"
if (Test-Path $ui) {
  $text = [IO.File]::ReadAllText($ui)
  $text = $text.Replace("Cada 30 minutos", "Cada 30 minutos (búsqueda + envío)")
  $text = $text.Replace("Cada 1 hora", "Cada 1 hora (búsqueda + envío)")
  $text = $text.Replace("Cada 2 horas", "Cada 2 horas (búsqueda + envío)")
  [IO.File]::WriteAllText($ui,$text,[Text.UTF8Encoding]::new($true))
}
Write-Host "0.5.8 follow-up transformations completed."
