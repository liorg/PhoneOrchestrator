using System.Text.Json;
using Microsoft.AspNetCore.Mvc;
using PhoneOrchestrator.Services;

namespace PhoneOrchestrator.Controllers;

/// <summary>
/// Outgoing SMS from the rented phones (notify_outbox, 13_rent_sms_notify.sql).
/// phone-hub polls, sends through SmsAgent on the right SIM, and reports back.
/// Under /api/hub/ - the hub realm of AuthMiddleware (HubUser / HubPassword), like HubController.
///
///   POST /api/hub/notify/claim        {serials, update_from} → {jobs:[{id, serial, slot, subscription_id, to, body, kind}]}
///   POST /api/hub/notify/{id}/result  {ok, error}            → sent / pending (retry) / failed
/// </summary>
[ApiController]
[Route("api/hub/notify")]
public sealed class HubNotifyController : ControllerBase
{
    private readonly SupabaseRpc _rpc;
    private readonly ILogger<HubNotifyController> _log;

    public HubNotifyController(SupabaseRpc rpc, ILogger<HubNotifyController> log)
    {
        _rpc = rpc;
        _log = log;
    }

    public sealed record ClaimRequest(string[]? Serials, string? Update_From, int? Limit);

    [HttpPost("claim")]
    public async Task<IActionResult> Claim([FromBody] ClaimRequest req, CancellationToken ct)
    {
        var serials = (req.Serials ?? Array.Empty<string>()).Where(s => !string.IsNullOrWhiteSpace(s)).ToArray();
        if (serials.Length == 0)
            return Content("{\"jobs\":[]}", "application/json");

        var from = string.IsNullOrWhiteSpace(req.Update_From)
            ? HttpContext.Connection.RemoteIpAddress?.ToString()
            : req.Update_From!.Trim();

        // jsonb array - not unwrapped, a one-job array is a valid answer
        var jobs = await _rpc.CallAsync("rpc_notify_claim",
            new { p_serials = serials, p_update_from = from, p_limit = req.Limit ?? 5 }, ct);

        if (jobs.ValueKind == JsonValueKind.Array)
            foreach (var j in jobs.EnumerateArray())
                _log.LogInformation("[NOTIFY] claim {Id} {Kind} serial={Serial} slot={Slot} by={From}",
                    Str(j, "id"), Str(j, "kind"), Str(j, "serial"),
                    j.TryGetProperty("slot", out var s) ? s.ToString() : "?", from);

        return Content($"{{\"jobs\":{(jobs.ValueKind == JsonValueKind.Array ? jobs.GetRawText() : "[]")}}}",
                       "application/json");
    }

    public sealed record ResultRequest(bool Ok, string? Error);

    [HttpPost("{id:guid}/result")]
    public async Task<IActionResult> Result(Guid id, [FromBody] ResultRequest req, CancellationToken ct)
    {
        var err = string.IsNullOrEmpty(req.Error) ? null : req.Error.Length <= 1000 ? req.Error : req.Error[..1000];
        var res = SupabaseRpc.Unwrap(await _rpc.CallAsync("rpc_notify_result",
            new { p_id = id, p_ok = req.Ok, p_error = err }, ct));

        _log.LogInformation("[NOTIFY] {Id} → {Status} {Error}", id, Str(res, "status") ?? Str(res, "reason"),
            req.Ok ? "" : err);

        var ok = res.ValueKind == JsonValueKind.Object && res.TryGetProperty("ok", out var v)
                 && v.ValueKind == JsonValueKind.True;
        return new ContentResult
        {
            StatusCode  = ok ? StatusCodes.Status200OK : StatusCodes.Status409Conflict,
            ContentType = "application/json",
            Content     = res.GetRawText()
        };
    }

    private static string? Str(JsonElement e, string p) =>
        e.ValueKind == JsonValueKind.Object && e.TryGetProperty(p, out var v) && v.ValueKind == JsonValueKind.String
            ? v.GetString() : null;
}
