-- ════════════════════════════════════════════════════════════════════════════
-- 40_phone_delete.sql — deleting a phone in stages (idempotent, safe to run again)
--
--   DELETE /api/phones/{id}  → rpc_phone_delete_request
--       phones.status = 'deleting' + a phone_deletion row, delete_at = now() + phone.delete_grace_min
--       (the customer exports the scenarios in that window; rpc_phone_delete_cancel undoes it)
--
--   delete_at passed → status = running, three steps:
--       container  PhoneOrchestrator  (PhoneDeletionSweeper → Manager POST /api/phones/{id}/destroy)
--       worker     provisioner        (docker service rm worker-…)
--       data       PhoneOrchestrator  (rpc_phone_delete_run_data, after container + worker)
--                  every table linked to the phone is wiped except mailboxes (detached, kept),
--                  then phones.status = 'deleted' and the phones row is deleted.
--
--   Step status: pending → running → done | skipped, or retry (try again after phone.delete_retry_sec)
--                → failed after phone.delete_max_attempts (row status = failed; Orchestrator → מחיקות → retry)
--
-- bot_config:
--   phone.delete_grace_min     10   minutes until deletion starts
--   phone.delete_max_attempts  10   per step
--   phone.delete_retry_sec     60   wait before a failed step is tried again
--   phone.delete_keep_tables   ''   comma list of extra tables (public.<name>) never wiped
-- ════════════════════════════════════════════════════════════════════════════

-- ── table ───────────────────────────────────────────────────────────────────
-- phone_id without a FK on purpose: the row stays as history after the phone is gone.
create table if not exists public.phone_deletion (
    id                 uuid primary key default gen_random_uuid(),
    phone_id           uuid not null,
    user_id            uuid not null,
    number             text,
    provider           text,
    host_id            uuid,
    prev_status        text,
    requested_at       timestamptz not null default now(),
    delete_at          timestamptz not null,
    status             text not null default 'pending',
    container_status   text not null default 'pending',
    data_status        text not null default 'pending',
    worker_status      text not null default 'pending',
    container_attempts int  not null default 0,
    data_attempts      int  not null default 0,
    worker_attempts    int  not null default 0,
    container_error    text,
    data_error         text,
    worker_error       text,
    container_at       timestamptz,
    data_at            timestamptz,
    worker_at          timestamptz,
    container_lease    timestamptz,
    data_lease         timestamptz,
    worker_lease       timestamptz,
    result             jsonb not null default '{}'::jsonb,
    started_at         timestamptz,
    finished_at        timestamptz,
    canceled_at        timestamptz,
    updated_at         timestamptz not null default now(),
    constraint phone_deletion_status_chk
        check (status in ('pending','running','done','failed','canceled')),
    constraint phone_deletion_steps_chk
        check (container_status in ('pending','running','retry','done','skipped','failed')
           and data_status      in ('pending','running','retry','done','skipped','failed')
           and worker_status    in ('pending','running','retry','done','skipped','failed'))
);

-- one open deletion per phone
create unique index if not exists phone_deletion_open_uq
    on public.phone_deletion (phone_id) where status in ('pending','running');
create index if not exists phone_deletion_status_idx
    on public.phone_deletion (status, delete_at);
create index if not exists phone_deletion_user_idx
    on public.phone_deletion (user_id, requested_at desc);

alter table public.phone_deletion enable row level security;   -- service role only

insert into public.bot_config (key, value, description) values
    ('phone.delete_grace_min',    '10', 'Minutes from "delete phone" until deletion starts (cooldown). Meanwhile the phone is deleting: the customer can export scenarios or cancel, and it still counts in the plan''s phones quota until its row is deleted.'),
    ('phone.delete_max_attempts', '10', 'Phone deletion: attempts per step (container / worker / data) before the deletion is marked failed (Orchestrator → מחיקות → retry).'),
    ('phone.delete_retry_sec',    '60', 'Phone deletion: seconds before a failed step is tried again.'),
    ('phone.delete_keep_tables',  '',   'Phone deletion: comma list of extra tables never wiped (mailboxes is always kept). A kept table must allow null on its phone FK.')
on conflict (key) do nothing;

