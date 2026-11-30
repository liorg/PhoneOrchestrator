using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.Options;
using PhoneOrchestrator.Services;

namespace PhoneOrchestrator.Controllers;

/// <summary>
/// /deletions.html — phone deletions (sql/40_phone_delete.sql) and what PhoneDeletionSweeper did.
/// Same auth as the other /api/admin/* controllers.
/// </summary>
[ApiController]
[Route("api/admin/phone-deletions")]
public sealed class PhoneDeletionController : ControllerBase
{
    private readonly SupabaseRpc _rpc;
    private readonly PhoneDeleteState _state;
    private readonly PhoneDeleteOptions _opt;

    public PhoneDeletionController(SupabaseRpc rpc, PhoneDeleteState state, IOptions<PhoneDeleteOptions> opt)
    {
        _rpc   = rpc;
        _state = state;
        _opt   = opt.Value;
    }

    /// <summary>Deletions, newest first. status: open (pending+running) · pending · running · done · failed · canceled · empty = all.</summary>
    [HttpGet]
    public async Task<IActionResult> List(
        [FromQuery] string? status = "open",
        [FromQuery] string? q = null,
        [FromQuery] int page = 1,
        CancellationToken ct = default)
    {
        var el = SupabaseRpc.Unwrap(await _rpc.CallAsync("rpc_admin_phone_deletions", new
        {
            p_status    = string.IsNullOrWhiteSpace(status) ? null : status,
            p_q         = string.IsNullOrWhiteSpace(q) ? null : q.Trim(),
            p_page      = Math.Max(1, page),
            p_page_size = 20
        }, ct));
        return Content(el.GetRawText(), "application/json");
    }

    /// <summary>The sweeper: on/off, last sweep, last error, recent steps.</summary>
    [HttpGet("sweeper")]
    public IActionResult Sweeper() => Ok(new
    {
        enabled            = _state.Enabled,
        seconds            = _opt.Seconds,
        agentPort          = _opt.AgentPort,
        forceAfterAttempts = _opt.ForceAfterAttempts,
        lastSweepUtc       = _state.LastSweepUtc,
        sweepCount         = _state.SweepCount,
        lastError          = _state.LastError,
        events             = _state.Recent()
    });

    /// <summary>Failed / stuck steps → retry now, attempts from 0.</summary>
    [HttpPost("{id:guid}/retry")]
    public async Task<IActionResult> Retry(Guid id, CancellationToken ct = default)
    {
        var el = SupabaseRpc.Unwrap(await _rpc.CallAsync("rpc_admin_phone_delete_retry", new { p_id = id }, ct));
        return Content(el.GetRawText(), "application/json");
    }

    /// <summary>Skip the rest of the grace window.</summary>
    [HttpPost("{id:guid}/now")]
    public async Task<IActionResult> Now(Guid id, CancellationToken ct = default)
    {
        var el = SupabaseRpc.Unwrap(await _rpc.CallAsync("rpc_admin_phone_delete_now", new { p_id = id }, ct));
        return Content(el.GetRawText(), "application/json");
    }
}
