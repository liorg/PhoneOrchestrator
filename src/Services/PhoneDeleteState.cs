namespace PhoneOrchestrator.Services;

/// <summary>What PhoneDeletionSweeper did lately — shown on /deletions.html (GET /api/admin/phone-deletions/sweeper).</summary>
public sealed class PhoneDeleteState
{
    private readonly object _gate = new();
    private readonly LinkedList<PhoneDeleteEvent> _events = new();
    private const int Keep = 100;

    public bool      Enabled      { get; set; }
    public DateTime? LastSweepUtc { get; private set; }
    public string?   LastError    { get; set; }
    public long      SweepCount   { get; private set; }

    public void CompleteSweep()
    {
        lock (_gate) { LastSweepUtc = DateTime.UtcNow; SweepCount++; }
    }

    public void Record(PhoneDeleteEvent e)
    {
        lock (_gate)
        {
            _events.AddFirst(e);
            while (_events.Count > Keep) _events.RemoveLast();
        }
    }

    public List<PhoneDeleteEvent> Recent()
    {
        lock (_gate) return _events.ToList();
    }
}

public sealed record PhoneDeleteEvent(
    DateTime AtUtc,
    string   Step,        // container · data
    string   PhoneId,
    string?  Number,
    string?  Host,
    bool     Ok,
    string?  Status,      // done · skipped · retry · failed
    string?  Detail);
