using System.Text.Json;
using Microsoft.Extensions.Options;

namespace PhoneOrchestrator.Services;

/// <summary>
/// Deleting a phone — job 1 (sql/40_phone_delete.sql). Every PhoneDelete:Seconds:
///
///   1. container — rpc_phone_delete_claim_container (also moves rows whose grace window ended
///      from pending to running). For each: POST http://{host}:5000/api/phones/{id}/destroy on the
///      Manager that runs the phone (logout, container removed, session wiped), then
///      rpc_phone_delete_step(container). No host / phone already gone → skipped.
///   2. data — rpc_phone_delete_run_data, one phone per call: rows whose container AND worker steps
///      are done (the worker step is the provisioner's — job 2). Wipes every linked table except
///      mailboxes, then phones.status = deleted and the phone row is deleted.
///
///   3. bot slots — rpc_bot_cooldown_sweep (sql/41_bot_release_notify.sql): releases whose
///      plans.bot_cooldown_hours passed → "Bot slot available" notification, one per phone.
///      PhoneDelete:BotCooldownSweep=false turns it off.
///
/// Failures are retried after bot_config phone.delete_retry_sec, up to phone.delete_max_attempts;
/// then the row is failed and waits for the retry button on /deletions.html.
/// Safe with more than one runner: the RPCs claim with FOR UPDATE SKIP LOCKED + a lease.
/// </summary>
public sealed class PhoneDeletionSweeper : BackgroundService
{
    private readonly IServiceScopeFactory _scopes;
    private readonly IHttpClientFactory _httpFactory;
    private readonly PhoneDeleteState _state;
    private readonly PhoneDeleteOptions _opt;
    private readonly ILogger<PhoneDeletionSweeper> _log;

    public const string HttpClientName = "phone-delete";

    public PhoneDeletionSweeper(
        IServiceScopeFactory scopes,
        IHttpClientFactory httpFactory,
        PhoneDeleteState state,
        IOptions<PhoneDeleteOptions> opt,
        ILogger<PhoneDeletionSweeper> log)
    {
        _scopes      = scopes;
        _httpFactory = httpFactory;
        _state       = state;
        _opt         = opt.Value;
        _log         = log;
    }

