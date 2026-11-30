/* Phone deletions (phone_deletion) + PhoneDeletionSweeper state. Auto-refresh every 10s. */

const REFRESH_MS = 10000;
const state = { page: 1, status: 'open' };

const STEP = {
  pending: ['warn', 'ממתין'],
  running: ['warn', 'רץ'],
  retry:   ['bad',  'ינסה שוב'],
  done:    ['ok',   'בוצע'],
  skipped: ['ok',   'דולג'],
  failed:  ['bad',  'נכשל']
};
const ROW = {
  pending:  ['warn', 'בהמתנה'],
  running:  ['warn', 'במחיקה'],
  done:     ['ok',   'נמחק'],
  failed:   ['bad',  'נכשל'],
  canceled: ['ok',   'בוטל']
};

const tag = (map, v) => {
  const [tone, label] = map[v] || ['warn', v || '—'];
  return `<span class="tag tag--${tone}">${esc(label)}</span>`;
};

function left(iso) {
  const ms = new Date(iso).getTime() - Date.now();
  if (ms <= 0) return '';
  const m = Math.floor(ms / 60000), s = Math.floor((ms % 60000) / 1000);
  return `<span class="hint" dir="ltr">${m}:${String(s).padStart(2, '0')}</span>`;
}

function stepCell(d, step) {
  const st = d[`${step}_status`];
  const att = d[`${step}_attempts`];
  const err = d[`${step}_error`];
  return `${tag(STEP, st)}${att ? ` <span class="hint">×${att}</span>` : ''}
    ${err ? `<div class="hint bad-t" style="white-space:normal;max-width:260px" title="${esc(err)}">${esc(err.slice(0, 140))}</div>` : ''}`;
}

function row(d) {
  const canRetry = d.status === 'failed' || d.status === 'running';
  const canNow = d.status === 'pending';
  return `<tr>
    <td dir="ltr">${cell(d.number)}<div class="hint"><code>${esc(String(d.phone_id).slice(0, 8))}</code> · ${esc(d.provider || '')}</div></td>
    <td>${cell(d.email)}</td>
    <td>${when(d.requested_at)}</td>
    <td>${when(d.delete_at)} ${d.status === 'pending' ? left(d.delete_at) : ''}</td>
    <td>${tag(ROW, d.status)}${d.status !== 'done' && !d.phone_exists ? '<div class="hint">אין שורת טלפון</div>' : ''}</td>
    <td>${stepCell(d, 'container')}</td>
    <td>${stepCell(d, 'worker')}</td>
    <td>${stepCell(d, 'data')}</td>
    <td>${when(d.finished_at || d.canceled_at)}</td>
    <td class="inline">
      ${canRetry ? `<button class="back" data-retry="${d.id}">נסה שוב</button>` : ''}
      ${canNow ? `<button class="back" data-now="${d.id}">מחק עכשיו</button>` : ''}
      <button class="back" data-raw="${d.id}">פרטים</button>
    </td>
  </tr>
  <tr class="raw" id="raw-${d.id}" hidden><td colspan="10"><pre class="hint" style="white-space:pre-wrap;direction:ltr;text-align:left">${esc(JSON.stringify(d.result || {}, null, 2))}</pre></td></tr>`;
}

const open = new Set();

