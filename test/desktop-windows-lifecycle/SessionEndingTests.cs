using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using OpenChatX.Desktop;

internal static class SessionEndingTests
{
    private const uint QueryEndSession = 0x0011;
    private const uint EndSession = 0x0016;

    [DllImport("user32.dll", EntryPoint = "SendMessageW")]
    private static extern nint SendMessage(nint window, uint message, nint wParam, nint lParam);

    public static Task RunAsync(RuntimeSupervisor supervisor, int backendPid, int tunnelPid, string hangProfilePath)
    {
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try
            {
                Run(supervisor, backendPid, tunnelPid, hangProfilePath);
                completion.SetResult();
            }
            catch (Exception error) { completion.SetException(error); }
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        return completion.Task.WaitAsync(TimeSpan.FromSeconds(15));
    }

    private static void Run(RuntimeSupervisor supervisor, int backendPid, int tunnelPid, string hangProfilePath)
    {
        using var backend = Process.GetProcessById(backendPid);
        using var tunnel = Process.GetProcessById(tunnelPid);
        _ = backend.Handle;
        _ = tunnel.Handle;

        // Only send synthetic messages to this test-owned form. Never invoke an
        // actual Windows shutdown/logoff or show the form/start its WebView.
        using var form = new MainForm(supervisor);
        var window = form.Handle;
        Check(SynchronizationContext.Current is WindowsFormsSynchronizationContext,
            "Expected the real WinForms synchronization context.");
        var queryTimer = Stopwatch.StartNew();
        Check(SendMessage(window, QueryEndSession, 0, 0) != 0,
            "FormClosing vetoed the Windows session-ending query.");
        Check(queryTimer.Elapsed < TimeSpan.FromSeconds(1),
            "Session query waited for cleanup.");
        SendMessage(window, EndSession, 0, 0);
        Check(!form.IsDisposed && !backend.HasExited && !tunnel.HasExited,
            "Canceled session ending closed the application or stopped the runtime.");

        // Force a real supervisor operation to hold the lifecycle gate while
        // the WinForms thread is not pumping. Confirmed end must cancel it.
        File.Delete(hangProfilePath + ".pid");
        File.WriteAllText(hangProfilePath, "hang");
        try
        {
            // A lifecycle restart requires a fresh probe even with a cached display profile.
            var pendingRestart = supervisor.RestartTunnelAsync();
            var wait = Stopwatch.StartNew();
            while (!File.Exists(hangProfilePath + ".pid") && wait.Elapsed < TimeSpan.FromSeconds(3))
                Thread.Sleep(20);
            Check(File.Exists(hangProfilePath + ".pid"), "Hung profile fixture did not start.");
            using var probe = Process.GetProcessById(int.Parse(File.ReadAllText(hangProfilePath + ".pid")));
            _ = probe.Handle;

            Check(SendMessage(window, QueryEndSession, 0, 0) != 0,
                "Session-ending query was vetoed during active lifecycle work.");
            Check(!backend.HasExited && !tunnel.HasExited && !probe.HasExited,
                "Cleanup started before session-end confirmation.");
            var timer = Stopwatch.StartNew();
            SendMessage(window, EndSession, 1, 0);
            Check(timer.Elapsed < TimeSpan.FromSeconds(4), "Confirmed end exceeded its cleanup budget.");
            Check(backend.HasExited && tunnel.HasExited && probe.HasExited,
                "Confirmed session end did not stop the owned children and active profile probe.");
            Check(pendingRestart.IsCanceled, "Active lifecycle restart did not observe cancellation.");
            Console.WriteLine($"PASS: real WinForms query accepted; canceled end preserved runtime; confirmed end cleaned up in {timer.ElapsedMilliseconds} ms.");
        }
        finally { File.Delete(hangProfilePath); }
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
