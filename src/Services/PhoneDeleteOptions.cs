namespace PhoneOrchestrator.Services;

/// <summary>
/// PhoneDeletionSweeper. Section "PhoneDelete" → env PhoneDelete__Enabled, PhoneDelete__AgentToken …
/// Grace window, attempts and retry delay are in bot_config (phone.delete_*), not here.
/// </summary>
public sealed class PhoneDeleteOptions
{
    public bool   Enabled            { get; set; } = true;
    /// <summary>How often the sweep runs.</summary>
    public int    Seconds            { get; set; } = 15;
    /// <summary>Manager (HostAgent) port on each host.</summary>
    public int    AgentPort          { get; set; } = 5000;
    /// <summary>X-Agent-Token sent to the Manager. Empty = not sent (as AGENT_TOKEN on michal today).</summary>
    public string AgentToken         { get; set; } = "";
    /// <summary>Timeout of one POST /destroy. Keep below the claim lease (180s).</summary>
    public int    DestroyTimeoutSec  { get; set; } = 120;
    /// <summary>From this attempt on the Manager is called with force=true (cloudapi: tear down even if
    /// Meta's override could not be removed). 0 = never.</summary>
    public int    ForceAfterAttempts { get; set; } = 5;
    /// <summary>Phones claimed per sweep for the container step.</summary>
    public int    ContainerBatch     { get; set; } = 5;
    /// <summary>Phones wiped per sweep (one RPC call each, so one statement timeout each).</summary>
    public int    DataBatch          { get; set; } = 5;
    /// <summary>rpc_bot_cooldown_sweep every sweep: "Bot slot available" notifications.</summary>
    public bool   BotCooldownSweep   { get; set; } = true;
}
