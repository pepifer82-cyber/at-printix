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
    if (-not $text.Contains($oldText)) { throw "Source anchor missing: $Label ($RelativePath)" }
    [IO.File]::WriteAllText($path, $text.Replace($oldText, $newText), $utf8)
}

function Replace-All([string]$RelativePath, [string]$Old, [string]$New) {
    $path = Join-Path $AgentRoot $RelativePath
    if (-not (Test-Path $path)) { throw "Missing versioned file: $RelativePath" }
    $text = [IO.File]::ReadAllText($path)
    if (-not $text.Contains($Old)) { throw "Version anchor missing in $RelativePath : $Old" }
    [IO.File]::WriteAllText($path, $text.Replace($Old, $New), $utf8)
}

# HTTP GET / preflight: must happen before the first SNMP datagram.
$httpWarmup = @'
    /// <summary>
    /// Sends a credential-free GET / before SNMP. Some Pantum BM5100-series
    /// firmware delays SNMP until its web interface has received an HTTP request.
    /// It follows no redirects, reads no body, and never treats HTTP as a counter.
    /// </summary>
    internal static async Task<string?> WarmUpAsync(
        string host, IReadOnlySet<int> openPorts, int timeoutMs, CancellationToken ct,
        HttpMessageHandler? testHandler = null)
    {
        if (openPorts is null || openPorts.Count == 0 ||
            (!openPorts.Contains(80) && !openPorts.Contains(443)))
            return null;

        var handler = testHandler ?? new HttpClientHandler
        {
            AllowAutoRedirect = false,
            UseCookies = false,
            UseDefaultCredentials = false
        };
        using var client = new HttpClient(handler, disposeHandler: testHandler is null)
        {
            Timeout = Timeout.InfiniteTimeSpan
        };
        var budgetMs = Math.Clamp(timeoutMs + 200, 500, 1200);

        foreach (var (port, scheme) in new[] { (80, "http"), (443, "https") }
                     .Where(endpoint => openPorts.Contains(endpoint.Item1)))
        {
            ct.ThrowIfCancellationRequested();
            using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
            budget.CancelAfter(budgetMs);
            try
            {
                var uri = new Uri($"{scheme}://{FormatHost(host)}:{port}/");
                using var request = new HttpRequestMessage(HttpMethod.Get, uri);
                request.Headers.UserAgent.ParseAdd("AandT-Printix-Agent/0.5.9 (+read-only-printer-preflight)");
                request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("text/html"));
                using var response = await client.SendAsync(
                    request, HttpCompletionOption.ResponseHeadersRead, budget.Token).ConfigureAwait(false);
                if (response.IsSuccessStatusCode)
                    return $"{scheme}:{port}/ (HTTP {(int)response.StatusCode})";
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
            catch (OperationCanceledException) { }
            catch { /* HTTP/TLS preflight must never block another discovery method. */ }
        }
        return null;
    }

