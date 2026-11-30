-- ════════════════════════════════════════════════════════════════════════════
-- 42_plan_usage_cooling.sql — rpc_plan_usage: cooldown per phone, like the bot limit
--
-- Before: cooldown.cooling counted the releases of ALL the user's phones together, while the
-- bot limit (plans.bots) is per phone — so GET /plans/me showed a number that matched no phone.
--
-- Now cooldown describes ONE phone: the tightest one (most active + cooling, i.e. fewest free
-- slots), the same idea as usage.bots = the fullest phone.
--   cooldown.cooling       releases still cooling on that phone
--   cooldown.next_free_at  when the first of them frees
--   cooldown.phone_id      that phone (new key; null when nothing is cooling)
--   cooldown.hours         unchanged
-- Only releases on phones the user still holds count (a rented phone that went back to the pool
-- no longer holds the renter's slots), as contact_release_log + "current holder only".
--
-- Everything else is the function as it is in production today (30/11), unchanged.
-- ════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.rpc_plan_usage(p_user_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_plan    plans%rowtype;
  v_hours   numeric;
  v_phones  int;
  v_bots    int;
  v_sched   int;
  v_cooling int;
  v_first   timestamptz;
  v_cphone  uuid;
begin
  if coalesce(auth.role(), '') <> 'service_role'
     and session_user <> 'postgres'                       -- SQL editor
     and p_user_id is distinct from auth.uid() then
    raise exception 'rpc_plan_usage: not allowed for this user' using errcode = '42501';
  end if;
  select p.* into v_plan
    from user_plans u join plans p on p.id = u.plan_id
   where u.user_id = p_user_id;
  if not found then
    select * into v_plan from plans
     where id = coalesce((select trim(both '"' from value::text) from bot_config
                           where key = 'plans.default_plan' limit 1), 'free');
    if not found then
      select * into v_plan from plans where id = 'free';
    end if;
  end if;

  -- bot_config.value may be text or jsonb — trim quotes either way
  select coalesce(
           (select trim(both '"' from value::text)::numeric
              from bot_config where key = 'plans.bot_cooldown_hours' limit 1), 24)
    into v_hours;

  -- rented phones (sim_id) are paid by the hour — not counted
  select count(*) into v_phones
    from phones where user_id = p_user_id and sim_id is null;

  -- bots is a per-phone limit: report the fullest phone (own or rented)
  select coalesce(max(n), 0) into v_bots from (
    select count(*) n
      from contacts c join phones p on p.id = c.phone_id
     where p.user_id = p_user_id and c.tag = 'active'
     group by c.phone_id) x;

  -- through the phone owner: older rows have no schedules.user_id. A finished one-shot frees its slot.
  select count(*) into v_sched
    from schedules s join phones p on p.id = s.phone_id
   where p.user_id = p_user_id and p.sim_id is null and s.status is distinct from 'completed';

  -- cooldown per phone (the bot limit is per phone): the phone with the fewest free slots
  -- (active + cooling highest), among the user's phones that have something cooling
  select r.phone_id, r.cooling, r.first_at
    into v_cphone, v_cooling, v_first
    from (
      select cr.phone_id, count(*) as cooling, min(cr.released_at) as first_at
        from contact_releases cr
        join phones p on p.id = cr.phone_id and p.user_id = p_user_id
       where cr.user_id = p_user_id
         and cr.released_at > now() - make_interval(secs => v_hours * 3600)
       group by cr.phone_id
    ) r
    order by r.cooling + (select count(*) from contacts c
                           where c.phone_id = r.phone_id and c.tag = 'active') desc,
             r.first_at
    limit 1;
  v_cooling := coalesce(v_cooling, 0);

  return jsonb_build_object(
    'plan', jsonb_build_object(
      'id', v_plan.id, 'price', v_plan.price, 'cta', v_plan.cta, 'highlight', v_plan.highlight),
    'limits', jsonb_build_object(
      'phones', v_plan.phones, 'bots', v_plan.bots, 'schedules', v_plan.schedules),
    'features', jsonb_build_object(
      'api', v_plan.api, 'loadTest', v_plan.load_test, 'monitoring', v_plan.monitoring),
    'usage', jsonb_build_object(
      'phones', v_phones, 'bots', v_bots, 'schedules', v_sched),
    'cooldown', jsonb_build_object(
      'hours', v_hours,
      'cooling', v_cooling,
      'phone_id', v_cphone,
      'next_free_at', case when v_first is null then null
                           else v_first + make_interval(secs => v_hours * 3600) end)
  );
end $function$;

-- same grants as 22_admin.sql (CREATE OR REPLACE keeps them; repeated for a fresh DB)
revoke execute on function rpc_plan_usage(uuid) from public, anon;
grant  execute on function rpc_plan_usage(uuid) to authenticated;   -- own user only (guard inside)
grant  execute on function rpc_plan_usage(uuid) to service_role;