-- descriptions only where none is written yet (an earlier run inserted the keys without one)
update public.bot_config c set description = d.txt
  from (values
    ('phone.delete_grace_min',    'Minutes from "delete phone" until deletion starts (cooldown). Meanwhile the phone is deleting: the customer can export scenarios or cancel, and it still counts in the plan''s phones quota until its row is deleted.'),
    ('phone.delete_max_attempts', 'Phone deletion: attempts per step (container / worker / data) before the deletion is marked failed (Orchestrator → מחיקות → retry).'),
    ('phone.delete_retry_sec',    'Phone deletion: seconds before a failed step is tried again.'),
    ('phone.delete_keep_tables',  'Phone deletion: comma list of extra tables never wiped (mailboxes is always kept). A kept table must allow null on its phone FK.')
  ) as d(k, txt)
 where c.key = d.k and coalesce(c.description, '') = '';

-- mailboxes stay after the phone is deleted, so mailboxes.phone_id must allow null
do $$
begin
    if exists (select 1 from information_schema.columns
               where table_schema = 'public' and table_name = 'mailboxes'
                 and column_name = 'phone_id' and is_nullable = 'NO') then
        execute 'alter table public.mailboxes alter column phone_id drop not null';
    end if;
end $$;


-- ── helpers ─────────────────────────────────────────────────────────────────
create or replace function public._pd_cfg(p_key text, p_default text)
returns text language sql stable as $$
    select coalesce(
        (select nullif(trim(both '"' from value::text), '') from public.bot_config where key = p_key limit 1),
        p_default);
$$;

create or replace function public._pd_merge(a jsonb, b jsonb)
returns jsonb language sql immutable as $$
    select coalesce(jsonb_object_agg(k, n), '{}'::jsonb)
    from (select k, sum(v::bigint) as n
          from (select key as k, value::text as v from jsonb_each(coalesce(a, '{}'::jsonb))
                union all
                select key, value::text from jsonb_each(coalesce(b, '{}'::jsonb))) x
          group by k) y;
$$;

-- tables never wiped: phone_deletion, mailboxes (detached instead), + bot_config phone.delete_keep_tables
create or replace function public._pd_skip()
returns regclass[] language plpgsql stable as $$
declare
    out regclass[] := array[]::regclass[];
    t   text;
begin
    foreach t in array array['public.phone_deletion', 'public.mailboxes']
                     || string_to_array(public._pd_cfg('phone.delete_keep_tables', ''), ',')
    loop
        t := trim(t);
        if t = '' then continue; end if;
        if position('.' in t) = 0 then t := 'public.' || t; end if;
        if to_regclass(t) is not null then out := out || to_regclass(t); end if;
    end loop;
    return out;
end $$;

-- column type as written in a cast, e.g. uuid / character varying(50)
create or replace function public._pd_coltype(p_tbl regclass, p_col text)
returns text language sql stable as $$
    select format_type(a.atttypid, a.atttypmod)
    from pg_attribute a
    where a.attrelid = p_tbl and a.attname = p_col and not a.attisdropped;
$$;

-- a row referencing one that is being deleted, in a skipped table → its FK column is set to null
create or replace function public._pd_detach(p_tbl regclass, p_col text, p_ids text[])
returns void language plpgsql as $$
declare
    nn boolean;
begin
    select a.attnotnull into nn from pg_attribute a
    where a.attrelid = p_tbl and a.attname = p_col and not a.attisdropped;
    if nn then
        raise exception 'phone delete: %.% is NOT NULL and the table is kept — allow null on it or remove it from phone.delete_keep_tables', p_tbl, p_col;
    end if;

    if exists (select 1 from pg_attribute a where a.attrelid = p_tbl and a.attname = 'is_active' and not a.attisdropped) then
        execute format('update %s set %I = null, is_active = false where %I = any($1::%s[])',
                       p_tbl, p_col, p_col, public._pd_coltype(p_tbl, p_col)) using p_ids;
    else
        execute format('update %s set %I = null where %I = any($1::%s[])',
                       p_tbl, p_col, p_col, public._pd_coltype(p_tbl, p_col)) using p_ids;
    end if;
end $$;

-- Deletes rows of p_tbl where p_col = any(p_ids), children first (by FK), whatever the FK action.
-- Returns {"public.table": rows, ...}.
create or replace function public._pd_delete(
    p_tbl   regclass,
    p_col   text,
    p_ids   text[],
    p_depth int,
    p_stack regclass[],
    p_skip  regclass[])
returns jsonb language plpgsql as $$
declare
    counts  jsonb := '{}'::jsonb;
    coltype text  := public._pd_coltype(p_tbl, p_col);
    pk_name text;
    pk_num  smallint;
    pk_type text;
    pk_ids  text[];
    fk      record;
    n       bigint;
