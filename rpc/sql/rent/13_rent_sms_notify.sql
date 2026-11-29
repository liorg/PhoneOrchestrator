-- ════════════════════════════════════════════════════════════════════════════
-- 13_rent_sms_notify.sql — SMS מהטלפון המושכר ללקוח (users.mobile), באנגלית
--
--   השכרה התחילה  → "the phone is rented to you, thank you, time left …" + URL
--   השכרה הסתיימה → "we're done here, thank you …" + URL
--
--   notify_outbox            תור יוצא. נכתב מ-trigger על rent — כל מסלול (RentDevice.py,
--                            rpc_rent_sweep, ניתוק מהמסך) מכוסה בלי לגעת בפונקציות הקיימות
--   rpc_notify_claim         phone-hub (POST /api/hub/notify/claim): עבודות ל-serials שמחוברים
--   rpc_notify_result        phone-hub: sent / failed (אחרי ש-SmsAgent דיווח)
--   bot_config notify.*      טקסטים, URL-ים, הפעלה. שינוי = update, בלי deploy
--
-- הודעה נשלחת מה-SIM של הטלפון המושכר עצמו (phones.sim_id → sim → device.serial).
-- כשל ב-trigger לא מפיל השכרה: exception → warning בלבד.
-- notify.rent_sms.enabled = false כברירת מחדל: מדליקים אחרי ש-SmsAgent עם SEND מותקן.
-- ════════════════════════════════════════════════════════════════════════════

create table if not exists notify_outbox (
  id             uuid primary key default gen_random_uuid(),
  created_at     timestamptz not null default now(),
  channel        text not null default 'sms',
  kind           text not null,                 -- rent_start | rent_end
  dedupe_key     text unique,                   -- rent_start:<rent_id> — פעם אחת לכל השכרה
  rent_id        uuid,
  user_id        uuid,
  phone_id       uuid,
  sim_id         uuid,                          -- ה-SIM ששולח
  to_number      text,
  body           text not null,
  status         text not null default 'pending', -- pending | claimed | sent | failed | expired | skipped
  attempts       int  not null default 0,
  max_attempts   int  not null default 3,
  not_before     timestamptz not null default now(),
  expires_at     timestamptz not null,
  claimed_at     timestamptz,
  claimed_by     text,
  sent_at        timestamptz,
  error          text
);

create index if not exists notify_outbox_pending_idx on notify_outbox (status, not_before) where status in ('pending', 'claimed');
create index if not exists notify_outbox_created_idx on notify_outbox (created_at desc);

alter table notify_outbox enable row level security;   -- service_role בלבד


insert into bot_config (key, value, description) values
  ('notify.rent_sms.enabled', 'false',
   'notify: SMS from the rented phone to the customer at rent start/end (true/false)'),
  ('notify.brand', 'Grossman.Bot',
   'notify: brand name in customer messages ({brand})'),
  ('notify.rent_start.url', 'https://grossman.bot',
   'notify: landing URL in the rent-start SMS ({url})'),
  ('notify.rent_end.url', 'https://grossman.bot',
   'notify: landing URL in the rent-end SMS ({url})'),
  ('notify.rent_start.sms',
   'Hi {name}! This phone ({number}) is now rented to you. Thank you for choosing {brand}. Time left: {remaining} (until {end}). {url}',
   'notify: rent-start SMS. {name} {number} {brand} {remaining} {end} {url}'),
  ('notify.rent_end.sms',
   'Your rental of {number} has ended - we are done here. Thank you for choosing {brand}! {url}',
   'notify: rent-end SMS. {name} {number} {brand} {end} {url}'),
  ('notify.sms.ttl_min', '60',
   'notify: an SMS not sent within this many minutes expires (stale "time left")'),
  ('notify.sms.claim_timeout_sec', '180',
   'notify: a claimed SMS with no result after this many seconds is retried')
on conflict (key) do nothing;


create or replace function _notify_cfg(p_key text, p_default text)
returns text language sql stable as $$
  select coalesce((select nullif(value, '') from bot_config where key = p_key), p_default);
$$;


