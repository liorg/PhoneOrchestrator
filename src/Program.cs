using PhoneOrchestrator.Models;
using PhoneOrchestrator.Services;
using Microsoft.AspNetCore.HttpOverrides;

var builder = WebApplication.CreateBuilder(args);

// Swarm mounts secrets as files. A file wins over the env var so the
// service-role key never has to appear in `docker service inspect`.
foreach (var (secretFile, configKey) in new[]
{
    ("/run/secrets/supabase_key", "Orchestrator:SupabaseKey"),
    ("/run/secrets/supabase_url",         "Orchestrator:SupabaseUrl"),
    ("/run/secrets/canary_inbound_token", "Orchestrator:CanaryInboundToken"),
    ("/run/secrets/resend_api_key",       "Orchestrator:ResendApiKey"),
    ("/run/secrets/hub_password",         "Orchestrator:HubPassword"),
    ("/run/secrets/cf_api_token",         "Mail:CfApiToken"),
    ("/run/secrets/docs_github_token",    "Docs:Token"),
    ("/run/secrets/agent_token",          "PhoneDelete:AgentToken")
})
{
    if (File.Exists(secretFile))
        builder.Configuration[configKey] = File.ReadAllText(secretFile).Trim();
}

builder.Services.Configure<OrchestratorOptions>(builder.Configuration.GetSection("Orchestrator"));

builder.Services.AddSingleton<ScanState>();
builder.Services.AddDataProtection();
builder.Services.AddSingleton<AuthTokens>();
builder.Services.AddHttpClient<SupabaseRpc>();
builder.Services.AddHttpClient<HostProbe>();
// re-verify: pair code from the phone's Manager (HubController → /api/hub/pulls/{id}/paircode)
builder.Services.AddHttpClient<PairCodeProvisioner>();
// Mode=canary (botinbound) runs the canary runner only - two instances
// probing and draining the same hosts would race each other.
var canaryOnly = string.Equals(builder.Configuration["Orchestrator:Mode"], "canary",
                               StringComparison.OrdinalIgnoreCase);
if (!canaryOnly)
    builder.Services.AddHostedService<OrchestratorLoop>();

// ── notification email ───────────────────────────────────────────────
// notifications → Resend. Full instance only, for the same reason as the
// loop above; the claim in NotificationMailer makes a second one harmless
// anyway. Starts only when Orchestrator__NotifyEmailEnabled=true.
builder.Services.AddHttpClient<ResendClient>();
if (!canaryOnly)
    builder.Services.AddHostedService<NotificationMailer>();

// ── rented phones ────────────────────────────────────────────────────
// rpc_rent_sweep: warning at bot_config rent.warn_percent, expiry → pool,
// notifications to the customer (mailed by NotificationMailer). Full instance
// only; SKIP LOCKED in the RPC makes a second runner (DR) harmless.
// Orchestrator__RentSweepEnabled=false turns it off.
if (!canaryOnly)
    builder.Services.AddHostedService<RentSweeper>();

// ── phone deletion (sql/40_phone_delete.sql) ─────────────────────────
// Job 1: after the grace window → Manager POST /api/phones/{id}/destroy (container),
// then rpc_phone_delete_run_data (data) once the provisioner removed the worker (job 2).
// Full instance only (needs the Managers on :5000); SKIP LOCKED + lease in the RPCs make
// a second runner harmless. State + options always: /deletions.html reads them.
// PhoneDelete__Enabled=false turns it off. PhoneDelete__AgentToken = Manager AGENT_TOKEN.
builder.Services.Configure<PhoneDeleteOptions>(builder.Configuration.GetSection("PhoneDelete"));
builder.Services.AddSingleton<PhoneDeleteState>();
builder.Services.AddHttpClient(PhoneDeletionSweeper.HttpClientName);
if (!canaryOnly)
    builder.Services.AddHostedService<PhoneDeletionSweeper>();

// ── canary ───────────────────────────────────────────────────────────
// v2: Cloud API prober + CHECK template + ACK. No Redis, no Worker.
builder.Services.AddSingleton<CanaryStore>();
// WhatsApp log of the canary phone (canary-wa.html). Singleton + its own drain loop:
// /canary/inbound and the prober's sends enqueue, never wait.
builder.Services.AddSingleton<CanaryWaLog>();
builder.Services.AddHostedService(sp => sp.GetRequiredService<CanaryWaLog>());
builder.Services.AddHttpClient<CanaryProber>();
builder.Services.AddHostedService<CanaryLoop>();

// ── OTP (2FA) ────────────────────────────────────────────────────────
// otp_requests → check_number template through the prober. botinbound only:
// the prober is reachable only on whqueue-net. Otp__Enabled=false turns it off.
if (canaryOnly)
    builder.Services.AddHostedService<OtpSender>();