begin
    if p_ids is null or cardinality(p_ids) = 0 then
        return counts;
    end if;

    -- single-column primary key → children can be found
    select a.attname, a.attnum, format_type(a.atttypid, a.atttypmod)
      into pk_name, pk_num, pk_type
    from pg_constraint c
    join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
    where c.conrelid = p_tbl and c.contype = 'p' and array_length(c.conkey, 1) = 1;

    if pk_name is not null then
        if pk_name = p_col then
            pk_ids := p_ids;
        else
            execute format('select array_agg(%I::text) from %s where %I = any($1::%s[])',
                           pk_name, p_tbl, p_col, coltype)
               into pk_ids using p_ids;
        end if;

        if pk_ids is not null and cardinality(pk_ids) > 0 then
            for fk in
                select c.conrelid::regclass as child, a.attname as ccol, a.attnotnull as notnull, c.confdeltype
                from pg_constraint c
                join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
                where c.contype = 'f' and c.confrelid = p_tbl
                  and array_length(c.conkey, 1) = 1 and c.confkey[1] = pk_num
            loop
                if fk.child = any(p_skip) then
                    perform public._pd_detach(fk.child, fk.ccol, pk_ids);
                    continue;
                end if;
                if fk.confdeltype in ('n', 'd') then
                    continue;                       -- ON DELETE SET NULL / DEFAULT: Postgres handles it
                end if;
                if (fk.child = p_tbl or fk.child = any(p_stack)) and not fk.notnull then
                    execute format('update %s set %I = null where %I = any($1::%s[])',
                                   fk.child, fk.ccol, fk.ccol, pk_type) using pk_ids;
                    continue;                       -- cycle: break it with null
                end if;
                if p_depth >= 12 then
                    raise exception 'phone delete: FK depth limit reached at %.%', fk.child, fk.ccol;
                end if;
                counts := public._pd_merge(counts,
                    public._pd_delete(fk.child, fk.ccol, pk_ids, p_depth + 1, p_stack || p_tbl, p_skip));
            end loop;
        end if;
    end if;

    execute format('delete from %s where %I = any($1::%s[])', p_tbl, p_col, coltype) using p_ids;
    get diagnostics n = row_count;
    if n > 0 then
        counts := public._pd_merge(counts, jsonb_build_object(p_tbl::text, n));
    end if;
    return counts;
end $$;

-- Wipes everything linked to the phone and the phone itself. Mailboxes are detached and kept.
--   1. every public table with a phone_id column (uuid / text) and no FK to phones (logs, events …)
--   2. every FK child of phones, recursively (children first)
--   steps 1–2 run twice: deleting rows can fire triggers that write new rows for the phone
--   (contacts → contact_releases), and those must go before the phones row.
--   3. phones.status = 'deleted', then the phones row
create or replace function public._phone_delete_wipe(p_phone_id uuid)
returns jsonb language plpgsql as $$
declare
    skip   regclass[] := public._pd_skip();
    ids    text[]     := array[p_phone_id::text];
    counts jsonb      := '{}'::jsonb;
    t      record;
    pass   int;
begin
    -- deleting the phone's contacts must not send "bot slot released" (41_bot_release_notify.sql)
    perform set_config('app.phone_delete_wipe', '1', true);

    for pass in 1..2 loop
        for t in
            select c.oid::regclass as tbl
            from pg_class c
            join pg_namespace ns on ns.oid = c.relnamespace
            join pg_attribute a  on a.attrelid = c.oid and a.attname = 'phone_id' and not a.attisdropped
            where ns.nspname = 'public' and c.relkind in ('r', 'p')
              and c.oid <> 'public.phones'::regclass
              and c.oid <> all(skip)
              and (format_type(a.atttypid, a.atttypmod) in ('uuid', 'text')
                   or format_type(a.atttypid, a.atttypmod) like 'character varying%')
              and not exists (select 1 from pg_constraint fc
                              join pg_attribute fa on fa.attrelid = fc.conrelid and fa.attnum = fc.conkey[1]
                              where fc.contype = 'f' and fc.conrelid = c.oid
                                and fc.confrelid = 'public.phones'::regclass and fa.attname = 'phone_id')
            order by 1
        loop
            counts := public._pd_merge(counts, public._pd_delete(t.tbl, 'phone_id', ids, 0, array[]::regclass[], skip));
        end loop;

        for t in
            select c.conrelid::regclass as child, a.attname as ccol, c.confdeltype
            from pg_constraint c
            join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
            where c.contype = 'f' and c.confrelid = 'public.phones'::regclass
              and array_length(c.conkey, 1) = 1
              and c.conrelid <> 'public.phones'::regclass
            order by 1, 2
        loop
            if t.child = any(skip) then
                perform public._pd_detach(t.child, t.ccol, ids);
            elsif t.confdeltype not in ('n', 'd') then
                counts := public._pd_merge(counts,
                    public._pd_delete(t.child, t.ccol, ids, 1, array['public.phones'::regclass], skip));
            end if;
        end loop;
    end loop;

    update public.phones set status = 'deleted' where id = p_phone_id;
    counts := public._pd_merge(counts,
        public._pd_delete('public.phones'::regclass, 'id', ids, 0, array[]::regclass[], skip));

    perform set_config('app.phone_delete_wipe', '', true);
    return counts;