-- 2d 4h · 5h 30m · 45m · less than a minute
create or replace function _notify_duration(p interval)
returns text language plpgsql immutable as $$
declare
  s bigint := greatest(0, floor(extract(epoch from p))::bigint);
  d bigint := s / 86400;
  h bigint := (s % 86400) / 3600;
  m bigint := (s % 3600) / 60;
begin
  if d > 0 then return d || 'd' || case when h > 0 then ' ' || h || 'h' else '' end; end if;
  if h > 0 then return h || 'h' || case when m > 0 then ' ' || m || 'm' else '' end; end if;
  if m > 0 then return m || 'm'; end if;
  return 'less than a minute';
end;
$$;


-- בונה את הטקסט ומכניס לתור. dedupe_key → השכרה אחת = הודעה אחת לכל סוג.
create or replace function _notify_rent_sms(p_rent rent, p_kind text)
returns void
language plpgsql
as $$
declare
  v_user   record;
  v_phone  record;
  v_tz     text;
  v_mobile text;
  v_body   text;
  v_ttl    int := _notify_cfg('notify.sms.ttl_min', '60')::int;
  v_status text := 'pending';
  v_error  text;
begin
  if _notify_cfg('notify.rent_sms.enabled', 'false') <> 'true' then
    return;
  end if;

  select u.name, u.mobile, u.timezone into v_user from users u where u.id = p_rent.user_id;
  select p.number, p.sim_id into v_phone from phones p where p.id = p_rent.phone_id;

  v_tz := coalesce(nullif(v_user.timezone, ''), 'Asia/Jerusalem');
  if not exists (select 1 from pg_timezone_names where name = v_tz) then v_tz := 'Asia/Jerusalem'; end if;

  -- +972… כמו המספר בטלפון. ריק / קצר → skipped (נראה בטבלה, לא נשלח)
  v_mobile := regexp_replace(coalesce(v_user.mobile, ''), '[^0-9+]', '', 'g');
  if v_mobile like '00%' then v_mobile := '+' || substr(v_mobile, 3);
  elsif v_mobile like '0%' then v_mobile := '+972' || substr(v_mobile, 2);
  elsif v_mobile <> '' and v_mobile not like '+%' then v_mobile := '+' || v_mobile;
  end if;

  if length(regexp_replace(v_mobile, '\D', '', 'g')) < 9 then
    v_status := 'skipped'; v_error := 'customer has no mobile (users.mobile)';
  elsif v_phone.sim_id is null then
    v_status := 'skipped'; v_error := 'rented phone has no sim_id';
  elsif regexp_replace(v_mobile, '\D', '', 'g') = regexp_replace(coalesce(v_phone.number, ''), '\D', '', 'g') then
    v_status := 'skipped'; v_error := 'customer mobile is the rented number itself';
  end if;

  v_body := _notify_cfg('notify.' || p_kind || '.sms', '');
  v_body := replace(v_body, '{name}',      coalesce(nullif(split_part(coalesce(v_user.name, ''), ' ', 1), ''), 'there'));
  v_body := replace(v_body, '{number}',    coalesce(v_phone.number, ''));
  v_body := replace(v_body, '{brand}',     _notify_cfg('notify.brand', 'Grossman.Bot'));
  v_body := replace(v_body, '{remaining}', _notify_duration(p_rent.end_time - now()));
  v_body := replace(v_body, '{end}',       to_char(p_rent.end_time at time zone v_tz, 'Mon DD HH24:MI'));
  v_body := replace(v_body, '{url}',       _notify_cfg('notify.' || p_kind || '.url', ''));
  v_body := btrim(regexp_replace(v_body, '\s+', ' ', 'g'));

  insert into notify_outbox (kind, dedupe_key, rent_id, user_id, phone_id, sim_id, to_number, body,
                             status, error, expires_at)
  values (p_kind, p_kind || ':' || p_rent.id, p_rent.id, p_rent.user_id, p_rent.phone_id, v_phone.sim_id,
          nullif(v_mobile, ''), v_body, v_status, v_error,
          case when p_kind = 'rent_start' then least(p_rent.end_time, now() + make_interval(mins => v_ttl))
               else now() + make_interval(mins => v_ttl) end)
  on conflict (dedupe_key) do nothing;
