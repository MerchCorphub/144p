-- 0046 Deposit reminders and sponsor ads
-- Reminders: an evening "catch-up" nudge sent only when the member logged nothing that day, and a nudge when a
-- timer has been running 2+ hours. Ads: sponsor cards the admin uploads and approves, shown only to free adult
-- accounts (never to paid members, church-license members or teens); Google AdSense can fill empty slots.

-- ---------- reminders ----------
alter table public.notification_preferences add column if not exists catchup_enabled boolean not null default false;
alter table public.notification_preferences add column if not exists catchup_time time not null default '20:00';

create table if not exists public.catchup_log (
  partner_id uuid not null references public.partners(id) on delete cascade,
  local_date date not null,
  sent_at timestamptz not null default now(),
  primary key (partner_id, local_date)
);
alter table public.catchup_log enable row level security;

create table if not exists public.timer_nudge_log (
  partner_id uuid not null references public.partners(id) on delete cascade,
  started_at timestamptz not null,
  sent_at timestamptz not null default now(),
  primary key (partner_id, started_at)
);
alter table public.timer_nudge_log enable row level security;

create or replace function private.queue_catchup_reminders() returns int
language plpgsql security definer set search_path = public, private as $$
declare r record; lt timestamp; ld date; n int := 0; em text; pushed int;
begin
  for r in select np.*, p.timezone as ptz, p.first_name, p.email as pemail
           from notification_preferences np join partners p on p.id = np.partner_id where np.catchup_enabled loop
    lt := private.local_now(coalesce(r.timezone, r.ptz)); ld := lt::date;
    if lt::time < r.catchup_time or lt::time >= r.catchup_time + interval '30 minutes' then continue; end if;
    if exists (select 1 from time_deposits d where d.partner_id = r.partner_id and d.activity_date = ld and d.voided_at is null) then continue; end if;
    if exists (select 1 from active_timers t where t.partner_id = r.partner_id and t.running) then continue; end if;
    insert into catchup_log (partner_id, local_date) values (r.partner_id, ld) on conflict do nothing;
    if not found then continue; end if;
    pushed := private.queue_push(r.partner_id, jsonb_build_object('title', 'Did you give God time today?',
      'body', 'You haven’t logged anything yet today. Tap to add your time before the day ends.', 'url', 'https://time4god.app/?log=1', 'tag', 'catchup'), 'catchup');
    if coalesce(pushed, 0) = 0 then
      select u.email into em from auth.users u join partners p on p.auth_user_id = u.id where p.id = r.partner_id;
      perform private.queue_email(coalesce(em, r.pemail), 'Did you give God time today, ' || coalesce(nullif(r.first_name, ''), 'friend') || '?',
        array['You haven’t logged any time yet today.', 'Prayer, reading, listening, time with family: if you gave God time today, take a few seconds to deposit it before the day ends.'],
        'Log my time', 'https://time4god.app/?log=1',
        'You turned on the evening catch-up reminder. To change it, open the app › More › Reminders.', 'member.catchup');
    end if;
    n := n + 1;
  end loop;
  -- Timers left running for 2+ hours
  for r in select t.partner_id, t.started_at, t.category from active_timers t
           where t.running and t.started_at < now() - interval '2 hours' and t.started_at > now() - interval '24 hours' loop
    insert into timer_nudge_log (partner_id, started_at) values (r.partner_id, r.started_at) on conflict do nothing;
    if not found then continue; end if;
    perform private.queue_push(r.partner_id, jsonb_build_object('title', 'Is your timer still going?',
      'body', 'Your ' || initcap(r.category::text) || ' timer has been running for over 2 hours. Tap to stop it or keep going.', 'url', 'https://time4god.app/', 'tag', 'timer-nudge'), 'timer_nudge');
  end loop;
  return n;
end $$;
revoke all on function private.queue_catchup_reminders() from public, anon, authenticated;

do $$ begin
  if not exists (select 1 from cron.job where jobname = 'catchup-reminders') then
    perform cron.schedule('catchup-reminders', '*/5 * * * *', 'select private.queue_catchup_reminders(); select private.wake_push_sender(); select private.wake_email_sender();');
  end if;
end $$;

-- ---------- sponsor ads ----------
create table if not exists public.sponsors (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  headline text not null,
  body text,
  image_url text,
  link_url text,
  cta text not null default 'Learn more',
  placements text[] not null default array['home', 'statement', 'listen', 'shorts'],
  start_date date,
  end_date date,
  weight int not null default 1 check (weight between 1 and 10),
  status text not null default 'live' check (status in ('live', 'paused', 'archived')),
  impressions int not null default 0,
  clicks int not null default 0,
  created_at timestamptz not null default now()
);
alter table public.sponsors enable row level security;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('sponsors', 'sponsors', true, 5242880, array['image/jpeg', 'image/png', 'image/webp', 'image/gif'])
on conflict (id) do nothing;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'sponsors_admin_insert') then
    create policy sponsors_admin_insert on storage.objects for insert to authenticated with check (bucket_id = 'sponsors' and private.is_platform_admin());
  end if;
end $$;

-- Who sees ads: free adult accounts only.
create or replace function private.sees_ads(pid uuid) returns boolean
language sql stable security definer set search_path = public, private as $$
  select pid is not null and not private.paid_member(pid) and not private.family_access(pid)
    and not exists (select 1 from role_assignments r join partners p on p.auth_user_id = r.user_id where p.id = pid and r.revoked_at is null and r.verified_at is not null) $$;

create or replace function private.pick_sponsor(p_placement text) returns sponsors
language sql volatile security definer set search_path = public, private as $$
  select s.* from sponsors s where s.status = 'live' and p_placement = any(s.placements)
    and (s.start_date is null or s.start_date <= current_date) and (s.end_date is null or s.end_date >= current_date)
  order by -ln(greatest(random(), 1e-9)) / s.weight limit 1 $$;