// ── mail (mail_expect) ───────────────────────────────────────────────
// NATS mail.in (whqueue publishes) → rpc_mail_inbound → Manager mail-event.
// botinbound only: nats-1 is reachable only on whqueue-net. Mail__Enabled=false
// (the default) turns it off.
builder.Services.Configure<MailRelayOptions>(builder.Configuration.GetSection("Mail"));
if (canaryOnly)
    builder.Services.AddHostedService<MailRelay>();

// Inbox per phone: Cloudflare Email Routing rule + mailboxes row, every
// Mail__ProvisionIntervalSec. Same instance as MailRelay - one runner, so a
// rule is never created twice. Mail__ProvisionEnabled=false (default) turns it off.
builder.Services.Configure<MailProvisionOptions>(builder.Configuration.GetSection("Mail"));
if (canaryOnly)
    builder.Services.AddHostedService<MailboxProvisioner>();

// ── SMS (phone-hub) ──────────────────────────────────────────────────
// phone-hub → whqueue /sms → NATS sms.in → rpc_sms_inbound → Manager sms-event.
// Replaces POST /api/hub/sms (HubController, still live for the legacy path).
// botinbound only: nats-1 is reachable only on whqueue-net. Sms__Enabled=false
// (the default) turns it off.
builder.Services.Configure<SmsRelayOptions>(builder.Configuration.GetSection("Sms"));
if (canaryOnly)
    builder.Services.AddHostedService<SmsRelay>();

// ── published docs (guide/25-plans.md) ────────────────────────
// Saving a plan or a rental price rewrites the price table between the
// plans:begin / plans:end markers in liorg/scenariobot-docs, so the published
// chapter cannot drift from the plans table. Fire-and-forget: it can never fail
// an admin save.
//
// No token = off, logged once. That is the right state for staging: a staging
// box must not commit to the public docs repo. Docs__Enabled=false also turns
// it off with the token in place.
var docsOpt = new GuideDocSync.Options
{
    Enabled = !string.IsNullOrWhiteSpace(builder.Configuration["Docs:Token"])
              && builder.Configuration.GetValue("Docs:Enabled", true),
    Repo    = builder.Configuration["Docs:Repo"]   ?? "liorg/scenariobot-docs",
    Path    = builder.Configuration["Docs:Path"]   ?? "guide/25-plans.md",
    Branch  = builder.Configuration["Docs:Branch"] ?? "main",
    Token   = builder.Configuration["Docs:Token"]  ?? "",
};
builder.Services.AddSingleton(docsOpt);
builder.Services.AddHttpClient<GuideDocSync>(c => c.Timeout = TimeSpan.FromSeconds(20));

builder.Services.AddControllers();

var app = builder.Build();

// nginx terminates TLS, so without this the app sees every request as plain
// HTTP from 127.0.0.1: the session cookie would never be marked Secure, and
// every failed sign-in would be logged as coming from the proxy rather than
// from whoever actually tried. Defaults trust loopback proxies only, which
// is exactly our case - nginx runs on the same host.
app.UseForwardedHeaders(new ForwardedHeadersOptions
{
    ForwardedHeaders = ForwardedHeaders.XForwardedFor | ForwardedHeaders.XForwardedProto
});
if (string.IsNullOrEmpty(builder.Configuration["Orchestrator:AuthPassword"]))
{
    app.Logger.LogWarning(
        "Orchestrator:AuthPassword is empty - the dashboard and API are UNAUTHENTICATED.");
}

app.UseMiddleware<AuthMiddleware>();

app.UseDefaultFiles();
// PWA: .webmanifest is not in the default content-type map; sw.js must never be
// HTTP-cached or a new deploy would keep running the old worker.
var contentTypes = new Microsoft.AspNetCore.StaticFiles.FileExtensionContentTypeProvider();
contentTypes.Mappings[".webmanifest"] = "application/manifest+json";
app.UseStaticFiles(new StaticFileOptions
{
    ContentTypeProvider = contentTypes,
    OnPrepareResponse = ctx =>
    {
        if (ctx.File.Name is "sw.js" or "manifest.webmanifest")
            ctx.Context.Response.Headers.CacheControl = "no-cache";
    }
});
app.MapControllers();

// Liveness for Swarm.
app.MapGet("/health", () => Results.Ok(new { status = "ok" }));

// Unique marker per build - the reliable way to confirm what Swarm is running.
app.MapGet("/version", () => Results.Ok(new
{
    service = "PhoneOrchestrator",
    version = BuildInfo.Version,
    marker  = BuildInfo.Marker,
    utc     = DateTime.UtcNow
}));

app.Run();