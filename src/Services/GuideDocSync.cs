using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace PhoneOrchestrator.Services;

/// <summary>
/// Rewrites the generated plan table inside guide/25-plans.md in the docs repo
/// whenever a plan or a rental length is saved, so the published price table can
/// never drift from the plans table.
///
/// Only the text between the markers is replaced:
///     &lt;!-- plans:begin ... --&gt;   ...   &lt;!-- plans:end --&gt;
/// Everything else in the chapter is left exactly as it is.
///
/// Never throws into the caller and never fails a save: on any error it logs a
/// warning and returns. The catalogue is the source of truth; the document is a
/// copy, and a stale copy is better than a refused save.
/// </summary>
public sealed class GuideDocSync
{
    public sealed class Options
    {
        public bool   Enabled { get; set; }
        public string Repo    { get; set; } = "liorg/scenariobot-docs";
        public string Path    { get; set; } = "guide/25-plans.md";
        public string Branch  { get; set; } = "main";
        public string Token   { get; set; } = "";
        public string Author  { get; set; } = "grossman.bot docs bot";
        public string Email   { get; set; } = "contact@grossman.bot";
    }

    private const string Begin = "<!-- plans:begin";
    private const string End   = "<!-- plans:end -->";

    private static readonly JsonSerializerOptions Json = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };

    private readonly HttpClient _http;
    private readonly SupabaseRpc _rpc;
    private readonly Options _opt;
    private readonly ILogger<GuideDocSync> _log;

    // One commit at a time: two saves in a row must not read the same blob sha and
    // race, the second losing with 409. Static, so it holds however this is
    // registered — a typed HttpClient is transient.
    private static readonly SemaphoreSlim Gate = new(1, 1);

    public GuideDocSync(HttpClient http, SupabaseRpc rpc, Options opt, ILogger<GuideDocSync> log)
    {
        _http = http;
        _rpc  = rpc;
        _opt  = opt;
        _log  = log;

        _http.BaseAddress ??= new Uri("https://api.github.com/");
        _http.DefaultRequestHeaders.UserAgent.ParseAdd("phone-orchestrator-docs-sync");
        _http.DefaultRequestHeaders.Accept.ParseAdd("application/vnd.github+json");
        _http.DefaultRequestHeaders.Add("X-GitHub-Api-Version", "2022-11-28");
        if (!string.IsNullOrWhiteSpace(_opt.Token))
            _http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", _opt.Token);
    }

    /// <summary>Fire and forget from a controller: never awaited, never observed.</summary>
    public void QueueSync(string reason)
    {
        if (!_opt.Enabled) return;
        _ = Task.Run(async () =>
        {
            try { await SyncAsync(reason, CancellationToken.None); }
            catch (Exception ex) { _log.LogWarning("[DOCS] sync crashed: {Err}", ex.Message); }
        });
    }

    public async Task<bool> SyncAsync(string reason, CancellationToken ct)
    {
        if (!_opt.Enabled)
        {
            _log.LogInformation("[DOCS] sync disabled");
            return false;
        }
        if (string.IsNullOrWhiteSpace(_opt.Token))
        {
            _log.LogWarning("[DOCS] no token — set Docs__Token (or the docs_github_token secret)");
            return false;
        }

        await Gate.WaitAsync(ct);
        try
        {
            var plans = await ReadRowsAsync("rpc_admin_plans", ct);
            var rents = await ReadRowsAsync("rpc_admin_rent_options", ct);
            if (plans.Count == 0)
            {
                _log.LogWarning("[DOCS] no plans returned — not touching the document");
                return false;
            }

            var table = BuildBlock(plans, rents);

            var file = await _http.GetFromJsonAsync<ContentsResponse>(
                $"repos/{_opt.Repo}/contents/{_opt.Path}?ref={_opt.Branch}", Json, ct);
            if (file?.Content is null || file.Sha is null)
            {
                _log.LogWarning("[DOCS] {Path} not found in {Repo}@{Branch}", _opt.Path, _opt.Repo, _opt.Branch);
                return false;
            }

            var current = Encoding.UTF8.GetString(Convert.FromBase64String(file.Content.Replace("\n", "")));
            if (!TryReplaceBlock(current, table, out var updated, out var why))
            {
                _log.LogWarning("[DOCS] {Path}: {Why} — document left alone", _opt.Path, why);
                return false;
            }

            if (updated == current)
            {
                _log.LogInformation("[DOCS] already up to date");
                return true;
            }

            var put = await _http.PutAsJsonAsync($"repos/{_opt.Repo}/contents/{_opt.Path}", new
            {
                message   = $"docs: refresh the plan table ({reason})",
                content   = Convert.ToBase64String(Encoding.UTF8.GetBytes(updated)),
                sha       = file.Sha,
                branch    = _opt.Branch,
                committer = new { name = _opt.Author, email = _opt.Email },
            }, Json, ct);

            if (!put.IsSuccessStatusCode)
            {
                var body = await put.Content.ReadAsStringAsync(ct);
                _log.LogWarning("[DOCS] commit failed {Status}: {Body}", (int)put.StatusCode, Trim(body));
                return false;
            }

            _log.LogWarning("[DOCS] {Path} updated in {Repo} ({Reason})", _opt.Path, _opt.Repo, reason);
            return true;
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            _log.LogWarning("[DOCS] sync failed: {Err}", ex.Message);
            return false;
        }
        finally
        {
            Gate.Release();
        }
    }

    // ── the generated block ──────────────────────────────────────────────────

    /// <summary>Plan ids are a closed set in the product; anything else falls back to the id.</summary>
    private static string PlanName(string id) => id switch
    {
        "free"       => "Free",
        "basic"      => "Basic",
        "advanced"   => "Advanced",
        "pro"        => "Pro",
        "business"   => "Business",
        "enterprise" => "Enterprise",
        _            => char.ToUpperInvariant(id[0]) + id[1..].Replace('_', ' '),
    };

    private static string Limit(JsonElement row, string field) =>
        !row.TryGetProperty(field, out var v) || v.ValueKind is JsonValueKind.Null
            ? "∞"
            : v.ToString();

    private static string Flag(JsonElement row, string field) =>
        row.TryGetProperty(field, out var v) && v.ValueKind is JsonValueKind.True ? "✓" : "—";

    private static string Money(JsonElement row, string field, string custom)
    {
        if (!row.TryGetProperty(field, out var v) || v.ValueKind is JsonValueKind.Null) return custom;
        var d = v.ValueKind == JsonValueKind.Number ? v.GetDecimal() : decimal.Parse(v.ToString());
        return d == decimal.Truncate(d) ? $"${d:0}" : $"${d:0.00}";
    }

    private static bool Active(JsonElement row) =>
        !row.TryGetProperty("is_active", out var v) || v.ValueKind is not JsonValueKind.False;

    private static int Sort(JsonElement row) =>
        row.TryGetProperty("sort", out var v) && v.TryGetInt32(out var n) ? n : 0;

    internal static string BuildBlock(List<JsonElement> plans, List<JsonElement> rents)
    {
        var sb = new StringBuilder();
        sb.AppendLine(Begin + " — generated from the plans table; edits between the markers are overwritten -->");
        sb.AppendLine("| Plan | Per month | Phones | Bots (agents) | Schedules | API | Parallel executions | Monitoring |");
        sb.AppendLine("|---|---|---|---|---|---|---|---|");

        foreach (var p in plans.Where(Active).OrderBy(Sort))
        {
            var id = p.TryGetProperty("id", out var i) ? i.GetString() ?? "" : "";
            if (id.Length == 0) continue;
            sb.AppendLine($"| **{PlanName(id)}** | {Money(p, "price", "Custom")} | {Limit(p, "phones")} " +
                          $"| {Limit(p, "bots")} | {Limit(p, "schedules")} | {Flag(p, "api")} " +
                          $"| {Flag(p, "load_test")} | {Flag(p, "monitoring")} |");
        }

        var hours = rents.Where(Active)
                         .OrderBy(r => r.TryGetProperty("hours", out var h) && h.TryGetInt32(out var n) ? n : 0)
                         .ToList();
        if (hours.Count > 0)
        {
            sb.AppendLine();
            sb.AppendLine("### Renting a phone, by the hour");
            sb.AppendLine();
            sb.AppendLine("| Length | Price |");
            sb.AppendLine("|---|---|");
            foreach (var r in hours)
            {
                var n = r.TryGetProperty("hours", out var h) && h.TryGetInt32(out var x) ? x : 0;
                var price = Money(r, "price", "—");
                if (price == "$0") price = "Free";
                sb.AppendLine($"| {n} {(n == 1 ? "hour" : "hours")} | {price} |");
            }
        }

        sb.AppendLine();
        sb.AppendLine($"*Last updated {DateTime.UtcNow:yyyy-MM-dd}.*");
        sb.Append(End);
        return sb.ToString();
    }

    internal static bool TryReplaceBlock(string doc, string block, out string updated, out string why)
    {
        updated = doc;
        var a = doc.IndexOf(Begin, StringComparison.Ordinal);
        var b = doc.IndexOf(End, StringComparison.Ordinal);
        if (a < 0 || b < 0) { why = "the plans:begin / plans:end markers are missing"; return false; }
        if (b < a)          { why = "plans:end comes before plans:begin";              return false; }

        updated = doc[..a] + block + doc[(b + End.Length)..];
        why = "";
        return true;
    }

    // ── plumbing ─────────────────────────────────────────────────────────────

    private async Task<List<JsonElement>> ReadRowsAsync(string fn, CancellationToken ct)
    {
        var el = SupabaseRpc.Unwrap(await _rpc.CallAsync(fn, new { }, ct));
        // the admin RPCs answer { items: [...] }
        if (el.ValueKind == JsonValueKind.Object && el.TryGetProperty("items", out var items))
            el = items;
        return el.ValueKind == JsonValueKind.Array
            ? el.EnumerateArray().Select(x => x.Clone()).ToList()
            : new List<JsonElement>();
    }

    private static string Trim(string s) => s.Length <= 300 ? s : s[..300] + "…";

    private sealed class ContentsResponse
    {
        [JsonPropertyName("content")] public string? Content { get; set; }
        [JsonPropertyName("sha")]     public string? Sha     { get; set; }
    }
}