end $$;

-- ── notifications (English) ─────────────────────────────────────────────────
-- The plan of a user: user_plans, else bot_config plans.default_plan, else free (as rpc_plan_usage).
create or replace function public._user_plan(p_user_id uuid)
returns public.plans language plpgsql stable as $$
declare
    v public.plans%rowtype;
begin
    select p.* into v from public.user_plans u join public.plans p on p.id = u.plan_id where u.user_id = p_user_id;
    if not found then
        select * into v from public.plans
         where id = coalesce((select trim(both '"' from value::text) from public.bot_config
                               where key = 'plans.default_plan' limit 1), 'free');
        if not found then
            select * into v from public.plans where id = 'free';
        end if;
    end if;
    return v;
end $$;

-- One row in notifications (bell + NotificationMailer). Never raises: a notification must not
-- roll back the work that triggered it.
create or replace function public._notify_user(
    p_user_id uuid, p_phone_id uuid, p_title text, p_message text,
    p_level text, p_source text, p_extra jsonb default null)
returns void language plpgsql as $$
begin
    insert into public.notifications
        (id, user_id, phone_id, title, message, log_level, is_read, is_send, source, extra,
         created_at, updated_at, email_attempts)
    values
        (gen_random_uuid(), p_user_id, p_phone_id, p_title, p_message, p_level, false, false, p_source, p_extra,
         now(), now(), 0);
exception when others then
    raise warning '_notify_user(%, %) failed: %', p_user_id, p_source, sqlerrm;
end $$;

-- After the phone row is gone: how many personal phones the plan still allows.
drop function if exists public._phone_delete_notify(uuid, text);
-- p_bots_active / p_bots_cooling: the phone's bot slots, counted just before the wipe
create or replace function public._phone_delete_notify(
    p_user_id uuid, p_number text, p_bots_active int default 0, p_bots_cooling int default 0)
returns void language plpgsql as $$
declare
    v_plan     public.plans%rowtype := public._user_plan(p_user_id);
    v_used     int;
    v_deleting int;
    v_free     int;
    v_usage    text;
    v_bots     text;
begin
    select count(*), count(*) filter (where status = 'deleting')
      into v_used, v_deleting
      from public.phones where user_id = p_user_id and sim_id is null;

    if v_plan.phones is null then
        v_usage := format('Personal phones on your plan: %s in use (no limit).', v_used);
    else
        v_free  := greatest(0, v_plan.phones - v_used);
        v_usage := format('Personal phones on your plan: %s of %s in use, %s free.', v_used, v_plan.phones, v_free);
    end if;
    if v_deleting > 0 then
        v_usage := v_usage || format(' %s more %s still being deleted and will free up when done.',
                                     v_deleting, case when v_deleting = 1 then 'is' else 'are' end);
    end if;

    -- bots are a per-phone limit: the phone's slots (active + cooling) go with it
    v_bots := case
        when coalesce(p_bots_active, 0) + coalesce(p_bots_cooling, 0) = 0 then ''
        else format(' Its bot slots were released with it (%s active, %s cooling down).',
                    coalesce(p_bots_active, 0), coalesce(p_bots_cooling, 0))
    end;
    if v_plan.bots is not null then
        v_bots := v_bots || format(' Every personal phone on your plan has %s bot %s.',
                                   v_plan.bots, case when v_plan.bots = 1 then 'slot' else 'slots' end);
    end if;

    perform public._notify_user(
        p_user_id, null,
        'Phone deleted',
        format('Phone %s was deleted with its contacts, chats and scenarios. Its mail address is kept.%s %s',
               case when p_number ~ '^\+?[0-9]+$' then '+' || ltrim(p_number, '+') else coalesce(p_number, '') end,
               v_bots, v_usage),
        'info', 'phone_delete',
        jsonb_build_object('number', p_number, 'plan', v_plan.id, 'limit', v_plan.phones,
                           'used', v_used, 'free', v_free, 'deleting', v_deleting,
                           'bots_released_active', coalesce(p_bots_active, 0),
                           'bots_released_cooling', coalesce(p_bots_cooling, 0),
                           'bots_per_phone', v_plan.bots));