create or replace function private.ad_json(s sponsors) returns json language sql stable as $$
  select json_build_object('id', s.id, 'name', s.name, 'headline', s.headline, 'body', s.body, 'image', s.image_url, 'link', s.link_url, 'cta', s.cta) $$;

create or replace function public.ad_for_me(p_placement text) returns json
language plpgsql security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id(); s sponsors; ac text := private.setting('adsense_client'); asl text := private.setting('adsense_slot');
begin
  if not private.sees_ads(me) then return null; end if;
  s := private.pick_sponsor(p_placement);
  if s.id is not null then update sponsors set impressions = impressions + 1 where id = s.id; return json_build_object('sponsor', private.ad_json(s)); end if;
  if ac is not null and asl is not null and coalesce(private.setting('adsense_on'), 'no') = 'yes' then return json_build_object('adsense', json_build_object('client', ac, 'slot', asl)); end if;
  return null;
end $$;

-- Public pages (the shorts watch page): sponsor cards only, never AdSense.
create or replace function public.public_ad(p_placement text) returns json
language plpgsql security definer set search_path = public, private as $$
declare s sponsors;
begin
  if p_placement <> 'shorts' then return null; end if;
  s := private.pick_sponsor(p_placement);
  if s.id is null then return null; end if;
  update sponsors set impressions = impressions + 1 where id = s.id;
  return json_build_object('sponsor', private.ad_json(s));
end $$;

create or replace function public.ad_click(p_id uuid) returns void
language sql security definer set search_path = public as $$ update sponsors set clicks = clicks + 1 where id = p_id and status = 'live' $$;

create or replace function public.admin_sponsors() returns json
language plpgsql stable security definer set search_path = public, private as $$
begin
  if not private.is_platform_admin() then raise exception 'Only the platform admin can see this.'; end if;
  return json_build_object(
    'items', (select coalesce(json_agg(to_jsonb(s) order by (s.status = 'live') desc, s.created_at desc), '[]'::json) from sponsors s where s.status <> 'archived'),
    'adsense_client', private.setting('adsense_client'), 'adsense_slot', private.setting('adsense_slot'), 'adsense_on', coalesce(private.setting('adsense_on'), 'no') = 'yes',
    'audience', (select count(*) from partners p where private.sees_ads(p.id)));
end $$;

create or replace function public.admin_save_sponsor(p jsonb) returns uuid
language plpgsql security definer set search_path = public, private as $$
declare sid uuid := nullif(p->>'id', '')::uuid; lnk text := nullif(trim(coalesce(p->>'link', '')), '');
begin
  if not private.is_platform_admin() then raise exception 'Only the platform admin can manage sponsors.'; end if;
  if coalesce(trim(p->>'name'), '') = '' or coalesce(trim(p->>'headline'), '') = '' then raise exception 'Add the sponsor name and a headline.'; end if;
  if lnk is not null and lnk !~* '^https://[^\s/]+\.[^\s]+$' then raise exception 'Use a full link that starts with https://'; end if;
  if sid is null then insert into sponsors (name, headline) values ('x', 'x') returning id into sid; end if;
  update sponsors set name = left(trim(p->>'name'), 80), headline = left(trim(p->>'headline'), 90), body = nullif(left(trim(coalesce(p->>'body', '')), 200), ''),
    image_url = coalesce(nullif(p->>'image', ''), image_url), link_url = lnk, cta = coalesce(nullif(left(trim(coalesce(p->>'cta', '')), 24), ''), 'Learn more'),
    placements = coalesce((select array_agg(x) from jsonb_array_elements_text(p->'placements') x where x in ('home', 'statement', 'listen', 'shorts')), array['home']),
    start_date = nullif(p->>'start', '')::date, end_date = nullif(p->>'end', '')::date, weight = greatest(1, least(10, coalesce(nullif(p->>'weight', '')::int, 1))),
    status = case when p->>'status' in ('live', 'paused', 'archived') then p->>'status' else 'live' end
  where id = sid;
  return sid;
end $$;

create or replace function public.admin_save_adsense(p_client text, p_slot text, p_on boolean) returns void
language plpgsql security definer set search_path = public, private as $$
begin
  if not private.is_platform_admin() then raise exception 'Only the platform admin can change ad settings.'; end if;
  if nullif(trim(coalesce(p_client, '')), '') is not null and trim(p_client) !~ '^ca-pub-[0-9]{10,20}$' then raise exception 'The publisher ID looks like ca-pub-1234567890123456.'; end if;
  if nullif(trim(coalesce(p_slot, '')), '') is not null and trim(p_slot) !~ '^[0-9]{6,15}$' then raise exception 'The ad slot ID is a number, like 1234567890.'; end if;
  insert into app_settings (key, value, updated_by) values ('adsense_client', trim(coalesce(p_client, '')), auth.uid()), ('adsense_slot', trim(coalesce(p_slot, '')), auth.uid()),
    ('adsense_on', case when p_on then 'yes' else 'no' end, auth.uid())
  on conflict (key) do update set value = excluded.value, updated_at = now(), updated_by = excluded.updated_by;
end $$;

revoke all on function public.ad_for_me(text), public.admin_sponsors(), public.admin_save_sponsor(jsonb), public.admin_save_adsense(text, text, boolean) from public, anon;
grant execute on function public.ad_for_me(text), public.admin_sponsors(), public.admin_save_sponsor(jsonb), public.admin_save_adsense(text, text, boolean) to authenticated;
grant execute on function public.public_ad(text), public.ad_click(uuid) to anon, authenticated;
revoke all on function private.sees_ads(uuid), private.pick_sponsor(text) from public, anon, authenticated;
