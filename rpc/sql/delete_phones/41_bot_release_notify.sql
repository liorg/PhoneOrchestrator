-- ════════════════════════════════════════════════════════════════════════════
-- 41_bot_release_notify.sql — bot slots per phone: notifications (English)
-- Run after 40_phone_delete.sql (_user_plan, _notify_user, _pd_cfg). Idempotent.
--
-- Every phone (personal or rented) has plans.bots bot slots. A bot = contact with tag 'active'.
-- Rented phones: only "Bot slot available" (2) — no "Bot removed" (1).
-- contact_release_log (existing, trg_contact_release) writes contact_releases when a contact
-- leaves 'active' (deactivate, STOP, delete); the slot stays blocked on that phone for
-- bot_config plans.bot_cooldown_hours.
--
--   1. released  → "Bot removed"           (statement trigger on contacts, one per phone per statement)
--        1 bot was removed from +972…. Its slot is cooling down until 2026-12-01 14:00 UTC — you will
--        get a message when it is free. Bot slots on this phone: 2 of 3 active, 1 cooling down, 0 free now.
--   2. cooled    → "Bot slot available"    (rpc_bot_cooldown_sweep, PhoneOrchestrator every sweep)
--        1 bot slot on +972… is free again — you can add a new bot. Bot slots on this phone:
--        2 of 3 active, 0 cooling down, 1 free now.
--   3. phone deleted → its slots go with it: "Phone deleted" (40_phone_delete.sql) says how many.
--
-- Quiet:
--   - while a phone is wiped by phone deletion (app.phone_delete_wipe = '1')
--   - "Bot removed" on a rented phone (sim_id) — incl. the rental wipe (rpc_rent_start / rpc_rent_end)
--   - a release whose phone is gone or now held by someone else (marked, not sent)
--   - plans.bot_cooldown_hours = 0: nothing cools, so no "available" message (marked, not sent)
-- A notification failure is a warning only — it never blocks the contact change or the sweep.
-- ════════════════════════════════════════════════════════════════════════════

-- ── when the "slot available" message was sent ──────────────────────────────
-- First run: releases already past their cooldown are marked, so turning this on does not
-- send a message for every old release.
do $$
begin
    if not exists (select 1 from information_schema.columns
                   where table_schema = 'public' and table_name = 'contact_releases'
                     and column_name = 'free_notified_at') then
        alter table public.contact_releases add column free_notified_at timestamptz;
        update public.contact_releases
           set free_notified_at = now()
         where released_at <= now() - make_interval(secs =>
                 coalesce(public._pd_cfg('plans.bot_cooldown_hours', '24')::numeric, 24) * 3600);
    end if;
end $$;

create index if not exists contact_releases_free_pending_idx
    on public.contact_releases (released_at) where free_notified_at is null;

insert into public.bot_config (key, value, description) values
    ('notify.bot_slots.enabled', 'true',
     'Notifications about bot slots per phone: "Bot removed" (with the cooldown end) and "Bot slot available" when the cooldown ends. false = none.')
on conflict (key) do nothing;