end $$;

-- pending rows whose grace window is over → running
create or replace function public._pd_promote()
returns void language sql as $$
    update public.phone_deletion
       set status = 'running', started_at = now(), updated_at = now()
     where status = 'pending' and delete_at <= now();
$$;

create or replace function public._pd_public(d public.phone_deletion)
returns jsonb language sql stable as $$
    select jsonb_build_object(
        'id', d.id, 'phone_id', d.phone_id, 'number', d.number, 'provider', d.provider,
        'status', d.status, 'requested_at', d.requested_at, 'delete_at', d.delete_at,
        'container_status', d.container_status, 'data_status', d.data_status, 'worker_status', d.worker_status,
        'container_error', d.container_error, 'data_error', d.data_error, 'worker_error', d.worker_error,
        'started_at', d.started_at, 'finished_at', d.finished_at, 'canceled_at', d.canceled_at,
        'grace_minutes', public._pd_cfg('phone.delete_grace_min', '10')::numeric);
$$;


-- ── phones.status guard ─────────────────────────────────────────────────────
-- The Manager / containers write phones.status (inactive, disconnected …). While a phone is
-- deleting nothing may take it out of that state except 'deleted' or a cancel (rpc_phone_delete_cancel).
create or replace function public.phones_deleting_guard()
returns trigger language plpgsql as $$
begin
    if old.status = 'deleting'
       and new.status is distinct from old.status
       and new.status is distinct from 'deleted'
       and coalesce(current_setting('app.phone_delete_cancel', true), '') <> '1' then
        new.status := old.status;
    end if;
    return new;
end $$;

drop trigger if exists phones_deleting_guard on public.phones;
create trigger phones_deleting_guard
    before update of status on public.phones
    for each row execute function public.phones_deleting_guard();


-- ── customer (backend, service role; ownership checked here too) ────────────

create or replace function public.rpc_phone_delete_request(p_phone_id uuid, p_user_id uuid)
returns jsonb language plpgsql as $$
declare
    ph    record;
    d     public.phone_deletion;
    grace numeric := public._pd_cfg('phone.delete_grace_min', '10')::numeric;
begin
    select id, user_id, number, provider, host_id, status, sim_id
      into ph from public.phones where id = p_phone_id for update;
    if not found or ph.user_id is distinct from p_user_id then
        return jsonb_build_object('ok', false, 'reason', 'not_found');
    end if;
    if ph.sim_id is not null then
        return jsonb_build_object('ok', false, 'reason', 'rented');
    end if;

    select * into d from public.phone_deletion
     where phone_id = p_phone_id and status in ('pending', 'running') limit 1;
    if found then
        return jsonb_build_object('ok', true, 'existing', true, 'deletion', public._pd_public(d));
    end if;

    insert into public.phone_deletion (phone_id, user_id, number, provider, host_id, prev_status, delete_at)
    values (ph.id, ph.user_id, ph.number, ph.provider, ph.host_id,
            case when ph.status = 'deleting' then 'active' else ph.status end,
            now() + make_interval(secs => grace * 60))
    returning * into d;

    update public.phones set status = 'deleting' where id = p_phone_id;

    return jsonb_build_object('ok', true, 'existing', false, 'deletion', public._pd_public(d));
end $$;

create or replace function public.rpc_phone_delete_cancel(p_phone_id uuid, p_user_id uuid)
returns jsonb language plpgsql as $$
declare
    d public.phone_deletion;
begin
    select * into d from public.phone_deletion
     where phone_id = p_phone_id and user_id = p_user_id and status in ('pending', 'running')
     for update;
    if not found then
        return jsonb_build_object('ok', false, 'reason', 'not_deleting');
    end if;
    if d.status <> 'pending' or d.delete_at <= now() then
        return jsonb_build_object('ok', false, 'reason', 'too_late');
    end if;

    update public.phone_deletion
       set status = 'canceled', canceled_at = now(), updated_at = now()
     where id = d.id;

    perform set_config('app.phone_delete_cancel', '1', true);
    update public.phones set status = coalesce(d.prev_status, 'active') where id = p_phone_id;
    perform set_config('app.phone_delete_cancel', '', true);

    return jsonb_build_object('ok', true, 'status', coalesce(d.prev_status, 'active'));
end $$;