    protected override async Task ExecuteAsync(CancellationToken ct)
    {
        _state.Enabled = _opt.Enabled;
        if (!_opt.Enabled)
        {
            _log.LogInformation("[PDEL] sweeper off (PhoneDelete__Enabled=false)");
            return;
        }

        var every = TimeSpan.FromSeconds(Math.Max(5, _opt.Seconds));
        _log.LogInformation("[PDEL] sweeper starting | every={Every}s agentPort={Port} token={Token} forceAfter={Force}",
            every.TotalSeconds, _opt.AgentPort, string.IsNullOrEmpty(_opt.AgentToken) ? "(none)" : "set",
            _opt.ForceAfterAttempts);

        if (!await Delay(TimeSpan.FromSeconds(20), ct)) return;

        while (!ct.IsCancellationRequested)
        {
            try
            {
                await SweepAsync(ct);
                _state.LastError = null;
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { break; }
            catch (Exception ex)
            {
                _state.LastError = ex.Message;
                _log.LogError(ex, "[PDEL] sweep failed");
            }
            _state.CompleteSweep();

            if (!await Delay(every, ct)) break;
        }
    }

    private async Task SweepAsync(CancellationToken ct)
    {
        using var scope = _scopes.CreateScope();
        var rpc = scope.ServiceProvider.GetRequiredService<SupabaseRpc>();

        // ── 1. container ─────────────────────────────────────────────────
        var claimed = await rpc.CallAsync("rpc_phone_delete_claim_container",
            new { p_limit = Math.Max(1, _opt.ContainerBatch), p_lease_sec = Math.Max(60, _opt.DestroyTimeoutSec + 60) }, ct);

        if (claimed.ValueKind == JsonValueKind.Array)
        {
            foreach (var row in claimed.EnumerateArray())
                await ContainerStepAsync(rpc, row, ct);
        }

        // ── 2. data (after container + worker) ──────────────────────────
        for (var i = 0; i < Math.Max(1, _opt.DataBatch); i++)
        {
            var res = SupabaseRpc.Unwrap(await rpc.CallAsync("rpc_phone_delete_run_data", new { p_limit = 1 }, ct));
            var any = false;

            foreach (var (kind, ok) in new[] { ("done", true), ("failed", false) })
            {
                if (res.ValueKind != JsonValueKind.Object || !res.TryGetProperty(kind, out var arr)
                    || arr.ValueKind != JsonValueKind.Array)
                    continue;

                foreach (var r in arr.EnumerateArray())
                {
                    any = true;
                    var detail = ok
                        ? (r.TryGetProperty("rows", out var rows) ? rows.GetRawText() : null)
                        : Str(r, "error");

                    _state.Record(new PhoneDeleteEvent(DateTime.UtcNow, "data", Str(r, "phone_id"), Str(r, "number"),
                        null, ok, ok ? "done" : "retry/failed", detail));

                    if (ok)
                        _log.LogInformation("[PDEL] ✓ phone deleted phone={Phone} number={Number} rows={Rows}",
                            Str(r, "phone_id"), Str(r, "number"), detail);
                    else
                        _log.LogError("[PDEL] ✗ data step failed phone={Phone} number={Number}: {Error}",
                            Str(r, "phone_id"), Str(r, "number"), detail);
                }
            }

            if (!any) break;
        }

        // ── 3. bot slots that finished cooling down → notification ──────
        if (_opt.BotCooldownSweep)
        {
            try
            {
                var bots = SupabaseRpc.Unwrap(await rpc.CallAsync("rpc_bot_cooldown_sweep", new { p_limit = 500 }, ct));
                if (bots.ValueKind == JsonValueKind.Object && bots.TryGetProperty("sent", out var sent)
                    && sent.ValueKind == JsonValueKind.Array)
                {
                    foreach (var b in sent.EnumerateArray())
                        _log.LogInformation("[BOTS] slot available phone={Phone} user={User} freed={Freed}",
                            Str(b, "phone_id"), Str(b, "user_id"),
                            b.TryGetProperty("freed", out var f) ? f.ToString() : "?");
                }
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                _log.LogError(ex, "[BOTS] rpc_bot_cooldown_sweep failed");
            }
        }
    }

    private async Task ContainerStepAsync(SupabaseRpc rpc, JsonElement row, CancellationToken ct)
    {
        var id       = Str(row, "id");
        var phoneId  = Str(row, "phone_id");
        var number   = Str(row, "number");
        var hostIp   = Str(row, "host_ip");
        var hostName = Str(row, "host_name");
        var attempt  = row.TryGetProperty("attempt", out var a) && a.ValueKind == JsonValueKind.Number ? a.GetInt32() : 1;
        var exists   = !row.TryGetProperty("phone_exists", out var pe) || pe.ValueKind != JsonValueKind.False;

        bool ok, skipped = false;
        string? error = null;
        object? result;

        if (!exists || string.IsNullOrWhiteSpace(hostIp))
        {
            // no host = no container on any Manager (paused / never started). Leftovers: cleanup-deleted-phones.sh
            ok      = true;
            skipped = true;
            result  = new { reason = !exists ? "phone row gone" : "phone has no host" };
            _log.LogInformation("[PDEL] container skipped phone={Phone} number={Number} ({Reason})",
                phoneId, number, !exists ? "phone row gone" : "no host");
        }
        else
        {
            var force = _opt.ForceAfterAttempts > 0 && attempt >= _opt.ForceAfterAttempts;
            (ok, error, result) = await DestroyAsync(hostIp, phoneId, force, ct);

            if (ok)
                _log.LogInformation("[PDEL] ✓ container removed phone={Phone} number={Number} host={Host} attempt={Attempt}",
                    phoneId, number, hostName, attempt);
            else
                _log.LogWarning("[PDEL] ✗ container step failed phone={Phone} number={Number} host={Host} attempt={Attempt} force={Force}: {Error}",
                    phoneId, number, hostName, attempt, force, error);
        }

        var step = SupabaseRpc.Unwrap(await rpc.CallAsync("rpc_phone_delete_step", new
        {
            p_id      = id,
            p_step    = "container",
            p_ok      = ok,
            p_error   = error,
            p_result  = result,
            p_skipped = skipped
        }, ct));

        _state.Record(new PhoneDeleteEvent(DateTime.UtcNow, "container", phoneId, number, hostName, ok,
            Str(step, "status"), ok ? null : error));
    }

    private async Task<(bool ok, string? error, object? result)> DestroyAsync(
        string hostIp, string phoneId, bool force, CancellationToken ct)
    {
        var url = $"http://{hostIp}:{_opt.AgentPort}/api/phones/{phoneId}/destroy?force={(force ? "true" : "false")}";
        try
        {
            var http = _httpFactory.CreateClient(HttpClientName);
            http.Timeout = TimeSpan.FromSeconds(Math.Max(10, _opt.DestroyTimeoutSec));

            using var req = new HttpRequestMessage(HttpMethod.Post, url);
            if (!string.IsNullOrEmpty(_opt.AgentToken))
                req.Headers.Add("X-Agent-Token", _opt.AgentToken);

            using var res = await http.SendAsync(req, ct);
            var text = await res.Content.ReadAsStringAsync(ct);

            object? body;
            try { body = JsonSerializer.Deserialize<JsonElement>(string.IsNullOrWhiteSpace(text) ? "null" : text); }
            catch (JsonException) { body = text.Length > 500 ? text[..500] : text; }

            if (res.IsSuccessStatusCode)
                return (true, null, body);

            return (false, $"{(int)res.StatusCode} {Short(text)}", body);
        }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException)
        {
            if (ct.IsCancellationRequested) throw;
            return (false, $"manager unreachable ({url}): {ex.Message}", null);
        }
    }

    private static string Short(string s) => s.Length <= 400 ? s : s[..400] + "…";

    private static string Str(JsonElement e, string p) =>
        e.ValueKind == JsonValueKind.Object && e.TryGetProperty(p, out var v) && v.ValueKind == JsonValueKind.String
            ? v.GetString() ?? "" : "";

    private static async Task<bool> Delay(TimeSpan d, CancellationToken ct)
    {
        try { await Task.Delay(d, ct); return true; }
        catch (OperationCanceledException) { return false; }
    }
}
