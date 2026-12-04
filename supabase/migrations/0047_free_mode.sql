-- 0047 Free app mode
-- time4god is now free for everyone: every member gets the full study book and all member features, churches get
-- Church Tools free (no seat limits), purchases are turned off, and ads (sponsors / AdSense) show to every adult
-- member. Teens still never see ads. One switch (app setting 'free_mode', on by default) controls all of it.

create or replace function private.free_mode() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select nullif(trim(value), '') from app_settings where key = 'free_mode'), 'yes') = 'yes' $$;

create or replace function private.has_individual_seat(pid uuid) returns boolean
language sql stable security definer set search_path = public, private as $$
  select (private.free_mode() and pid is not null and exists (select 1 from partners where id = pid))
    or exists (select 1 from individual_seats i, seasons s
      where s.active and i.partner_id = pid and i.status = 'active' and private.license_covers(i.season_id, i.expires_at, s)) $$;

create or replace function private.current_church_license(cid uuid) returns church_licenses
language plpgsql stable security definer set search_path = public, private as $$
declare l church_licenses;
begin
  select x.* into l from church_licenses x, seasons s
  where s.active and x.church_id = cid and x.status <> 'canceled' and private.license_covers(x.season_id, x.expires_at, s)
  order by (x.status = 'active') desc, x.expires_at desc nulls last, x.created_at desc limit 1;
  if private.free_mode() and cid is not null then
    if l.id is null then l.id := cid; l.church_id := cid; l.price := 0; end if;
    l.status := 'active'; l.seats := null; -- free: every church is covered, no seat limit
  end if;
  return l;
end $$;

create or replace function private.member_paid_by(pid uuid) returns text
language sql stable security definer set search_path = public, private as $$
  select case
    when private.free_mode() and pid is not null then 'free'
    when exists (select 1 from payments p where p.buyer_partner_id = pid and p.kind = 'individual' and p.status = 'paid') and private.has_individual_seat(pid) then 'bought'
    when exists (select 1 from key_claims k where k.partner_id = pid) and private.has_individual_seat(pid) then 'book_key'
    when private.has_individual_seat(pid) then 'own_seat'
    when exists (select 1 from memberships m where m.partner_id = pid and m.status = 'verified' and (private.current_church_license(m.church_id)).status = 'active') then 'church'
    when private.paid_access_base(pid) then 'leader'
    when private.family_access(pid) then 'family' end $$;

-- Ads: every adult member while the app is free (teens never).
create or replace function private.sees_ads(pid uuid) returns boolean
language sql stable security definer set search_path = public, private as $$
  select pid is not null and not private.family_access(pid)
    and (private.free_mode() or (not private.paid_member(pid)
      and not exists (select 1 from role_assignments r join partners p on p.auth_user_id = r.user_id where p.id = pid and r.revoked_at is null and r.verified_at is not null))) $$;

create or replace function public.public_pricing() returns json
language sql stable security definer set search_path = public, private as $$
  select json_build_object('free', private.free_mode(),
    'individual', (select price from license_plans where kind = 'individual' and active order by sort_order limit 1),
    'church_from', (select min(price) from license_plans where kind = 'church' and active),
    'church_top_rate', (select price from license_plans where kind = 'church' and active order by min_seats limit 1),
    'church_min_seats', (select min(min_seats) from license_plans where kind = 'church' and active),
    'per_seat', true, 'invoice_min', private.invoice_min(), 'invoice_days', private.invoice_days(),
    'church_plans', (select coalesce(json_agg(json_build_object('name', name, 'min', min_seats, 'seats', seat_limit, 'price', price) order by min_seats), '[]'::json)
                     from license_plans where kind = 'church' and active)) $$;

create or replace function public.my_access() returns json
language plpgsql stable security definer set search_path = public, private as $$
declare pid uuid := private.my_partner_id(); m record; seat record; g record; gu date; tu date; fr boolean := private.free_mode();
begin
  select ms.status, c.name, (private.current_church_license(ms.church_id)).status as lic into m
  from memberships ms join churches c on c.id = ms.church_id where ms.partner_id = pid and ms.status in ('pending', 'verified') limit 1;
  select i.expires_at, i.price into seat from individual_seats i, seasons s
  where s.active and i.partner_id = pid and i.status = 'active' and private.license_covers(i.season_id, i.expires_at, s)
  order by i.expires_at desc nulls last limit 1;
  gu := private.guest_until(pid); tu := private.trial_until(pid);
  select (select first_name from partners where id = gp.owner_partner_id) as giver into g
  from guest_passes gp where gp.claimed_by = pid order by gp.access_until desc limit 1;
  return json_build_object('free_mode', fr, 'church', m.name, 'church_status', m.status, 'church_license', m.lic,
    'church_covers', m.status = 'verified' and m.lic = 'active',
    'seat', fr or seat.expires_at is not null or seat.price is not null, 'seat_expires', case when fr then null else seat.expires_at end,
    'guest_until', gu, 'guest_active', coalesce(gu >= current_date, false), 'guest_from', g.giver,
    'trial_until', tu, 'trial_active', coalesce(tu >= current_date, false),
    'keep_going_price', case when fr then null else private.keep_going_price(pid) end,
    'individual_price', case when fr then null else (select price from license_plans where kind = 'individual' and active order by sort_order limit 1) end,
    'guest_seats_left', private.guest_seats_left(pid),
    'guest_seat_given_to', (select p.first_name from guest_passes gp join partners p on p.id = gp.claimed_by
                            where gp.owner_partner_id = pid order by gp.claimed_at desc limit 1),
    'category', case when pid is null then null else private.member_category(pid) end,
    'paid_by', case when pid is null then null else private.member_paid_by(pid) end,
    'admin', private.is_platform_admin());
end $$;

create or replace function public.admin_set_free_mode(p_on boolean) returns boolean
language plpgsql security definer set search_path = public, private as $$
begin
  if not private.is_platform_admin() then raise exception 'Only the platform admin can change this.'; end if;
  insert into app_settings (key, value, updated_by) values ('free_mode', case when p_on then 'yes' else 'no' end, auth.uid())
  on conflict (key) do update set value = excluded.value, updated_at = now(), updated_by = excluded.updated_by;
  insert into audit_logs(action, resource_type) values (case when p_on then 'free_mode.on' else 'free_mode.off' end, 'setting');
  return p_on;
end $$;
revoke all on function public.admin_set_free_mode(boolean) from public, anon;
grant execute on function public.admin_set_free_mode(boolean) to authenticated;

insert into app_settings (key, value) values ('free_mode', 'yes') on conflict (key) do nothing;

-- No purchases while the app is free.
do $$ declare d text := pg_get_functiondef('public.stripe_prepare'::regproc);
begin
  if position('free_mode()' in d) = 0 then
    d := replace(d, E'begin\n  select id, email into pid, em from partners where auth_user_id = p_user;',
      E'begin\n  if private.free_mode() then raise exception ''time4god is free now, so there is nothing to buy.''; end if;\n  select id, email into pid, em from partners where auth_user_id = p_user;');
    if position('free_mode()' in d) = 0 then raise exception 'stripe_prepare patch did not apply'; end if;
    execute d;
  end if;
end $$;
