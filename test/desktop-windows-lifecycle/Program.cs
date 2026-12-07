using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using OpenChatX.Desktop;

// The fixture also acts as the two bundled child processes. It never uses the
// network beyond loopback or accesses the real credential store.
if (args.Length > 0)
{
    if (args[0] == "profiles")
    {
        File.AppendAllText(Environment.GetEnvironmentVariable("OPENCHATX_TEST_PROFILE_COUNT")!, "probe\n");
        var trigger = Environment.GetEnvironmentVariable("OPENCHATX_TEST_HANG_PROFILE");
        if (File.Exists(trigger))
        {
            File.WriteAllText(trigger + ".pid", Environment.ProcessId.ToString());
            Thread.Sleep(Timeout.Infinite);
        }
        var index = Array.IndexOf(args, "--profile-dir");
        if (index >= 0 && File.Exists(Path.Combine(args[index + 1], "openchatx.yaml")))
            Console.WriteLine("openchatx\tfixture");
        return;
    }
    if (args[0] == "init")
    {
        File.WriteAllText(Environment.GetEnvironmentVariable("OPENCHATX_TEST_INIT_MARKER")!,
            Environment.ProcessId.ToString());
        Thread.Sleep(Timeout.Infinite);
        return;
    }
    var isTunnel = args[0] == "run";
    var startupMarker = Environment.GetEnvironmentVariable("OPENCHATX_TEST_STARTUP_MARKER");
    if (!isTunnel && !string.IsNullOrEmpty(startupMarker))
    {
        File.WriteAllText(startupMarker, Environment.ProcessId.ToString());
        Thread.Sleep(Timeout.Infinite);
        return;
    }
    var port = int.Parse(Environment.GetEnvironmentVariable(
        isTunnel ? "OPENCHATX_TEST_TUNNEL_PORT" : "OPENCHATX_TEST_BACKEND_PORT")!);
    var listener = new TcpListener(IPAddress.Loopback, port);
    listener.Start();
    Console.WriteLine($"Fixture {(isTunnel ? "tunnel" : "backend")} listening on {port} pid={Environment.ProcessId}");
    while (true)
    {
        using var client = listener.AcceptTcpClient();
        client.ReceiveTimeout = 1000;
        client.SendTimeout = 1000;
        try
        {
            using var stream = client.GetStream();
            using var reader = new StreamReader(stream, leaveOpen: true);
            while (!string.IsNullOrEmpty(reader.ReadLine())) { }
            File.AppendAllText(Environment.GetEnvironmentVariable(
                isTunnel ? "OPENCHATX_TEST_TUNNEL_COUNT" : "OPENCHATX_TEST_BACKEND_COUNT")!, "request\n");
            var healthyMarker = Environment.GetEnvironmentVariable("OPENCHATX_TEST_HEALTHY_MARKER");
            var status = File.Exists(healthyMarker) ? "ok" : "degraded";
            var body = isTunnel
                ? $"{{\"pid\":{Environment.ProcessId},\"live\":true,\"components\":{{\"control-plane\":{{\"status\":\"{status}\"}}}}}}"
                : $"{{\"pid\":{Environment.ProcessId}}}";
            var responseBody = body;
            var healthFile = Environment.GetEnvironmentVariable("OPENCHATX_TEST_TUNNEL_HEALTH");
            if (isTunnel && File.Exists(healthFile))
            {
                var health = JsonNode.Parse(File.ReadAllText(healthFile!))!.AsObject();
                health["pid"] = Environment.ProcessId;
                responseBody = health.ToJsonString();
            }
            var response = Encoding.UTF8.GetBytes($"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {Encoding.UTF8.GetByteCount(responseBody)}\r\nConnection: close\r\n\r\n{responseBody}");
            stream.Write(response);
        }
        catch (IOException) { }
    }
}

