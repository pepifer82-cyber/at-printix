param([Parameter(Mandatory=$true)][string]$AgentRoot)
$ErrorActionPreference = "Stop"

# AgentSettings remains a concrete local configuration object; only RemoteConfigState is nullable.
$contracts = Join-Path $AgentRoot "src/Contracts/AgentContracts.cs"
$t = [IO.File]::ReadAllText($contracts)
$old = @'
    public List<string>? NetworkIps { get; set; }

    [JsonPropertyName("network_range_start")]
    public string? NetworkRangeStart { get; set; }

    [JsonPropertyName("network_range_end")]
    public string? NetworkRangeEnd { get; set; }

    [JsonPropertyName("network_ranges")]
    public List<string>? NetworkRanges { get; set; }
'@
$new = @'
    public List<string> NetworkIps { get; set; } = new();

    [JsonPropertyName("network_range_start")]
    public string NetworkRangeStart { get; set; } = "";

    [JsonPropertyName("network_range_end")]
    public string NetworkRangeEnd { get; set; } = "";

    [JsonPropertyName("network_ranges")]
    public List<string> NetworkRanges { get; set; } = new();
'@
$crlf = ([char]13).ToString() + ([char]10).ToString()
$lf = ([char]10).ToString()
$t = $t.Replace($crlf,$lf)
$old = $old.Replace($crlf,$lf)
$new = $new.Replace($crlf,$lf)
$idx = $t.IndexOf($old,[StringComparison]::Ordinal)
if ($idx -lt 0) { throw "Could not restore non-nullable AgentSettings network fields." }
$t = $t.Substring(0,$idx) + $new + $t.Substring($idx + $old.Length)
[IO.File]::WriteAllText($contracts,$t,[Text.UTF8Encoding]::new($true))

# The network-only scan has no local variable named 'windows'; it only stamps its network results.
$runtime = Join-Path $AgentRoot "src/AgentRuntime.cs"
$t = [IO.File]::ReadAllText($runtime).Replace($crlf,$lf)
$methodStart = $t.IndexOf("public async Task<bool> ScanNetworkOnlyAsync()",[StringComparison]::Ordinal)
if ($methodStart -lt 0) { throw "ScanNetworkOnlyAsync method not found." }
$nextMethod = $t.IndexOf("/// <summary>",$methodStart + 10,[StringComparison]::Ordinal)
if ($nextMethod -lt 0) { $nextMethod = $t.Length }
$before = $t.Substring(0,$methodStart)
$section = $t.Substring($methodStart,$nextMethod-$methodStart)
$after = $t.Substring($nextMethod)
$bad = '            foreach (var printer in windows) printer.LastObservedAt = observedAt;' + $lf
if (!$section.Contains($bad)) { throw "Expected incorrect windows timestamp line was not found in network-only scan." }
$section = $section.Replace($bad,"")
[IO.File]::WriteAllText($runtime,$before+$section+$after,[Text.UTF8Encoding]::new($true))
Write-Host "0.5.8 compile fixes applied."
