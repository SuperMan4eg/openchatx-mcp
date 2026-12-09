using System.Diagnostics;
using System.Text.Json;

namespace OpenChatX.Desktop;

// Conservative recovery of a stuck polling loop, not a second network retry policy.
// Health component observations are not an atomic end-to-end availability check.
internal sealed class TunnelRecoveryPolicy
{
    private readonly Func<TimeSpan> _elapsed;
    private readonly TimeSpan _confirmation;
    private string? _candidate;
    private double _firstPollAge;
    private TimeSpan _firstObserved;
    private int _observations;
    private bool _attempted;

    internal TunnelRecoveryPolicy(Func<TimeSpan>? elapsed = null, TimeSpan? confirmation = null)
    {
        var clock = Stopwatch.StartNew();
        _elapsed = elapsed ?? (() => clock.Elapsed);
        _confirmation = confirmation ?? TimeSpan.FromSeconds(10);
    }

    internal void ResetObservation()
    {
        _candidate = null;
        _observations = 0;
    }

    internal bool Observe(JsonElement? snapshot)
    {
        if (_attempted) return false;
        var candidate = StalledIdlePoll(snapshot);
        if (candidate is null)
        {
            ResetObservation();
            return false;
        }
        var now = _elapsed();
        var (key, age) = candidate.Value;
        if (key != _candidate || age < _firstPollAge)
        {
            _candidate = key;
            _firstPollAge = age;
            _firstObserved = now;
            _observations = 1;
            return false;
        }
        _observations++;
        return _observations >= 3 && now - _firstObserved >= _confirmation &&
            age - _firstPollAge >= _confirmation.TotalSeconds;
    }

    internal void MarkAttempt()
    {
        _attempted = true; // At most one automatic intervention per desktop lifetime.
        ResetObservation();
    }

    private static (string Key, double Age)? StalledIdlePoll(JsonElement? snapshot)
    {
        if (snapshot is not { ValueKind: JsonValueKind.Object } root ||
            !Integer(root, "schema_version", 1) || !True(root, "live") ||
            !True(root, "ready") ||
            Child(root, "truncated").ValueKind is not (JsonValueKind.Undefined or JsonValueKind.False)) return null;
        var runtime = Child(root, "runtime");
        var components = Child(root, "components");
        var plane = Child(components, "control-plane");
        var poll = Child(plane, "details");
        var queue = Child(components, "queue");
        var dispatcher = Child(components, "dispatcher");
        var delivery = Child(components, "response-delivery");
        if (String(runtime, "lifecycle") != "running" ||
            String(plane, "state") != "polling" || String(plane, "status") != "ok" ||
            !Integer(poll, "consecutive_failures", 0) ||
            Child(poll, "http_status").ValueKind != JsonValueKind.Undefined ||
            Child(poll, "failure_category").ValueKind != JsonValueKind.Undefined ||
            Child(poll, "next_retry").ValueKind != JsonValueKind.Undefined ||
            String(queue, "status") != "ok" || String(queue, "state") != "available" ||
            !Integer(Child(queue, "details"), "depth", 0) ||
            !Integer(Child(dispatcher, "details"), "active", 0) ||
            !True(Child(dispatcher, "details"), "accepting") ||
            !Integer(Child(delivery, "details"), "in_progress", 0))
            return null;

        var age = Number(poll, "current_poll_age_seconds");
        var deadline = Number(poll, "deadline_seconds");
        var instance = String(runtime, "instance_id");
        var attempt = String(poll, "last_attempt");
        if (age is null || deadline is null || deadline <= 0 ||
            age < deadline + 30 || string.IsNullOrEmpty(instance) ||
            !DateTimeOffset.TryParse(attempt, out _) ||
            !DateTimeOffset.TryParse(String(poll, "last_success"), out _)) return null;
        return (instance + "/" + attempt, age.Value);
    }

    private static JsonElement Child(JsonElement parent, string name) =>
        parent.ValueKind == JsonValueKind.Object && parent.TryGetProperty(name, out var value)
            ? value : default;
    private static string? String(JsonElement parent, string name) =>
        Child(parent, name) is { ValueKind: JsonValueKind.String } value ? value.GetString() : null;
    private static bool True(JsonElement parent, string name) =>
        Child(parent, name).ValueKind == JsonValueKind.True;
    private static bool Integer(JsonElement parent, string name, int expected) =>
        Child(parent, name) is { ValueKind: JsonValueKind.Number } value &&
        value.TryGetInt32(out var number) && number == expected;
    private static double? Number(JsonElement parent, string name) =>
        Child(parent, name) is { ValueKind: JsonValueKind.Number } value &&
        value.TryGetDouble(out var number) && double.IsFinite(number) ? number : null;
}