var root = Path.Combine(Path.GetTempPath(), "openchatx-lifecycle-" + Guid.NewGuid().ToString("N"));
var runtime = Path.Combine(root, "runtime");
var appData = Path.Combine(root, "data");
var bin = Path.Combine(runtime, "bin");
Directory.CreateDirectory(bin);
Directory.CreateDirectory(Path.Combine(runtime, "defaults", "toolboxes"));
Directory.CreateDirectory(Path.Combine(runtime, ".openchatx"));
Directory.CreateDirectory(Path.Combine(appData, "config"));
Directory.CreateDirectory(Path.Combine(appData, "tunnel-profiles"));
File.WriteAllText(Path.Combine(runtime, "defaults", "mcp-servers.json"), "{}");
File.WriteAllText(Path.Combine(runtime, "defaults", "subagents.json"), "{}");
File.WriteAllText(Path.Combine(appData, "tunnel-profiles", "openchatx.yaml"), "fixture");
var backendReservation = new TcpListener(IPAddress.Loopback, 0);
var tunnelReservation = new TcpListener(IPAddress.Loopback, 0);
backendReservation.Start();
tunnelReservation.Start();
var backendPort = ((IPEndPoint)backendReservation.LocalEndpoint).Port;
var tunnelPort = ((IPEndPoint)tunnelReservation.LocalEndpoint).Port;
backendReservation.Stop();
tunnelReservation.Stop();
Environment.SetEnvironmentVariable("OPENCHATX_TEST_BACKEND_PORT", backendPort.ToString());
Environment.SetEnvironmentVariable("OPENCHATX_TEST_TUNNEL_PORT", tunnelPort.ToString());
var healthyMarkerPath = Path.Combine(root, "healthy-marker");
Environment.SetEnvironmentVariable("OPENCHATX_TEST_HEALTHY_MARKER", healthyMarkerPath);
var hangProfilePath = Path.Combine(root, "hang-profile");
Environment.SetEnvironmentVariable("OPENCHATX_TEST_HANG_PROFILE", hangProfilePath);
File.WriteAllText(Path.Combine(appData, "config", "openchatx.toml"),
    $"port = {backendPort}\n[tunnel]\nprofile = \"openchatx\"\nhealth_port = {tunnelPort}\n");

foreach (var file in Directory.EnumerateFiles(AppContext.BaseDirectory))
    File.Copy(file, Path.Combine(bin, Path.GetFileName(file)));
var fixture = Path.Combine(bin, "OpenChatX.Windows.LifecycleTests.exe");
File.Copy(fixture, Path.Combine(bin, "node.exe"));
File.Copy(fixture, Path.Combine(bin, "tunnel-client.exe"));

var profileCount = Path.Combine(root, "profile-count.txt");
var backendCount = Path.Combine(root, "backend-count.txt");
var tunnelCount = Path.Combine(root, "tunnel-count.txt");
Environment.SetEnvironmentVariable("OPENCHATX_TEST_PROFILE_COUNT", profileCount);
Environment.SetEnvironmentVariable("OPENCHATX_TEST_BACKEND_COUNT", backendCount);
Environment.SetEnvironmentVariable("OPENCHATX_TEST_TUNNEL_COUNT", tunnelCount);
var healthFilePath = Path.Combine(root, "fixture-health.json");
Environment.SetEnvironmentVariable("OPENCHATX_TEST_TUNNEL_HEALTH", healthFilePath);
var clock = TimeSpan.Zero;
RuntimeSupervisor CreateSupervisor() => new(runtime, appData, _ => "fixture-only",
    (_, _) => throw new InvalidOperationException("The test must not write credentials."),
    new TunnelRecoveryPolicy(() => clock));
