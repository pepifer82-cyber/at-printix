param([Parameter(Mandatory=$true)][string]$AgentRoot)
$ErrorActionPreference = "Stop"
function Replace-Source([string]$File,[string]$Old,[string]$New,[string]$Label) {
  $path = Join-Path $AgentRoot $File
  $text = [IO.File]::ReadAllText($path)
  $crlf = ([char]13).ToString() + ([char]10).ToString()
  $lf = ([char]10).ToString()
  $text = $text.Replace($crlf,$lf)
  $Old = $Old.Replace($crlf,$lf)
  $New = $New.Replace($crlf,$lf)
  if (!$text.Contains($Old)) { throw "Missing source anchor: $Label ($File)" }
  [IO.File]::WriteAllText($path,$text.Replace($Old,$New),[Text.UTF8Encoding]::new($true))
}
Replace-Source "src/Updates/RemoteUpdater.cs" @'
    internal static bool IsElevated()
'@ @'
    internal static void CleanupLegacyUpdateTask()
    {
        try
        {
            using var process = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo
            {
                FileName = "schtasks.exe",
                Arguments = "/Delete /TN ATPrinterAgentUpdate /F",
                UseShellExecute = false,
                CreateNoWindow = true,
                WindowStyle = System.Diagnostics.ProcessWindowStyle.Hidden
            });
            process?.WaitForExit(3000);
        }
        catch { }
    }

    internal static bool IsElevated()
'@ "legacy task cleanup method"
Replace-Source "src/AgentRuntime.cs" @'
        _settings = settings;
'@ @'
        _settings = settings;
        RemoteUpdater.CleanupLegacyUpdateTask();
'@ "legacy task cleanup on startup"
Write-Host "Legacy privileged update task cleanup enabled."
