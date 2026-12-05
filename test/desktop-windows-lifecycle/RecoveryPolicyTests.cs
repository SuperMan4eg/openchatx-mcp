using System.Text.Json;
using System.Text.Json.Nodes;
using OpenChatX.Desktop;

internal static class RecoveryPolicyTests
{
    internal static JsonObject Snapshot(double age) => JsonNode.Parse("""
        {
          "schema_version": 1, "live": true, "ready": true,
          "runtime": { "instance_id": "fixture-instance", "lifecycle": "running" },
          "components": {
            "control-plane": { "status": "ok", "state": "polling", "details": {
              "last_attempt": "2026-01-01T12:00:00Z",
              "last_success": "2026-01-01T11:59:59Z",
              "consecutive_failures": 0, "deadline_seconds": 30, "current_poll_age_seconds": 0
            }},
            "queue": { "status": "ok", "state": "available", "details": { "depth": 0 } },
            "dispatcher": { "details": { "active": 0, "accepting": true } },
            "response-delivery": { "details": { "in_progress": 0 } }
          }
        }
        """)!.AsObject().WithAge(age);

    private static JsonObject WithAge(this JsonObject root, double age)
    {
        root["components"]!["control-plane"]!["details"]!["current_poll_age_seconds"] = age;
        return root;
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new Exception(message);
    }

    internal static void Run()
    {
        var clock = TimeSpan.Zero;
        var policy = new TunnelRecoveryPolicy(() => clock);
        bool Observe(JsonObject? snapshot)
        {
            clock += TimeSpan.FromSeconds(5);
            return policy.Observe(snapshot is null ? null : JsonSerializer.SerializeToElement(snapshot));
        }
        void Refuses(string label, Action<JsonObject> change)
        {
            policy.ResetObservation();
            for (var i = 0; i < 4; i++)
            {
                var snapshot = Snapshot(100 + i * 5);
                change(snapshot);
                Check(!Observe(snapshot), label);
            }
        }

        policy.ResetObservation();
        foreach (var age in new[] { 10, 15, 20, 25, 29 })
            Check(!Observe(Snapshot(age)), "Normal long poll");
        policy.ResetObservation();
        foreach (var age in new[] { 40, 45, 50, 55, 59 })
            Check(!Observe(Snapshot(age)), "Grace period");
        Refuses("No previous success", x => x["components"]!["control-plane"]!["details"]!.AsObject().Remove("last_success"));
        Refuses("Unsupported schema", x => x["schema_version"] = 2);
        Refuses("Not ready", x => x["ready"] = false);
        Refuses("Draining", x => x["runtime"]!["lifecycle"] = "draining");
        Refuses("Truncated", x => x["truncated"] = true);
        Refuses("Malformed truncation flag", x => x["truncated"] = "false");
        Refuses("Remote retry", x => x["components"]!["control-plane"]!["state"] = "backoff");
        Refuses("HTTP failure retained during next poll", x => x["components"]!["control-plane"]!["details"]!["http_status"] = 403);
        Refuses("Previous timeout", x => x["components"]!["control-plane"]!["details"]!["failure_category"] = "timeout");
        Refuses("Backpressure", x => x["components"]!["queue"]!["state"] = "backpressured");
        Refuses("Queued work", x => x["components"]!["queue"]!["details"]!["depth"] = 1);
        Refuses("Active work", x => x["components"]!["dispatcher"]!["details"]!["active"] = 1);
        Refuses("Active response", x => x["components"]!["response-delivery"]!["details"]!["in_progress"] = 1);
        Refuses("Missing idle evidence", x => x["components"]!.AsObject().Remove("dispatcher"));
        Refuses("Stale snapshot", x => x.WithAge(100));

        policy.ResetObservation();
        Check(!Observe(Snapshot(100)) && !Observe(Snapshot(105)), "Premature recovery.");
        Check(!Observe(null), "Unknown local state must not restart.");
        Check(!Observe(Snapshot(110)) && !Observe(Snapshot(115)), "Missing evidence did not reset confirmation.");
        var replacement = Snapshot(120);
        replacement["runtime"]!["instance_id"] = "new-instance";
        Check(!Observe(replacement), "New instance reused old confirmation.");
        policy.ResetObservation();
        Check(!Observe(Snapshot(100)) && !Observe(Snapshot(105)) && Observe(Snapshot(110)),
            "Three advancing idle snapshots did not trigger recovery.");
        policy.MarkAttempt();
        Check(!Observe(Snapshot(200)) && !Observe(Snapshot(205)) && !Observe(Snapshot(210)),
            "One-attempt budget not respected.");
        Console.WriteLine("PASS: recovery policy rejects ordinary polling, remote failures, active work, stale and incomplete evidence; confirms stalled idle poll.");
    }
}