async function load() {
  try {
    const qs = new URLSearchParams({ page: state.page, status: state.status });
    if ($('q').value.trim()) qs.set('q', $('q').value.trim());
    const d = await get('/api/admin/phone-deletions?' + qs);
    $('list').innerHTML = d.items.length ? `
      <div class="wrap"><table class="tbl">
        <thead><tr><th>טלפון</th><th>לקוח</th><th>התבקש</th><th>מחיקה ב-</th><th>סטטוס</th>
          <th>קונטיינר</th><th>Worker</th><th>נתונים</th><th>הסתיים</th><th></th></tr></thead>
        <tbody>${d.items.map(row).join('')}</tbody>
      </table></div>`
      : '<p class="empty">אין מחיקות תואמות.</p>';
    pager('pager', d.page, d.pages, d.total, (n) => { state.page = n; load(); });

    document.querySelectorAll('[data-retry]').forEach((b) => { b.onclick = () => act(b.dataset.retry, 'retry', 'נשלח לניסיון חוזר'); });
    document.querySelectorAll('[data-now]').forEach((b) => { b.onclick = () => act(b.dataset.now, 'now', 'המחיקה מתחילה'); });
    document.querySelectorAll('[data-raw]').forEach((b) => {
      const id = b.dataset.raw;
      if (open.has(id)) $('raw-' + id).hidden = false;
      b.onclick = () => {
        const r = $('raw-' + id);
        r.hidden = !r.hidden;
        if (r.hidden) open.delete(id); else open.add(id);
      };
    });
    clearFail();
  } catch (e) {
    if (e.message !== 'unauthenticated') fail('טעינת המחיקות נכשלה: ' + e.message);
  }
}

async function act(id, what, ok) {
  if (what === 'now' && !confirm('לדלג על חלון ההמתנה ולמחוק עכשיו? הלקוח לא יוכל לבטל.')) return;
  try {
    const r = await api('POST', `/api/admin/phone-deletions/${id}/${what}`);
    if (r && r.ok === false) { fail(`לא בוצע: ${r.reason || ''} ${r.status || ''}`); return; }
    note(ok);
    load();
  } catch (e) {
    if (e.message !== 'unauthenticated') fail('הפעולה נכשלה: ' + e.message);
  }
}

async function loadSweeper() {
  try {
    const s = await get('/api/admin/phone-deletions/sweeper');
    const ev = (s.events || []).slice(0, 30);
    $('sweeper').innerHTML = `
      <div class="grid2">
        <div class="box"><h3>מצב</h3><div class="big">${s.enabled ? '<span class="ok-t">פעיל</span>' : '<span class="bad-t">כבוי</span>'}</div>
          <div class="hint">כל ${s.seconds}s · Manager :${s.agentPort} · force מניסיון ${s.forceAfterAttempts || '—'}</div></div>
        <div class="box"><h3>סבב אחרון</h3><div class="big">${when(s.lastSweepUtc)}</div>
          <div class="hint">${s.sweepCount} סבבים</div></div>
        <div class="box"><h3>שגיאה אחרונה</h3><div class="${s.lastError ? 'bad-t' : ''}">${cell(s.lastError)}</div></div>
      </div>
      ${ev.length ? `<div class="wrap"><table class="tbl">
        <thead><tr><th>מתי</th><th>שלב</th><th>טלפון</th><th>Host</th><th>תוצאה</th><th>פירוט</th></tr></thead>
        <tbody>${ev.map((e) => `<tr>
          <td>${when(e.atUtc)}</td>
          <td>${esc(e.step)}</td>
          <td dir="ltr">${cell(e.number)}</td>
          <td>${cell(e.host)}</td>
          <td>${tag(STEP, e.status)}</td>
          <td class="hint" style="white-space:normal;max-width:420px">${cell(e.detail)}</td>
        </tr>`).join('')}</tbody>
      </table></div>` : '<p class="empty">אין פעולות מאז עליית השירות.</p>'}`;
  } catch (e) {
    if (e.message !== 'unauthenticated') $('sweeper').innerHTML = `<p class="bad-t">${esc(e.message)}</p>`;
  }
}

document.querySelectorAll('.chip').forEach((chip) => {
  chip.addEventListener('click', () => {
    document.querySelectorAll('.chip').forEach((c) => c.setAttribute('aria-current', 'false'));
    chip.setAttribute('aria-current', 'true');
    state.status = chip.dataset.status;
    state.page = 1;
    load();
  });
});
$('q').addEventListener('input', debounce(() => { state.page = 1; load(); }));

load();
loadSweeper();
setInterval(() => { if (!document.hidden) { load(); loadSweeper(); } }, REFRESH_MS);