-- latest deletion of the phone (any status), null when there is none
create or replace function public.rpc_phone_delete_get(p_phone_id uuid, p_user_id uuid)
returns jsonb language sql stable as $$
    select public._pd_public(d)
    from public.phone_deletion d
    where d.phone_id = p_phone_id and d.user_id = p_user_id
    order by d.requested_at desc
    limit 1;
$$;

-- open deletions of the user's phones — for GET /phones
create or replace function public.rpc_phone_delete_open(p_user_id uuid)
returns jsonb language sql stable as $$
    select coalesce(jsonb_agg(public._pd_public(d)), '[]'::jsonb)
    from public.phone_deletion d
    where d.user_id = p_user_id and d.status in ('pending', 'running', 'failed')
      and exists (select 1 from public.phones p where p.id = d.phone_id);
$$;


-- ── jobs ────────────────────────────────────────────────────────────────────

-- PhoneOrchestrator: container step. Returns the host to call (current host of the phone,
-- else the one it had when deletion was requested).
create or replace function public.rpc_phone_delete_claim_container(p_limit int default 5, p_lease_sec int default 180)
returns jsonb language plpgsql as $$
declare
    out jsonb;
begin
    perform public._pd_promote();

    with c as (
        select id from public.phone_deletion
         where status = 'running' and container_status in ('pending', 'retry')
           and (container_lease is null or container_lease < now())
         order by delete_at
         limit greatest(1, p_limit)
         for update skip locked
    ), u as (
        update public.phone_deletion d
           set container_status = 'running', container_attempts = d.container_attempts + 1,
               container_lease = now() + make_interval(secs => p_lease_sec), updated_at = now()
          from c where d.id = c.id
        returning d.*
    )
    select coalesce(jsonb_agg(jsonb_build_object(
               'id', u.id, 'phone_id', u.phone_id, 'number', u.number,
               'provider', coalesce(p.provider, u.provider),
               'attempt', u.container_attempts,
               'phone_exists', p.id is not null,
               'host_id', h.id, 'host_name', h.host_name, 'host_ip', h.ip_address)), '[]'::jsonb)
      into out
      from u
      left join public.phones p      on p.id = u.phone_id
      left join public.agent_hosts h on h.id = coalesce(p.host_id, u.host_id);
    return out;
end $$;

-- provisioner: worker step
create or replace function public.rpc_phone_delete_claim_worker(p_limit int default 10, p_lease_sec int default 120)
returns jsonb language plpgsql as $$
declare
    out jsonb;
begin
    perform public._pd_promote();

    with c as (
        select id from public.phone_deletion
         where status = 'running' and worker_status in ('pending', 'retry')
           and (worker_lease is null or worker_lease < now())
         order by delete_at
         limit greatest(1, p_limit)
         for update skip locked
    ), u as (
        update public.phone_deletion d
           set worker_status = 'running', worker_attempts = d.worker_attempts + 1,
               worker_lease = now() + make_interval(secs => p_lease_sec), updated_at = now()
          from c where d.id = c.id
        returning d.*
    )
    select coalesce(jsonb_agg(jsonb_build_object(
               'id', u.id, 'phone_id', u.phone_id, 'number', u.number, 'attempt', u.worker_attempts)), '[]'::jsonb)
      into out from u;
    return out;
end $$;

-- result of a container / worker step
create or replace function public.rpc_phone_delete_step(
    p_id      uuid,
    p_step    text,
    p_ok      boolean,
    p_error   text    default null,
    p_result  jsonb   default null,
    p_skipped boolean default false)
returns jsonb language plpgsql as $$
declare
    d        public.phone_deletion;
    attempts int;
    max_att  int := public._pd_cfg('phone.delete_max_attempts', '10')::int;
    retry    int := public._pd_cfg('phone.delete_retry_sec', '60')::int;
    st       text;
begin
    if p_step not in ('container', 'worker') then
        raise exception 'rpc_phone_delete_step: unknown step %', p_step;
    end if;

    select * into d from public.phone_deletion where id = p_id for update;
    if not found then
        return jsonb_build_object('ok', false, 'reason', 'not_found');
    end if;
    if d.status <> 'running' then
        return jsonb_build_object('ok', false, 'reason', 'not_running', 'status', d.status);
    end if;

    attempts := case p_step when 'container' then d.container_attempts else d.worker_attempts end;
    st := case
            when p_ok and p_skipped then 'skipped'
            when p_ok               then 'done'
            when attempts >= max_att then 'failed'
            else 'retry'
          end;

    execute format(
        'update public.phone_deletion
            set %1$I = $1, %2$I = $2, %3$I = $3, %4$I = case when $4 then now() else %4$I end,
                result = result || $5, status = case when $1 = ''failed'' then ''failed'' else status end,
                updated_at = now()
          where id = $6',
        p_step || '_status', p_step || '_error', p_step || '_lease', p_step || '_at')
    using st,
          case when p_ok then null else left(coalesce(p_error, 'failed'), 2000) end,
          case when p_ok or st = 'failed' then null else now() + make_interval(secs => retry) end,
          p_ok,
          jsonb_build_object(p_step, coalesce(p_result, 'null'::jsonb)),
          p_id;

    return jsonb_build_object('ok', true, 'step', p_step, 'status', st);