-- ── the slots of one phone, now ─────────────────────────────────────────────
-- {limit, active, cooling, free, next_free_at, hours, text}; limit null = no limit
create or replace function public._bot_slots(p_phone_id uuid, p_user_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
    v_plan   public.plans%rowtype := public._user_plan(p_user_id);
    v_hours  numeric := coalesce(public._pd_cfg('plans.bot_cooldown_hours', '24')::numeric, 24);
    v_active int;
    v_cool   int;
    v_next   timestamptz;
    v_free   int;
    v_text   text;
begin
    select count(*) into v_active from public.contacts where phone_id = p_phone_id and tag = 'active';

    select count(*), min(released_at) + make_interval(secs => v_hours * 3600)
      into v_cool, v_next
      from public.contact_releases
     where phone_id = p_phone_id and user_id = p_user_id
       and released_at > now() - make_interval(secs => v_hours * 3600);

    if v_plan.bots is null then
        v_text := format('Bot slots on this phone: %s active (no limit).', v_active);
    else
        v_free := greatest(0, v_plan.bots - v_active - v_cool);
        v_text := format('Bot slots on this phone: %s of %s active, %s cooling down, %s free now.',
                         v_active, v_plan.bots, v_cool, v_free);
    end if;

    return jsonb_build_object('plan', v_plan.id, 'limit', v_plan.bots, 'active', v_active, 'cooling', v_cool,
                              'free', v_free, 'next_free_at', v_next, 'hours', v_hours, 'text', v_text);
end $$;

create or replace function public._fmt_number(p text)
returns text language sql immutable as $$
    select case when p ~ '^\+?[0-9]+$' then '+' || ltrim(p, '+') else coalesce(p, '') end;
$$;

create or replace function public._bot_notify_enabled()
returns boolean language sql stable as $$
    select coalesce(public._pd_cfg('notify.bot_slots.enabled', 'true'), 'true') not in ('false', '0', 'off');
$$;


-- ── 1. released ─────────────────────────────────────────────────────────────
create or replace function public._bot_release_notify(p_phone_id uuid, p_released int, p_op text)
returns void language plpgsql security definer set search_path = public as $$
declare
    ph    record;
    slots jsonb;
    v_msg text;
begin
    if not public._bot_notify_enabled() then return; end if;
    select id, user_id, number, sim_id into ph from public.phones where id = p_phone_id;
    if not found or ph.user_id is null then return; end if;
    -- rented phone: no "Bot removed" (the renter already gets the rental messages); the cooldown
    -- still applies, and "Bot slot available" is sent when it ends during the rental
    if ph.sim_id is not null then return; end if;

    slots := public._bot_slots(p_phone_id, ph.user_id);

    v_msg := format('%s %s removed from %s.', p_released,
                    case when p_released = 1 then 'bot was' else 'bots were' end, public._fmt_number(ph.number));
    if (slots->>'hours')::numeric > 0 and slots->>'limit' is not null then
        v_msg := v_msg || format(' %s cooling down until %s UTC — you will get a message when %s free.',
                    case when p_released = 1 then 'Its slot is' else 'Their slots are' end,
                    to_char(now() at time zone 'UTC' + make_interval(secs => (slots->>'hours')::numeric * 3600),
                            'YYYY-MM-DD HH24:MI'),
                    case when p_released = 1 then 'it is' else 'they are' end);
    end if;
    v_msg := v_msg || ' ' || (slots->>'text');

    perform public._notify_user(ph.user_id, p_phone_id, 'Bot removed', v_msg, 'info', 'bot_release',
        (slots - 'text') || jsonb_build_object('number', ph.number, 'released', p_released));
exception when others then
    raise warning '_bot_release_notify(%) failed: %', p_phone_id, sqlerrm;
end $$;

create or replace function public.contact_release_notify_upd()
returns trigger language plpgsql security definer set search_path = public as $$
begin
    if coalesce(current_setting('app.phone_delete_wipe', true), '') = '1' then return null; end if;
    perform public._bot_release_notify(o.phone_id, count(*)::int, 'UPDATE')
       from old_rows o join new_rows n on n.id = o.id
      where o.tag = 'active' and n.tag is distinct from 'active' and o.phone_id is not null
      group by o.phone_id;
    return null;
end $$;

create or replace function public.contact_release_notify_del()
returns trigger language plpgsql security definer set search_path = public as $$
begin
    if coalesce(current_setting('app.phone_delete_wipe', true), '') = '1' then return null; end if;
    perform public._bot_release_notify(o.phone_id, count(*)::int, 'DELETE')
       from old_rows o
      where o.tag = 'active' and o.phone_id is not null
      group by o.phone_id;
    return null;
end $$;

-- statement level → after every row trigger (incl. trg_contact_release), so the new release counts
drop trigger if exists trg_contact_release_notify_upd on public.contacts;
create trigger trg_contact_release_notify_upd
    after update on public.contacts
    referencing old table as old_rows new table as new_rows
    for each statement execute function public.contact_release_notify_upd();

drop trigger if exists trg_contact_release_notify_del on public.contacts;
create trigger trg_contact_release_notify_del
    after delete on public.contacts
    referencing old table as old_rows
    for each statement execute function public.contact_release_notify_del();


-- ── 2. cooled → "Bot slot available" ─────────────────────────────────────────
-- PhoneOrchestrator (PhoneDeletionSweeper) calls it every sweep. Claims with SKIP LOCKED,
-- so a second runner is harmless. One message per phone per sweep.
create or replace function public.rpc_bot_cooldown_sweep(p_limit int default 500)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
    v_hours numeric := coalesce(public._pd_cfg('plans.bot_cooldown_hours', '24')::numeric, 24);
    v_send  boolean := public._bot_notify_enabled() and v_hours > 0;
    g       record;
    slots   jsonb;
    sent    jsonb := '[]'::jsonb;
    marked  int := 0;
begin
    for g in
        with c as (
            select cr.id from public.contact_releases cr
             where cr.free_notified_at is null
               and cr.released_at <= now() - make_interval(secs => v_hours * 3600)
             order by cr.released_at
             limit greatest(1, p_limit)
             for update skip locked
        ), u as (
            update public.contact_releases cr set free_notified_at = now()
              from c where cr.id = c.id
            returning cr.user_id, cr.phone_id
        )
        select u.user_id, u.phone_id, count(*)::int as n,
               bool_or(p.id is not null and p.user_id = u.user_id) as held,
               max(p.number) as number
          from u left join public.phones p on p.id = u.phone_id
         group by u.user_id, u.phone_id
    loop
        marked := marked + g.n;
        if not v_send or not g.held then continue; end if;   -- phone gone / handed over / notifications off

        begin
            slots := public._bot_slots(g.phone_id, g.user_id);
            perform public._notify_user(
                g.user_id, g.phone_id, 'Bot slot available',
                format('%s bot %s on %s %s free again — you can add a new bot. %s',
                       g.n, case when g.n = 1 then 'slot' else 'slots' end, public._fmt_number(g.number),
                       case when g.n = 1 then 'is' else 'are' end, slots->>'text'),
                'info', 'bot_slot_free',
                (slots - 'text') || jsonb_build_object('number', g.number, 'freed', g.n));
            sent := sent || jsonb_build_object('user_id', g.user_id, 'phone_id', g.phone_id, 'freed', g.n);
        exception when others then
            raise warning 'rpc_bot_cooldown_sweep: notify failed for %: %', g.phone_id, sqlerrm;
        end;
    end loop;

    return jsonb_build_object('marked', marked, 'sent', sent);
end $$;


do $$
declare f text;
begin
    foreach f in array array['_bot_release_notify(uuid,int,text)', 'contact_release_notify_upd()',
                             'contact_release_notify_del()', '_bot_slots(uuid,uuid)', 'rpc_bot_cooldown_sweep(int)'] loop
        execute format('revoke execute on function public.%s from public', f);
        if exists (select 1 from pg_roles where rolname = 'anon') then
            execute format('revoke execute on function public.%s from anon, authenticated', f);
        end if;
        if exists (select 1 from pg_roles where rolname = 'service_role') then
            execute format('grant execute on function public.%s to service_role', f);
        end if;
    end loop;
end $$;