'@
Replace-Once "src/Discovery/HttpPrinterProbe.cs" @'
    private const int MaxResponseBytes = 512 * 1024;

    public static async Task<Result?> QueryAsync(
'@ (@'
    private const int MaxResponseBytes = 512 * 1024;

'@ + $httpWarmup + @'
    public static async Task<Result?> QueryAsync(
'@) "insert Pantum HTTP preflight"

# Reorder discovery: probe ports, wake the web interface, then send SNMP.
$oldProbe = @'
        // SNMP identity and the raw/IPP port check run together: a printer that
        // blocks SNMP but answers on 9100/631 must still be discovered.
        var objectTask = probeClient.GetSystemObjectIdAsync(ct);
        var portsTask = TcpPortProbe.ProbeAsync(ip, ScanTimeoutMs, ct, 9100, 631, 515, 80, 443);
        await Task.WhenAll(objectTask, portsTask).ConfigureAwait(false);

        var sysObject = await objectTask.ConfigureAwait(false);
        var ports = await portsTask.ConfigureAwait(false);
        var detection = VendorDetector.Detect(sysObject);
        var vendor = detection?.Vendor ?? PrinterVendor.Unknown;
        // 9100/631 can be actively queried below. Port 515 is only an LPD
        // service signal and is not enough to assert a printer or read its data.
        var probeablePrintPortOpen = ports.Contains(9100) || ports.Contains(631);

        var sysName = await probeClient.GetAsync(StandardOids.SysName, ct).ConfigureAwait(false);
        var sysDescr = await probeClient.GetAsync(StandardOids.SysDescription, ct).ConfigureAwait(false);
'@
$newProbe = @'
        // Probe print and web ports first. Some Pantum BM5100-series firmware
        // does not answer SNMP until its embedded web interface receives GET /.
        var ports = await TcpPortProbe.ProbeAsync(
            ip, ScanTimeoutMs, ct, 9100, 631, 515, 80, 443).ConfigureAwait(false);
        var probeablePrintPortOpen = ports.Contains(9100) || ports.Contains(631);
        string? httpWarmupSource = null;
        if (probeablePrintPortOpen && (ports.Contains(80) || ports.Contains(443)))
            httpWarmupSource = await HttpPrinterProbe.WarmUpAsync(
                ip, ports, ScanTimeoutMs, ct).ConfigureAwait(false);

        // The first SNMP packet is sent only after the optional HTTP preflight.
        // Keep SNMP requests sequential on the same client/socket.
        var sysObject = await probeClient.GetSystemObjectIdAsync(ct).ConfigureAwait(false);
        var sysName = await probeClient.GetAsync(StandardOids.SysName, ct).ConfigureAwait(false);
        var sysDescr = await probeClient.GetAsync(StandardOids.SysDescription, ct).ConfigureAwait(false);

        // Retry once: some firmware starts its SNMP agent shortly after GET /.
        if (httpWarmupSource is not null && string.IsNullOrWhiteSpace(sysObject) &&
            sysName is not { Success: true } && sysDescr is not { Success: true })
        {
            await Task.Delay(250, ct).ConfigureAwait(false);
            sysObject = await probeClient.GetSystemObjectIdAsync(ct).ConfigureAwait(false);
            sysName = await probeClient.GetAsync(StandardOids.SysName, ct).ConfigureAwait(false);
            sysDescr = await probeClient.GetAsync(StandardOids.SysDescription, ct).ConfigureAwait(false);
        }

        var detection = VendorDetector.Detect(sysObject);
        var vendor = detection?.Vendor ?? VendorDetector.DetectFromText(
            string.Join(" ", new[] { sysName?.Text, sysDescr?.Text }
                .Where(value => !string.IsNullOrWhiteSpace(value))));
'@
Replace-Once "src/Discovery/NetworkDiscovery.cs" $oldProbe $newProbe "HTTP preflight before SNMP"

Replace-Once "src/Discovery/NetworkDiscovery.cs" @'
            if (printer.Manufacturer is not null && string.IsNullOrWhiteSpace(printer.IdentitySource))
                printer.IdentitySource = "snmp:sysObjectID";
'@ @'
            if (printer.Manufacturer is not null && string.IsNullOrWhiteSpace(printer.IdentitySource))
                printer.IdentitySource = detection is not null ? "snmp:sysObjectID" : "snmp:sysName/sysDescr";
'@ "accurate manufacturer source"

Replace-Once "src/Discovery/NetworkDiscovery.cs" @'
        await ApplyReadFallbacksAsync(printer, ip, ports, vendor, fullSettings.TimeoutMs, ct, initialHttp, initialIpp).ConfigureAwait(false);
'@ @'
        await ApplyReadFallbacksAsync(printer, ip, ports, vendor, fullSettings.TimeoutMs, ct, initialHttp, initialIpp).ConfigureAwait(false);
        if (printer.TotalPages is null && httpWarmupSource is not null)
            printer.SnmpError = AppendNote(printer.SnmpError,
                $"preconsulta HTTP completada ({httpWarmupSource}); el dispositivo no devolvio un contador total por SNMP/PJL/IPP/HTTP");
'@ "preflight diagnostic"

$counterSourceOld = @'
        foreach (var candidate in Candidates(
                     PrinterOidRegistry.CounterObjects(vendor),
                     PrinterOidRegistry.GlobalCounterObjects))
        {
            var result = await ReadNumericCandidateAsync(client, candidate, ct).ConfigureAwait(false);
            if (TryReadNonNegativeNumber(result) is { } value)
                return (value, "snmp:" + candidate.Oid);
        }
'@
$counterSourceNew = @'
        foreach (var candidate in Candidates(
                     PrinterOidRegistry.CounterObjects(vendor),
                     PrinterOidRegistry.GlobalCounterObjects))
        {
            var result = await ReadNumericCandidateAsync(client, candidate, ct).ConfigureAwait(false);
            if (TryReadNonNegativeNumber(result) is { } value)
                return (value, "snmp:" + (result?.Oid ?? candidate.Oid));
        }
'@
Replace-Once "src/Discovery/NetworkDiscovery.cs" $counterSourceOld $counterSourceNew "actual total counter OID"

Replace-Once "src/Discovery/NetworkDiscovery.cs" @'
            printer.ColorCounterSource = "snmp:" + candidate.Oid;
'@ @'
            printer.ColorCounterSource = "snmp:" + (value?.Oid ?? candidate.Oid);
'@ "actual color counter OID"

Replace-Once "src/Discovery/NetworkDiscovery.cs" @'
            printer.ScanCounterSource = "snmp:" + candidate.Oid;
'@ @'
            printer.ScanCounterSource = "snmp:" + (value?.Oid ?? candidate.Oid);
'@ "actual scan counter OID"

$scalarHelper = @'
    internal static IReadOnlyList<string> ScalarObjectIdCandidates(string oid)
    {
        if (string.IsNullOrWhiteSpace(oid)) return Array.Empty<string>();
        return oid.EndsWith(".0", StringComparison.Ordinal)
            ? new[] { oid }
            : new[] { oid, oid + ".0" };
    }

'@
Replace-Once "src/Discovery/NetworkDiscovery.cs" @'
    private static async Task<SnmpResult?> ReadNumericCandidateAsync(SnmpClient client, VendorOid candidate, CancellationToken ct)
'@ ($scalarHelper + @'
    private static async Task<SnmpResult?> ReadNumericCandidateAsync(SnmpClient client, VendorOid candidate, CancellationToken ct)
'@) "scalar OID helper"

Replace-Once "src/Discovery/NetworkDiscovery.cs" @'
            var direct = await client.GetAsync(candidate.Oid, ct).ConfigureAwait(false);
            return TryReadNonNegativeNumber(direct) is not null ? direct : null;
'@ @'
            // The vendor MIB may document the scalar column without its .0
            // instance. Try both, keeping the exact successful OID in the source.
            var candidates = candidate.Oid.StartsWith("1.3.6.1.4.1.40093.", StringComparison.Ordinal)
                ? ScalarObjectIdCandidates(candidate.Oid)
                : new[] { candidate.Oid };
            foreach (var oid in candidates)
            {
                var direct = await client.GetAsync(oid, ct).ConfigureAwait(false);
                if (TryReadNonNegativeNumber(direct) is not null) return direct;
            }
            return null;
'@ "scalar OID .0 fallback"

$vendorText = @'
    /// <summary>Best-effort vendor recognition from explicit sysName/sysDescr text.</summary>
    public static PrinterVendor DetectFromText(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return PrinterVendor.Unknown;
        if (text.Contains("Pantum", StringComparison.OrdinalIgnoreCase)) return PrinterVendor.Pantum;
        if (text.Contains("Ricoh", StringComparison.OrdinalIgnoreCase)) return PrinterVendor.Ricoh;
        if (text.Contains("Hewlett", StringComparison.OrdinalIgnoreCase) ||
            System.Text.RegularExpressions.Regex.IsMatch(text, @"\bHP\b", System.Text.RegularExpressions.RegexOptions.IgnoreCase))
            return PrinterVendor.Hp;
        if (text.Contains("Samsung", StringComparison.OrdinalIgnoreCase)) return PrinterVendor.Samsung;
        if (text.Contains("Brother", StringComparison.OrdinalIgnoreCase)) return PrinterVendor.Brother;
        if (text.Contains("Canon", StringComparison.OrdinalIgnoreCase)) return PrinterVendor.Canon;
        if (text.Contains("Kyocera", StringComparison.OrdinalIgnoreCase)) return PrinterVendor.Kyocera;
        if (text.Contains("Xerox", StringComparison.OrdinalIgnoreCase)) return PrinterVendor.Xerox;
        if (text.Contains("Lexmark", StringComparison.OrdinalIgnoreCase)) return PrinterVendor.Lexmark;
        if (text.Contains("Epson", StringComparison.OrdinalIgnoreCase)) return PrinterVendor.Epson;
        if (text.Contains("OKI", StringComparison.OrdinalIgnoreCase)) return PrinterVendor.Oki;
        if (text.Contains("Konica Minolta", StringComparison.OrdinalIgnoreCase)) return PrinterVendor.KonicaMinolta;
        return PrinterVendor.Unknown;
    }

'@
Replace-Once "src/Snmp/VendorDetector.cs" @'
    /// <summary>Enterprise number of the OID's root branch, when it is under 1.3.6.1.4.1.</summary>
'@ ($vendorText + @'
    /// <summary>Enterprise number of the OID's root branch, when it is under 1.3.6.1.4.1.</summary>
'@) "vendor text fallback"

# Version all shipped binaries and installer metadata together.
Replace-All "src/ATPrinterAgent.csproj" "0.5.8" "0.5.9"
Replace-All "AandTPrinterAgent.iss" "0.5.8" "0.5.9"
Replace-All "InstallerMsi/ATPrintixAgentMsi.wixproj" "0.5.8" "0.5.9"
Replace-All "InstallerMsi/Package.wxs" "0.5.8.0" "0.5.9.0"
Replace-All "build.bat" "Instalar_ATPrinterAgent_v0.5.8.exe" "Instalar_ATPrinterAgent_v0.5.9.exe"
Replace-All "verify-build.ps1" "0.5.8" "0.5.9"
Replace-All "README.txt" "A&T PRINTIX AGENT 0.5.8" "A&T PRINTIX AGENT 0.5.9"
Replace-All "README.txt" "Instalar_ATPrinterAgent_v0.5.8.exe" "Instalar_ATPrinterAgent_v0.5.9.exe"

$installRunOld = @'
Filename: "{app}\{#MyAppExeName}"; Parameters: "--background"; Flags: nowait runasoriginaluser; Check: ShouldStartAgentAfterInstall();
'@
$installRunNew = @'
Filename: "{app}\{#MyAppExeName}"; Parameters: "--background"; Flags: nowait runasoriginaluser postinstall; Description: "Iniciar A&T Printix Agent en segundo plano al finalizar"; Check: ShouldStartAgentAfterInstall();
'@
Replace-Once "AandTPrinterAgent.iss" $installRunOld $installRunNew "launch only after Finish"

$currentUninstallHelpers = @'
function FindCurrentUninstaller(Root: Integer; var Uninstaller: String; var Found: Boolean): Boolean;
var
  Names: TArrayOfString;
  i: Integer;
  Base, key: String;
begin
  Result := True;
  Found := False;
  Uninstaller := '';
  Base := 'Software\Microsoft\Windows\CurrentVersion\Uninstall';
  if not RegGetSubkeyNames(Root, Base, Names) then Exit;
  for i := 0 to GetArrayLength(Names) - 1 do
    if Pos(CurrentAppIdNeedle, Uppercase(Names[i])) > 0 then
    begin
      Found := True;
      key := Base + '\' + Names[i];
      Result := GetQuietOrNormalUninstall(Root, key, Uninstaller);
      Exit;
    end;
end;

function ExtractUninstallerExe(const CommandLine: String): String;
var
  s: String;
  q: Integer;
begin
  s := Trim(CommandLine);
  Result := '';
  if s = '' then Exit;
  if Copy(s, 1, 1) = '"' then
  begin
    q := Pos('"', Copy(s, 2, Length(s)));
    if q > 0 then Result := Copy(s, 2, q - 1)
    else Result := StripOuterQuotes(s);
  end
  else
  begin
    q := Pos(' ', s);
    if q > 0 then Result := Copy(s, 1, q - 1)
    else Result := s;
  end;
end;

procedure StopRunningAgent();
var
  rcode: Integer;
begin
  Exec(ExpandConstant('{sys}\taskkill.exe'),
       '/F /T /IM ATPrinterAgent.exe', '', SW_HIDE, ewWaitUntilTerminated, rcode);
  Log('Proceso anterior ATPrinterAgent.exe detenido (codigo ' + IntToStr(rcode) + ').');
end;

function UninstallCurrentAgentFromRoot(Root: Integer): Boolean;
var
  commandLine, exePath, params: String;
  rcode: Integer;
  found: Boolean;
begin
  Result := True;
  if not FindCurrentUninstaller(Root, commandLine, found) then
  begin
    Result := False;
    Log('La instalación actual aparece en el registro, pero no informa un desinstalador.');
    Exit;
  end;
  if not found then Exit;

  exePath := ExtractUninstallerExe(commandLine);
  if (exePath = '') or (not FileExists(exePath)) then
  begin
    Result := False;
    Log('No se encuentra el desinstalador anterior: ' + exePath);
    Exit;
  end;

  params := '/VERYSILENT /NORESTART /SUPPRESSMSGBOXES';
  if not FullCleanRequested then
    params := params + ' /PRESERVEAGENTDATA';

  if Exec(exePath, params, '', SW_HIDE, ewWaitUntilTerminated, rcode) and (rcode = 0) then
  begin
    Result := True;
    Log('Instalacion anterior desinstalada correctamente: ' + exePath);
  end
  else
  begin
    Result := False;
    Log('Fallo al desinstalar la version anterior. Codigo: ' + IntToStr(rcode));
  end;
end;

'@
Replace-Once "AandTPrinterAgent.iss" @'
function PrepareToInstall(var NeedsRestart: Boolean): String;
'@ ($currentUninstallHelpers + @'
function PrepareToInstall(var NeedsRestart: Boolean): String;
'@) "clean uninstall helpers"

$prepareOld = @'
begin
  Result := '';

  List := TStringList.Create;
'@
$prepareNew = @'
begin
  Result := '';

  { Detener el proceso anterior y retirar la instalación 0.5.x antes de copiar
    archivos nuevos. Por defecto se conserva serial/configuración; /FULLCLEAN
    elimina también esos datos de forma explícita. }
  StopRunningAgent();
  DeleteUpdateTask();
  if not UninstallCurrentAgentFromRoot(HKEY_LOCAL_MACHINE) then
  begin
    Result := 'No se pudo desinstalar la version actual de A&T Printix Agent. Cerrá el agente e intentá nuevamente.';
    Exit;
  end;
  if not UninstallCurrentAgentFromRoot(HKEY_CURRENT_USER) then
  begin
    Result := 'No se pudo desinstalar la version actual de A&T Printix Agent. Cerrá el agente e intentá nuevamente.';
    Exit;
  end;
  StopRunningAgent();

  List := TStringList.Create;
'@
Replace-Once "AandTPrinterAgent.iss" $prepareOld $prepareNew "run full prior uninstall"

$issPath = Join-Path $AgentRoot "AandTPrinterAgent.iss"
$issText = [IO.File]::ReadAllText($issPath)
foreach ($required in @(
    'postinstall',
    'UninstallCurrentAgentFromRoot',
    'PRESERVEAGENTDATA',
    'StopRunningAgent'
)) {
    if (-not $issText.Contains($required)) { throw "Installer check failed: missing $required" }
}

$tests = @'"
if (-not $c.Contains($marker)) { throw "PowerShell patch insertion point not found." }
$c = $c.Replace($marker, $installChanges + $currentUninstallHelpers + $prepareReplace + $issChecks + $marker)

$tests = @'
using System.Net;
using System.Net.Http;
using AandT.Agent.Discovery;
using AandT.Agent.Snmp;
using Xunit;

public sealed class PantumWakeupRegressionTests
{
    [Theory]
    [InlineData("Pantum BM5100FDW", PrinterVendor.Pantum)]
    [InlineData("RICOH IM C530", PrinterVendor.Ricoh)]
    [InlineData("HP LaserJet Pro", PrinterVendor.Hp)]
    public void Detecta_fabricante_por_texto_si_sysObjectID_no_responde(string text, PrinterVendor expected)
        => Assert.Equal(expected, VendorDetector.DetectFromText(text));

    [Fact]
    public void OID_escalar_agrega_instancia_cero_sin_duplicarla()
    {
        Assert.Equal(new[] { "1.3.6.1.4.1.40093.10.3.1.1", "1.3.6.1.4.1.40093.10.3.1.1.0" },
            NetworkDiscovery.ScalarObjectIdCandidates("1.3.6.1.4.1.40093.10.3.1.1"));
        Assert.Equal(new[] { "1.3.6.1.4.1.40093.10.3.1.1.0" },
            NetworkDiscovery.ScalarObjectIdCandidates("1.3.6.1.4.1.40093.10.3.1.1.0"));
        Assert.Empty(NetworkDiscovery.ScalarObjectIdCandidates(""));
    }

    [Fact]
    public void Perfil_pantum_contiene_el_oid_de_contador_total_BM5100()
    {
        Assert.Contains(PrinterOidRegistry.CounterObjects(PrinterVendor.Pantum),
            item => item.Oid == "1.3.6.1.4.1.40093.10.3.1.1" && item.Purpose == VendorOid.TotalCounter);
    }

    [Fact]
    public async Task Preflight_http_envia_get_raiz_sin_credenciales()
    {
        using var handler = new RecordingHandler(_ => new HttpResponseMessage(HttpStatusCode.OK));
        var result = await HttpPrinterProbe.WarmUpAsync(
            "192.168.30.2", new HashSet<int> { 80 }, 700, CancellationToken.None, handler);
        Assert.Equal("http:80/ (HTTP 200)", result);
        Assert.Single(handler.Requests);
        Assert.Equal(HttpMethod.Get, handler.Requests[0].Method);
        Assert.Equal("/", handler.Requests[0].RequestUri!.AbsolutePath);
        Assert.False(handler.AuthorizationPresent[0]);
    }

    [Fact]
    public async Task Preflight_prueba_https_si_http_no_responde_con_exito()
    {
        using var handler = new RecordingHandler(request =>
            request.RequestUri!.Scheme == "http"
                ? new HttpResponseMessage(HttpStatusCode.NotFound)
                : new HttpResponseMessage(HttpStatusCode.OK));
        var result = await HttpPrinterProbe.WarmUpAsync(
            "192.168.30.2", new HashSet<int> { 80, 443 }, 700, CancellationToken.None, handler);
        Assert.Equal("https:443/ (HTTP 200)", result);
        Assert.Equal(2, handler.Requests.Count);
        Assert.Equal("http", handler.Requests[0].RequestUri!.Scheme);
        Assert.Equal("https", handler.Requests[1].RequestUri!.Scheme);
    }

    [Fact]
    public async Task Preflight_no_consulta_si_no_hay_puerto_web()
    {
        using var handler = new RecordingHandler(_ => new HttpResponseMessage(HttpStatusCode.OK));
        var result = await HttpPrinterProbe.WarmUpAsync(
            "192.168.30.2", new HashSet<int> { 9100 }, 700, CancellationToken.None, handler);
        Assert.Null(result);
        Assert.Empty(handler.Requests);
    }

    private sealed class RecordingHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, HttpResponseMessage> _factory;
        public List<HttpRequestMessage> Requests { get; } = new();
        public List<bool> AuthorizationPresent { get; } = new();

        public RecordingHandler(Func<HttpRequestMessage, HttpResponseMessage> factory) => _factory = factory;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Requests.Add(new HttpRequestMessage(request.Method, request.RequestUri));
            AuthorizationPresent.Add(request.Headers.Authorization is not null);
            return Task.FromResult(_factory(request));
        }
    }
}
'@
$testPath = Join-Path $AgentRoot "tests/AgentCore.Tests/PantumWakeupRegressionTests.cs"
[IO.File]::WriteAllText($testPath, $tests, $utf8)

$notes = @'
# A&T Printix Agent 0.5.9 — Pantum Counter RC1

- Sends a credential-free HTTP GET / before the first SNMP packet when print and web ports are open.
- Retries SNMP identity once after a short delay when the HTTP preflight succeeded but the first SNMP responses did not.
- Identifies the printer vendor from sysName/sysDescr if sysObjectID is unavailable.
- Tries the Pantum lifetime counter OID 1.3.6.1.4.1.40093.10.3.1.1 and its scalar instance .0.
- Records the exact OID that returned each counter.
- Adds regression tests for HTTP preflight, vendor text detection, and scalar OID instances.

SMTP is not a counter-reading protocol. Physical validation on Pantum BM5100FDW is still required before this release can be considered stable.
'@
[IO.File]::WriteAllText((Join-Path $AgentRoot "RELEASE_NOTES_0.5.9_RC1.md"), $notes, $utf8)
Write-Host "A&T Printix Agent 0.5.9 Pantum counter changes applied."