end $$;

-- PhoneOrchestrator: data step, after container + worker. One phone per call by default,
-- each in its own sub-transaction: an error rolls back that phone's wipe and is recorded.
create or replace function public.rpc_phone_delete_run_data(p_limit int default 1)
returns jsonb language plpgsql as $$
declare
    r       record;
    counts  jsonb;
    b_act   int;
    b_cool  int;
    done    jsonb := '[]'::jsonb;
    failed  jsonb := '[]'::jsonb;
    max_att int := public._pd_cfg('phone.delete_max_attempts', '10')::int;
    retry   int := public._pd_cfg('phone.delete_retry_sec', '60')::int;
begin
    perform public._pd_promote();

    for r in
        select id, phone_id, user_id, number, data_attempts
          from public.phone_deletion
         where status = 'running'
           and container_status in ('done', 'skipped')
           and worker_status    in ('done', 'skipped')
           and data_status      in ('pending', 'retry')
           and (data_lease is null or data_lease < now())
         order by delete_at
         limit greatest(1, p_limit)
         for update skip locked
    loop
        update public.phone_deletion
           set data_status = 'running', data_attempts = data_attempts + 1, updated_at = now()
         where id = r.id;

        begin
            -- the phone's bot slots, for the notification (counted before the wipe removes them)
            select count(*) into b_act from public.contacts where phone_id = r.phone_id and tag = 'active';
            select count(*) into b_cool from public.contact_releases
             where phone_id = r.phone_id
               and released_at > now() - make_interval(secs =>
                     coalesce(public._pd_cfg('plans.bot_cooldown_hours', '24')::numeric, 24) * 3600);

            counts := public._phone_delete_wipe(r.phone_id);

            update public.phone_deletion
               set data_status = 'done', data_at = now(), data_error = null, data_lease = null,
                   status = 'done', finished_at = now(),
                   result = result || jsonb_build_object('data', counts), updated_at = now()
             where id = r.id;
            done := done || jsonb_build_object('id', r.id, 'phone_id', r.phone_id, 'number', r.number, 'rows', counts);

            -- "Phone deleted" + remaining personal phones in the plan (never fails the deletion)
            begin
                perform public._phone_delete_notify(r.user_id, r.number, b_act, b_cool);
            exception when others then
                raise warning 'phone delete notify failed (%): %', r.phone_id, sqlerrm;
            end;
        exception when others then
            update public.phone_deletion
               set data_status = case when r.data_attempts + 1 >= max_att then 'failed' else 'retry' end,
                   status      = case when r.data_attempts + 1 >= max_att then 'failed' else status end,
                   data_error  = left(sqlerrm, 2000),
                   data_lease  = now() + make_interval(secs => retry),
                   updated_at  = now()
             where id = r.id;
            failed := failed || jsonb_build_object('id', r.id, 'phone_id', r.phone_id, 'number', r.number, 'error', sqlerrm);
        end;
    end loop;

    return jsonb_build_object('done', done, 'failed', failed);
end $$;


-- ── back office (PhoneOrchestrator → מחיקות) ──────────────────────────────────

create or replace function public.rpc_admin_phone_deletions(
    p_status    text default null,     -- null = all · open = pending+running · or one status
    p_q         text default null,
    p_page      int  default 1,
    p_page_size int  default 20)
returns jsonb language plpgsql stable as $$
declare
    total int;
    size  int := greatest(1, least(100, coalesce(p_page_size, 20)));
    pages int;
    page  int;
    items jsonb;