end;
$$;


create or replace function _trg_rent_sms_notify()
returns trigger
language plpgsql
as $$
begin
  begin
    if tg_op = 'INSERT' and new.status = 'rent' then
      perform _notify_rent_sms(new, 'rent_start');
    elsif tg_op = 'UPDATE' and old.status = 'rent' and new.status is distinct from 'rent' then
      perform _notify_rent_sms(new, 'rent_end');
    end if;
  exception when others then
    raise warning '_trg_rent_sms_notify rent=% failed: %', new.id, sqlerrm;
  end;
  return new;
end;
$$;

drop trigger if exists rent_sms_notify on rent;
create trigger rent_sms_notify
  after insert or update of status on rent
  for each row execute function _trg_rent_sms_notify();


-- phone-hub: עבודות SMS ל-SIM-ים שבמכשירים המחוברים אליו
create or replace function rpc_notify_claim(p_serials text[], p_update_from text default null, p_limit int default 5)
returns jsonb
language plpgsql
as $$
declare
  v_timeout int := _notify_cfg('notify.sms.claim_timeout_sec', '180')::int;
  v_jobs    jsonb := '[]'::jsonb;
  r         record;
begin
  -- פג תוקף לפני שנשלח
  update notify_outbox set status = 'expired', error = coalesce(error, 'not sent before expires_at')
   where status in ('pending', 'claimed') and expires_at <= now();

  -- נלקח ולא דווח (hub נפל / SmsAgent לא ענה) → ניסיון נוסף או כישלון
  update notify_outbox
     set status = case when attempts >= max_attempts then 'failed' else 'pending' end,
         error  = 'no result from hub within ' || v_timeout || 's'
   where status = 'claimed' and claimed_at < now() - make_interval(secs => v_timeout);

  for r in
    select o.id, d.device_id as serial, s.slot, s.subscription_id, o.to_number, o.body, o.kind
      from notify_outbox o
      join sim s    on s.id = o.sim_id
      join device d on d.id = s.device_id
     where o.status = 'pending' and o.channel = 'sms'
       and o.not_before <= now() and o.expires_at > now()
       and d.device_id = any(coalesce(p_serials, '{}'))
     order by o.created_at
     limit greatest(1, least(coalesce(p_limit, 5), 20))
     for update of o skip locked
  loop
    update notify_outbox
       set status = 'claimed', claimed_at = now(), claimed_by = p_update_from, attempts = attempts + 1
     where id = r.id;
    v_jobs := v_jobs || jsonb_build_object('id', r.id, 'serial', r.serial, 'slot', r.slot,
                                           'subscription_id', r.subscription_id, 'to', r.to_number,
                                           'body', r.body, 'kind', r.kind);
  end loop;

  return v_jobs;
end;
$$;


-- phone-hub: התוצאה מ-SmsAgent. כפול / מאוחר (כבר sent) → ok, בלי שינוי
create or replace function rpc_notify_result(p_id uuid, p_ok boolean, p_error text default null)
returns jsonb
language plpgsql
as $$
declare
  v notify_outbox;
begin
  select * into v from notify_outbox where id = p_id for update;
  if v.id is null then
    return jsonb_build_object('ok', false, 'reason', 'not_found');
  end if;
  if v.status in ('sent', 'expired', 'skipped') then
    return jsonb_build_object('ok', true, 'status', v.status, 'note', 'already final');
  end if;

  if p_ok then
    update notify_outbox set status = 'sent', sent_at = now(), error = null where id = p_id;
    return jsonb_build_object('ok', true, 'status', 'sent');
  end if;

  update notify_outbox
     set status     = case when attempts >= max_attempts then 'failed' else 'pending' end,
         not_before = now() + make_interval(secs => 30 * attempts),
         error      = left(coalesce(p_error, 'failed'), 1000)
   where id = p_id
  returning * into v;
  return jsonb_build_object('ok', true, 'status', v.status);
end;
$$;


do $$
declare f text;
begin
  foreach f in array array[
    'rpc_notify_claim(text[],text,int)',
    'rpc_notify_result(uuid,boolean,text)'
  ] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;