var supervisor = CreateSupervisor();
using var http = new HttpClient { Timeout = TimeSpan.FromMilliseconds(500) };
async Task<int?> ReadPid(int port)
{
    try
    {
        using var response = await http.GetAsync($"http://127.0.0.1:{port}/healthz");
        using var json = JsonDocument.Parse(await response.Content.ReadAsStringAsync());
        return json.RootElement.GetProperty("pid").GetInt32();
    }
    catch (HttpRequestException) { return null; }
    catch (TaskCanceledException) { return null; }
}
async Task<int> WaitForPid(int port)
{
    for (var i = 0; i < 80; i++)
    {
        var pid = await ReadPid(port);
        if (pid.HasValue) return pid.Value;
        await Task.Delay(100);
    }
    throw new Exception($"Fixture on port {port} did not start.");
}
static void Check(bool condition, string message)
{
    if (!condition) throw new Exception(message);
}
try
{
    await supervisor.StartAsync();
    var backend = await WaitForPid(backendPort);
    var tunnel = await WaitForPid(tunnelPort);
    var snapshot = await supervisor.SnapshotAsync();
    Check(snapshot.Backend && snapshot.TunnelProfile && snapshot.TunnelOwned && !snapshot.Tunnel,
        "Owned disconnected tunnel must remain restartable.");

    int Count(string path) => File.ReadAllLines(path).Length;
    var profilesBefore = Count(profileCount);
    var backendBefore = Count(backendCount);
    var tunnelBefore = Count(tunnelCount);
    var sample = await supervisor.MaintainAndSnapshotAsync();
    Check(sample.HasValue && sample.Value.Backend && sample.Value.TunnelOwned &&
          sample.Value.TunnelProfile && !sample.Value.Tunnel,
        "Maintenance did not return the current snapshot.");
    Check(supervisor.TryAcceptSnapshot(sample!.Value, out _),
        "Combined maintenance sample did not retain the current epoch.");
    Check(Count(profileCount) == profilesBefore, "Display started a redundant profile probe.");
    Check(Count(backendCount) == backendBefore + 1 && Count(tunnelCount) == tunnelBefore + 1,
        "Steady maintenance and display must share one request to each endpoint.");
    await supervisor.SnapshotAsync();
    Check(Count(profileCount) == profilesBefore, "Repeated display missed the profile cache.");
    Console.WriteLine("PASS: steady maintenance uses one request per endpoint and no extra profile process.");

    // Lifecycle decisions must not trust the positive display cache.
    var profilePath = Path.Combine(appData, "tunnel-profiles", "openchatx.yaml");
    File.Delete(profilePath);
    try
    {
        await supervisor.RestartTunnelAsync();
        throw new Exception("Stale cached profile permitted a restart.");
    }
    catch (InvalidOperationException error) when (error.Message == "The runtime and tunnel profile must be available.") { }
    Check(await ReadPid(tunnelPort) == tunnel, "Missing profile restart changed the process.");
    File.WriteAllText(profilePath, "fixture");
    Console.WriteLine("PASS: restart probes profile fresh, even when display cached a positive result.");

    // A different supervisor must not stop processes it does not own.
    var other = CreateSupervisor();
    try
    {
        await other.RestartTunnelAsync();
        throw new Exception("Unowned tunnel restart was accepted.");
    }
    catch (InvalidOperationException error) when (error.Message == "No running tunnel owned by OpenChatX.") { }
    Check(await ReadPid(tunnelPort) == tunnel, "Unowned tunnel was changed.");

    File.WriteAllText(healthyMarkerPath, "healthy");
    var oldHealthySample = await supervisor.SnapshotAsync();
    Check(oldHealthySample.Tunnel, "Expected healthy observation of original tunnel.");
    File.Delete(healthyMarkerPath);
    using var original = Process.GetProcessById(tunnel);
    _ = original.Handle;
    await supervisor.RestartTunnelAsync();
    Check(supervisor.TunnelRestartPending, "Requested restart must suppress transient disconnect.");
    Check(!supervisor.TryAcceptSnapshot(oldHealthySample, out _) && supervisor.TunnelRestartPending,
        "An old healthy observation cleared restart suppression.");
    var replacement = await WaitForPid(tunnelPort);
    var reconnecting = await supervisor.SnapshotAsync();
    Check(!reconnecting.Tunnel && supervisor.TryAcceptSnapshot(reconnecting, out var pending) && pending,
        "A fresh degraded observation must retain restart suppression.");
    File.WriteAllText(healthyMarkerPath, "healthy");
    var reconnected = await supervisor.SnapshotAsync();
    Check(reconnected.Tunnel && supervisor.TryAcceptSnapshot(reconnected, out pending) && !pending,
        "A fresh healthy observation must clear restart suppression.");
    File.Delete(healthyMarkerPath);
    Console.WriteLine("PASS: stale healthy sample rejected; fresh reconnecting sample preserves grace; fresh healthy sample clears grace.");
    Check(replacement != tunnel && original.HasExited, "Old tunnel must exit before replacement.");
    Check(await ReadPid(backendPort) == backend, "Backend was restarted.");
    Console.WriteLine("PASS: owned degraded tunnel restarted; backend PID unchanged; foreign supervisor refused.");

    var restart = supervisor.RestartTunnelAsync();
    var stop = supervisor.StopAsync();
    try { await restart; } catch (OperationCanceledException) { }
    await stop;
    await supervisor.MaintainRuntimeAsync();
    Check(!supervisor.TryAcceptSnapshot(reconnected, out _), "Stop accepted a pre-stop snapshot.");
    var stoppedSample = await supervisor.SnapshotAsync();
    Check(!stoppedSample.RuntimeRequested && supervisor.TryAcceptSnapshot(stoppedSample, out var stopPending) && !stopPending,
        "Intentional stop must not leave restart suppression or report a requested runtime.");
    Check(await ReadPid(backendPort) is null && await ReadPid(tunnelPort) is null,
        "Maintenance revived a deliberately stopped runtime.");
    Console.WriteLine("PASS: restart and stop serialize; maintenance respects manual stop.");

    await supervisor.StartAsync();
    var restartedBackend = await WaitForPid(backendPort);
    var restartedTunnel = await WaitForPid(tunnelPort);
    await supervisor.RestartAsync();
    Check(await WaitForPid(backendPort) != restartedBackend &&
          await WaitForPid(tunnelPort) != restartedTunnel,
        "Explicit full runtime restart must still replace both children.");
    Console.WriteLine("PASS: explicit start and full runtime restart still work.");

    RecoveryPolicyTests.Run();
    var stableBackend = await WaitForPid(backendPort);
    var stalledTunnel = await WaitForPid(tunnelPort);
    // Repeated remote failures must not trigger the desktop recovery path.
    for (var i = 0; i < 4; i++)
    {
        var remoteFailure = RecoveryPolicyTests.Snapshot(100 + i * 5);
        var poll = remoteFailure["components"]!["control-plane"]!;
        poll["status"] = "degraded";
        poll["state"] = "backoff";
        poll["details"]!["http_status"] = 403;
        poll["details"]!["consecutive_failures"] = 1;
        File.WriteAllText(healthFilePath, remoteFailure.ToJsonString());
        clock += TimeSpan.FromSeconds(5);
        await supervisor.MaintainRuntimeAsync();
    }
    Check(await ReadPid(tunnelPort) == stalledTunnel, "Remote 403 restarted the tunnel.");
    // Three advancing observations of a single overdue idle poll trigger one restart.
    for (var i = 0; i < 3; i++)
    {
        File.WriteAllText(healthFilePath, RecoveryPolicyTests.Snapshot(100 + i * 5).ToJsonString());
        clock += TimeSpan.FromSeconds(5);
        await supervisor.MaintainRuntimeAsync();
    }
    var recoveredTunnel = await WaitForPid(tunnelPort);
    Check(recoveredTunnel != stalledTunnel, "Stalled idle poll did not trigger recovery.");
    Check(await ReadPid(backendPort) == stableBackend, "Automatic recovery restarted backend.");
    for (var i = 0; i < 4; i++)
    {
        File.WriteAllText(healthFilePath, RecoveryPolicyTests.Snapshot(200 + i * 5).ToJsonString());
        clock += TimeSpan.FromSeconds(5);
        await supervisor.MaintainRuntimeAsync();
    }
    Check(await ReadPid(tunnelPort) == recoveredTunnel, "Automatic restart budget was exceeded.");
    Console.WriteLine("PASS: remote failures ignored; stalled idle poll recovered once; backend PID unchanged.");
    File.Delete(healthFilePath);
    // Expire the display cache so this snapshot must launch a real probe.
    await Task.Delay(TimeSpan.FromSeconds(10.1));
    File.WriteAllText(hangProfilePath, "hang");
    var pendingSnapshot = supervisor.SnapshotAsync();
    for (var i = 0; i < 80 && !File.Exists(hangProfilePath + ".pid"); i++) await Task.Delay(100);
    Check(File.Exists(hangProfilePath + ".pid"), "Hung profile fixture did not start.");
    using (var probe = Process.GetProcessById(int.Parse(File.ReadAllText(hangProfilePath + ".pid"))))
    {
        _ = probe.Handle;
        var timer = Stopwatch.StartNew();
        await supervisor.StopAsync().WaitAsync(TimeSpan.FromSeconds(8));
        Check(!supervisor.TryAcceptSnapshot(await pendingSnapshot, out _) && probe.HasExited,
            "Manual stop did not cancel the profile probe or reject its snapshot.");
        Console.WriteLine($"PASS: stop canceled hung snapshot profile probe in {timer.ElapsedMilliseconds} ms.");
    }
    File.Delete(hangProfilePath);
    await supervisor.StartAsync();
    await WaitForPid(backendPort);
    await WaitForPid(tunnelPort);
    await supervisor.StopAsync();
    var marker = Path.Combine(root, "init-pid.txt");
    Environment.SetEnvironmentVariable("OPENCHATX_TEST_INIT_MARKER", marker);
    var closing = new RuntimeSupervisor(runtime, appData, _ => "fixture-only", (_, _) => { });
    try
    {
        await closing.PrepareStateAsync();
        File.Delete(Path.Combine(appData, "tunnel-profiles", "openchatx.yaml"));
        await closing.StartAsync();
        await WaitForPid(backendPort);
        Check(await ReadPid(tunnelPort) is null, "Tunnel must not start without a profile.");
        var setup = closing.SetupTunnelAsync("fixture-id", "fixture-key");
        for (var i = 0; i < 80 && !File.Exists(marker); i++) await Task.Delay(100);
        Check(File.Exists(marker), "Init fixture did not start.");
        using var init = Process.GetProcessById(int.Parse(File.ReadAllText(marker)));
        _ = init.Handle;
        var elapsed = Stopwatch.StartNew();
        var queuedStart = closing.StartAsync();
        await closing.StopAsync().WaitAsync(TimeSpan.FromSeconds(8));
        await queuedStart;
        try
        {
            await setup;
            throw new Exception("Hung setup was not canceled.");
        }
        catch (OperationCanceledException) { }
        Check(init.HasExited, "Canceled init child survived.");
        var stopElapsed = elapsed.ElapsedMilliseconds;
        await closing.MaintainRuntimeAsync();
        Check(await ReadPid(backendPort) is null && await ReadPid(tunnelPort) is null,
            "Manual stop allowed a stale queued start.");
        File.WriteAllText(Path.Combine(appData, "tunnel-profiles", "openchatx.yaml"), "fixture");
        await closing.StartAsync();
        await WaitForPid(backendPort);
        await WaitForPid(tunnelPort);
        await closing.ShutdownAsync().WaitAsync(TimeSpan.FromSeconds(8));
        await closing.StartAsync();
        Check(await ReadPid(backendPort) is null && await ReadPid(tunnelPort) is null,
            "Permanent shutdown allowed a fresh start.");
        Console.WriteLine($"PASS: hung init canceled by manual stop in {stopElapsed} ms; stale start canceled, fresh start works; shutdown permanent.");
    }
    finally { await closing.ShutdownAsync(); }

    var startupMarker = Path.Combine(root, "startup-pid.txt");
    Environment.SetEnvironmentVariable("OPENCHATX_TEST_STARTUP_MARKER", startupMarker);
    var starting = CreateSupervisor();
    try
    {
        var start = starting.StartAsync();
        for (var i = 0; i < 80 && !File.Exists(startupMarker); i++) await Task.Delay(100);
        Check(File.Exists(startupMarker), "Backend fixture did not start.");
        using var child = Process.GetProcessById(int.Parse(File.ReadAllText(startupMarker)));
        _ = child.Handle;
        var elapsed = Stopwatch.StartNew();
        await starting.StopAsync().WaitAsync(TimeSpan.FromSeconds(8));
        await start;
        Check(child.HasExited, "Backend child survived shutdown.");
        Check(await ReadPid(tunnelPort) is null, "Tunnel started after shutdown.");
        Console.WriteLine($"PASS: manual stop interrupts startup health wait; elapsed {elapsed.ElapsedMilliseconds} ms.");
    }
    finally
    {
        await starting.ShutdownAsync();
        Environment.SetEnvironmentVariable("OPENCHATX_TEST_STARTUP_MARKER", null);
    }

    var sessionEnding = CreateSupervisor();
    try
    {
        await sessionEnding.StartAsync();
        var sessionBackend = await WaitForPid(backendPort);
        var sessionTunnel = await WaitForPid(tunnelPort);
        await SessionEndingTests.RunAsync(sessionEnding, sessionBackend, sessionTunnel, hangProfilePath);
        await sessionEnding.StartAsync();
        Check(await ReadPid(backendPort) is null && await ReadPid(tunnelPort) is null,
            "Confirmed session end allowed the runtime to restart.");
    }
    finally { await sessionEnding.ShutdownAsync(); }
}
catch
{
    Console.Error.WriteLine($"Fixture ports: backend={backendPort}, tunnel={tunnelPort}");
    foreach (var file in Directory.EnumerateFiles(supervisor.LogsDirectory, "*.log"))
        Console.Error.WriteLine(File.ReadAllText(file));
    throw;
}
finally
{
    await supervisor.StopAsync();
    Directory.Delete(root, recursive: true);
}