begin
    select count(*) into total
      from public.phone_deletion d
      left join auth.users u on u.id = d.user_id
     where (p_status is null or p_status = ''
            or (p_status = 'open' and d.status in ('pending', 'running'))
            or d.status = p_status)
       and (p_q is null or p_q = '' or d.number ilike '%' || p_q || '%' or u.email ilike '%' || p_q || '%'
            or d.phone_id::text = p_q);

    pages := greatest(1, ceil(total::numeric / size)::int);
    page  := least(greatest(1, coalesce(p_page, 1)), pages);

    select coalesce(jsonb_agg(x order by x->>'requested_at' desc), '[]'::jsonb) into items
      from (
        select public._pd_public(d) || jsonb_build_object(
                   'user_id', d.user_id, 'email', u.email, 'host_id', d.host_id,
                   'container_attempts', d.container_attempts, 'data_attempts', d.data_attempts,
                   'worker_attempts', d.worker_attempts,
                   'container_at', d.container_at, 'data_at', d.data_at, 'worker_at', d.worker_at,
                   'phone_exists', exists (select 1 from public.phones p where p.id = d.phone_id),
                   'result', d.result, 'updated_at', d.updated_at) as x
          from public.phone_deletion d
          left join auth.users u on u.id = d.user_id
         where (p_status is null or p_status = ''
                or (p_status = 'open' and d.status in ('pending', 'running'))
                or d.status = p_status)
           and (p_q is null or p_q = '' or d.number ilike '%' || p_q || '%' or u.email ilike '%' || p_q || '%'
                or d.phone_id::text = p_q)
         order by d.requested_at desc
         offset (page - 1) * size
         limit size
      ) s;

    return jsonb_build_object('items', items, 'total', total, 'page', page, 'pages', pages, 'page_size', size);
end $$;

-- failed / stuck steps → retry now, attempts from 0
create or replace function public.rpc_admin_phone_delete_retry(p_id uuid)
returns jsonb language plpgsql as $$
declare
    d public.phone_deletion;
begin
    select * into d from public.phone_deletion where id = p_id for update;
    if not found then
        return jsonb_build_object('ok', false, 'reason', 'not_found');
    end if;
    if d.status not in ('running', 'failed') then
        return jsonb_build_object('ok', false, 'reason', 'not_retryable', 'status', d.status);
    end if;

    update public.phone_deletion set
        status             = 'running',
        container_status   = case when container_status in ('failed', 'retry', 'running') then 'retry' else container_status end,
        worker_status      = case when worker_status    in ('failed', 'retry', 'running') then 'retry' else worker_status end,
        data_status        = case when data_status      in ('failed', 'retry', 'running') then 'retry' else data_status end,
        container_attempts = case when container_status in ('done', 'skipped') then container_attempts else 0 end,
        worker_attempts    = case when worker_status    in ('done', 'skipped') then worker_attempts else 0 end,
        data_attempts      = case when data_status      in ('done', 'skipped') then data_attempts else 0 end,
        container_lease = null, worker_lease = null, data_lease = null,
        updated_at = now()
    where id = p_id;
    return jsonb_build_object('ok', true);
end $$;

-- skip the rest of the grace window (support / tests)
create or replace function public.rpc_admin_phone_delete_now(p_id uuid)
returns jsonb language plpgsql as $$
begin
    update public.phone_deletion set delete_at = now(), updated_at = now()
     where id = p_id and status = 'pending';
    if not found then
        return jsonb_build_object('ok', false, 'reason', 'not_pending');
    end if;
    perform public._pd_promote();
    return jsonb_build_object('ok', true);
end $$;


-- ── grants: service role only ───────────────────────────────────────────────
do $$
declare
    f text;
begin
    foreach f in array array[
        'rpc_phone_delete_request(uuid,uuid)', 'rpc_phone_delete_cancel(uuid,uuid)',
        'rpc_phone_delete_get(uuid,uuid)', 'rpc_phone_delete_open(uuid)',
        'rpc_phone_delete_claim_container(int,int)', 'rpc_phone_delete_claim_worker(int,int)',
        'rpc_phone_delete_step(uuid,text,boolean,text,jsonb,boolean)', 'rpc_phone_delete_run_data(int)',
        'rpc_admin_phone_deletions(text,text,int,int)', 'rpc_admin_phone_delete_retry(uuid)',
        'rpc_admin_phone_delete_now(uuid)', '_phone_delete_wipe(uuid)',
        '_phone_delete_notify(uuid,text,int,int)', '_notify_user(uuid,uuid,text,text,text,text,jsonb)']
    loop
        execute format('revoke execute on function public.%s from public', f);
        if exists (select 1 from pg_roles where rolname = 'anon') then
            execute format('revoke execute on function public.%s from anon, authenticated', f);
        end if;
        if exists (select 1 from pg_roles where rolname = 'service_role') then
            execute format('grant execute on function public.%s to service_role', f);
        end if;
    end loop;
end $$;
