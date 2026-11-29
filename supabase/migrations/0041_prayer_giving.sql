-- 0041 Prayer requests and church giving links
-- Requests go to a member's group, church, sponsor (no approval) or all members (admin approval first).
-- "Urgent" pins a request and emails the prayer team (all members) or the church leaders (church/group).
-- Each partner church can add a giving link; members see it only after the platform admin approves it.

alter table public.partners add column if not exists prayer_seen_at timestamptz;
alter table public.churches add column if not exists giving_url text;
alter table public.churches add column if not exists giving_cause text;
alter table public.churches add column if not exists giving_status text not null default 'none';
alter table public.churches add column if not exists giving_note text;
alter table public.churches add column if not exists giving_updated_at timestamptz;

create table if not exists public.prayer_requests (
  id uuid primary key default gen_random_uuid(),
  partner_id uuid not null references public.partners(id) on delete cascade,
  audience text not null check (audience in ('group', 'church', 'sponsor', 'all')),
  church_id uuid references public.churches(id) on delete cascade,
  table_id uuid references public.tables(id) on delete set null,
  sponsor_partner_id uuid references public.partners(id) on delete cascade,
  body text not null,
  anonymous boolean not null default false,
  urgent boolean not null default false,
  status text not null check (status in ('live', 'pending', 'hidden', 'removed')),
  answered_at timestamptz,
  praise text,
  prayed_count int not null default 0,
  report_count int not null default 0,
  reviewed_at timestamptz,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '30 days'
);
alter table public.prayer_requests enable row level security;
create index if not exists prayer_feed_idx on public.prayer_requests (audience, status, expires_at desc);
create index if not exists prayer_church_idx on public.prayer_requests (church_id, status);

create table if not exists public.prayer_prayed (
  request_id uuid not null references public.prayer_requests(id) on delete cascade,
  partner_id uuid not null references public.partners(id) on delete cascade,
  times int not null default 1,
  minutes int not null default 0,
  last_at timestamptz not null default now(),
  primary key (request_id, partner_id)
);
alter table public.prayer_prayed enable row level security;

create table if not exists public.prayer_reports (
  request_id uuid not null references public.prayer_requests(id) on delete cascade,
  partner_id uuid not null references public.partners(id) on delete cascade,
  reason text,
  created_at timestamptz not null default now(),
  primary key (request_id, partner_id)
);
alter table public.prayer_reports enable row level security;

-- ---------- helpers ----------
create or replace function private.my_church_row(pid uuid) returns table (church_id uuid, table_id uuid)
language sql stable security definer set search_path = public, private as $$
  select m.church_id, m.table_id from memberships m where m.partner_id = pid and m.status = 'verified' order by m.joined_at desc nulls last limit 1 $$;

-- The person who gave this member access: the parent on a family teen account, otherwise whoever gave their guest seat.
create or replace function private.sponsor_of(pid uuid) returns uuid
language sql stable security definer set search_path = public, private as $$
  select coalesce(
    (select parent_partner_id from family_links where teen_partner_id = pid and accepted_at is not null and removed_at is null order by accepted_at desc limit 1),
    (select owner_partner_id from guest_passes where claimed_by = pid and owner_partner_id <> pid order by claimed_at desc nulls last limit 1)) $$;

create or replace function private.leads_church(cid uuid) returns boolean
language sql stable security definer set search_path = public, private as $$
  select private.is_platform_admin() or exists (select 1 from role_assignments where user_id = auth.uid() and church_id = cid
    and role in ('church_admin', 'table_leader', 'account_manager') and verified_at is not null and revoked_at is null) $$;

create or replace function private.html(t text) returns text language sql immutable as $$
  select replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;') $$;

create or replace function private.prayer_name(r prayer_requests) returns text
language sql stable security definer set search_path = public, private as $$
  select case when r.anonymous then 'A member'
    else coalesce(nullif(initcap(trim(p.first_name)), '') || coalesce(' ' || upper(left(nullif(trim(p.last_name), ''), 1)) || '.', ''), 'A member') end
  from partners p where p.id = r.partner_id $$;

-- Can the signed-in member see this request?
create or replace function private.can_see_prayer(r prayer_requests, me uuid) returns boolean
language sql stable security definer set search_path = public, private as $$
  select r.partner_id = me or (r.status = 'live' and (
    r.audience = 'all'
    or (r.audience = 'church' and exists (select 1 from memberships m where m.partner_id = me and m.church_id = r.church_id and m.status = 'verified'))
    or (r.audience = 'group' and r.table_id is not null and (exists (select 1 from memberships m where m.partner_id = me and m.table_id = r.table_id and m.status = 'verified')
        or exists (select 1 from tables t where t.id = r.table_id and t.leader_partner_id = me)))
    or (r.audience = 'sponsor' and r.sponsor_partner_id = me))) $$;

create or replace function private.prayer_json(r prayer_requests, me uuid) returns json
language sql stable security definer set search_path = public, private as $$
  select json_build_object('id', r.id, 'body', r.body, 'name', private.prayer_name(r), 'audience', r.audience,
    'urgent', r.urgent and r.answered_at is null, 'status', r.status, 'answered', r.answered_at is not null, 'praise', r.praise,
    'prayed', r.prayed_count, 'created_at', r.created_at, 'expires_at', r.expires_at, 'mine', r.partner_id = me,
    'i_prayed', exists (select 1 from prayer_prayed x where x.request_id = r.id and x.partner_id = me),
    'church', (select name from churches where id = r.church_id), 'group', (select name from tables where id = r.table_id)) $$;

-- ---------- member ----------
create or replace function public.my_prayer_options() returns json
language plpgsql stable security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id(); c record; sp uuid;
begin
  if me is null then return null; end if;
  select * into c from private.my_church_row(me);
  sp := private.sponsor_of(me);
  return json_build_object(
    'church', (select name from churches where id = c.church_id), 'group', (select name from tables where id = c.table_id),
    'sponsor', (select nullif(trim(first_name || ' ' || coalesce(last_name, '')), '') from partners where id = sp),
    'teen', private.family_access(me),
    'new_count', (select count(*) from prayer_requests r where r.partner_id <> me and r.status = 'live' and r.expires_at > now()
      and r.created_at > coalesce((select prayer_seen_at from partners where id = me), now() - interval '7 days') and private.can_see_prayer(r, me)),
    'sent_to_me', (select count(*) from prayer_requests r where r.audience = 'sponsor' and r.sponsor_partner_id = me and r.status = 'live' and r.expires_at > now()));
end $$;

create or replace function public.post_prayer(p_body text, p_audience text, p_urgent boolean default false, p_anonymous boolean default false) returns json
language plpgsql security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id(); c record; sp uuid; teen boolean; r prayer_requests; who text; lnk text := 'https://time4god.app/#prayer'; e text;
begin
  if me is null then raise exception 'Please sign in again.'; end if;
  if coalesce(trim(p_body), '') = '' then raise exception 'Write your prayer request first.'; end if;
  if length(trim(p_body)) > 1000 then raise exception 'Please keep it under 1,000 characters.'; end if;
  if (select count(*) from prayer_requests where partner_id = me and created_at > now() - interval '1 day') >= 5 then
    raise exception 'You can post up to 5 prayer requests a day. Please try again tomorrow.'; end if;
  teen := private.family_access(me);
  select * into c from private.my_church_row(me);
  if p_audience = 'all' and teen then raise exception 'Teen accounts can share with their group, church or parent.'; end if;
  if p_audience in ('church', 'group') and c.church_id is null then raise exception 'Join a church first to share with your church.'; end if;
  if p_audience = 'group' and c.table_id is null then raise exception 'You aren’t in a group yet. Share with your church instead.'; end if;
  if p_audience = 'sponsor' then sp := private.sponsor_of(me); if sp is null then raise exception 'There’s no sponsor on your account.'; end if; end if;
  if p_audience not in ('group', 'church', 'sponsor', 'all') then raise exception 'Choose who should see it.'; end if;
  insert into prayer_requests (partner_id, audience, church_id, table_id, sponsor_partner_id, body, anonymous, urgent, status)
  values (me, p_audience, case when p_audience in ('church', 'group') then c.church_id end, case when p_audience = 'group' then c.table_id end,
    sp, trim(p_body), coalesce(p_anonymous, false) and p_audience = 'all', coalesce(p_urgent, false),
    case when p_audience = 'all' then 'pending' else 'live' end)
  returning * into r;
  who := private.html(private.prayer_name(r));
  if r.urgent and p_audience = 'all' then
    for e in select * from private.admin_emails() loop
      perform private.queue_email(e, 'Urgent prayer request waiting for approval',
        array['An urgent prayer request for all members is waiting for your approval.', '<strong>' || who || '</strong>: “' || private.html(left(r.body, 400)) || '”'],
        'Review it now', 'https://time4god.app/leader.html#prayer', null, 'prayer_urgent');
    end loop;
  elsif r.urgent and p_audience in ('church', 'group') then
    for e in select distinct p.email from role_assignments ra join partners p on p.auth_user_id = ra.user_id
      where ra.church_id = r.church_id and ra.verified_at is not null and ra.revoked_at is null
        and (ra.role = 'church_admin' or (ra.role = 'table_leader' and (p_audience = 'church' or p.id = (select leader_partner_id from tables where id = r.table_id))))
      union select p.email from tables t join partners p on p.id = t.leader_partner_id where t.id = r.table_id loop
      perform private.queue_email(e, 'Urgent prayer request at ' || coalesce((select name from churches where id = r.church_id), 'your church'),
        array['<strong>' || who || '</strong> asked for urgent prayer' || case when p_audience = 'group' then ' from their group' else '' end || ':', '“' || private.html(left(r.body, 400)) || '”'],
        'Open Prayer', lnk, 'You get this because you lead in this church on time4god.app.', 'prayer_urgent');
    end loop;
  end if;
  return private.prayer_json(r, me);
end $$;

create or replace function public.prayer_feed(p_tab text default 'church') returns json
language plpgsql security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id(); c record; out json;
begin
  if me is null then raise exception 'Please sign in again.'; end if;
  select * into c from private.my_church_row(me);
  select coalesce(json_agg(private.prayer_json(r, me) order by (r.urgent and r.answered_at is null) desc, r.created_at desc), '[]'::json) into out
  from (select * from prayer_requests r where
    case p_tab
      when 'mine' then r.partner_id = me and r.status <> 'removed'
      when 'all' then r.audience = 'all' and r.status = 'live' and r.expires_at > now()
      when 'group' then r.audience = 'group' and r.status = 'live' and r.expires_at > now() and private.can_see_prayer(r, me)
      when 'sponsor' then r.audience = 'sponsor' and r.sponsor_partner_id = me and r.status = 'live' and r.expires_at > now()
      else r.audience = 'church' and r.status = 'live' and r.expires_at > now() and r.church_id = c.church_id and c.church_id is not null end
    order by r.created_at desc limit 100) r;
  update partners set prayer_seen_at = now() where id = me;
  return out;
end $$;

create or replace function public.prayer_prayed(p_request uuid, p_minutes int default 0) returns json
language plpgsql security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id(); r prayer_requests; n int;
begin
  if me is null then raise exception 'Please sign in again.'; end if;
  select * into r from prayer_requests where id = p_request;
  if r.id is null or not private.can_see_prayer(r, me) or r.status <> 'live' then raise exception 'That prayer request is no longer available.'; end if;
  insert into prayer_prayed (request_id, partner_id, minutes) values (p_request, me, greatest(coalesce(p_minutes, 0), 0))
  on conflict (request_id, partner_id) do update set times = prayer_prayed.times + 1, minutes = prayer_prayed.minutes + greatest(coalesce(p_minutes, 0), 0), last_at = now();
  update prayer_requests set prayed_count = (select count(*) from prayer_prayed where request_id = p_request) where id = p_request returning prayed_count into n;
  return json_build_object('prayed', n);
end $$;

create or replace function public.prayer_update(p_request uuid, p_action text, p_praise text default null) returns boolean
language plpgsql security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id();
begin
  if me is null then raise exception 'Please sign in again.'; end if;
  if p_action = 'answered' then
    update prayer_requests set answered_at = now(), urgent = false, praise = nullif(left(trim(coalesce(p_praise, '')), 500), ''),
      expires_at = greatest(expires_at, now() + interval '14 days') where id = p_request and partner_id = me;
  elsif p_action = 'extend' then
    update prayer_requests set expires_at = now() + interval '30 days' where id = p_request and partner_id = me;
  elsif p_action = 'delete' then
    update prayer_requests set status = 'removed' where id = p_request and partner_id = me;
  else raise exception 'Unknown action.'; end if;
  if not found then raise exception 'You can only change your own requests.'; end if;
  return true;
end $$;

create or replace function public.prayer_report(p_request uuid, p_reason text default null) returns boolean
language plpgsql security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id(); r prayer_requests; e text;
begin
  if me is null then raise exception 'Please sign in again.'; end if;
  select * into r from prayer_requests where id = p_request;
  if r.id is null or not private.can_see_prayer(r, me) then raise exception 'That prayer request is no longer available.'; end if;
  insert into prayer_reports (request_id, partner_id, reason) values (p_request, me, left(p_reason, 300)) on conflict do nothing;
  if found then
    update prayer_requests set report_count = report_count + 1 where id = p_request returning * into r;
    -- Three reports on an all-members request takes it down until an admin looks at it.
    if r.audience = 'all' and r.report_count >= 3 and r.status = 'live' then update prayer_requests set status = 'pending' where id = p_request; end if;
    if r.report_count = 1 then
      for e in select * from private.admin_emails() loop
        perform private.queue_email(e, 'A prayer request was reported', array['A member reported a prayer request. Please take a look.'],
          'Open the Prayer tab', 'https://time4god.app/leader.html#prayer', null, 'prayer_report');
      end loop;
    end if;
  end if;
  return true;
end $$;

-- ---------- leaders and admin ----------
create or replace function public.leader_prayers(p_church uuid) returns json
language plpgsql stable security definer set search_path = public, private as $$
begin
  if not private.leads_church(p_church) then raise exception 'Only this church’s leaders can see its prayer requests.'; end if;
  return (select coalesce(json_agg(json_build_object('id', r.id, 'body', r.body, 'name', private.prayer_name(r), 'audience', r.audience,
      'group', (select name from tables where id = r.table_id), 'urgent', r.urgent, 'answered', r.answered_at is not null, 'prayed', r.prayed_count,
      'reports', r.report_count, 'status', r.status, 'created_at', r.created_at) order by r.urgent desc, r.created_at desc), '[]'::json)
    from prayer_requests r where r.church_id = p_church and r.audience in ('church', 'group') and r.status in ('live', 'hidden') and r.expires_at > now() - interval '30 days');
end $$;

create or replace function public.leader_hide_prayer(p_request uuid, p_hide boolean default true) returns boolean
language plpgsql security definer set search_path = public, private as $$
declare cid uuid;
begin
  select church_id into cid from prayer_requests where id = p_request and audience in ('church', 'group');
  if cid is null or not private.leads_church(cid) then raise exception 'Only this church’s leaders can do that.'; end if;
  update prayer_requests set status = case when p_hide then 'hidden' else 'live' end, reviewed_at = now() where id = p_request;
  return true;
end $$;

create or replace function public.admin_prayers(p_view text default 'pending') returns json
language plpgsql stable security definer set search_path = public, private as $$
begin
  if not private.is_platform_admin() then raise exception 'Only the platform admin can see this.'; end if;
  return json_build_object(
    'counts', json_build_object(
      'pending', (select count(*) from prayer_requests where audience = 'all' and status = 'pending'),
      'urgent', (select count(*) from prayer_requests where audience = 'all' and status = 'pending' and urgent),
      'reported', (select count(*) from prayer_requests where report_count > 0 and status in ('live', 'pending')),
      'live', (select count(*) from prayer_requests where audience = 'all' and status = 'live' and expires_at > now()),
      'giving', (select count(*) from churches where giving_status = 'pending')),
    'items', case
      when p_view = 'giving' then (select coalesce(json_agg(json_build_object('id', c.id, 'church', c.name, 'city', c.city, 'state', c.state,
          'url', c.giving_url, 'cause', c.giving_cause, 'status', c.giving_status, 'note', c.giving_note, 'updated_at', c.giving_updated_at)
          order by (c.giving_status = 'pending') desc, c.giving_updated_at desc), '[]'::json) from churches c where c.giving_status <> 'none')
      else (select coalesce(json_agg(json_build_object('id', r.id, 'body', r.body, 'shows_as', private.prayer_name(r), 'audience', r.audience,
          'member', trim(p.first_name || ' ' || coalesce(p.last_name, '')), 'email', p.email, 'urgent', r.urgent, 'anonymous', r.anonymous,
          'status', r.status, 'reports', r.report_count, 'prayed', r.prayed_count, 'church', (select name from churches where id = r.church_id),
          'reasons', (select json_agg(reason) from prayer_reports x where x.request_id = r.id and reason is not null), 'created_at', r.created_at)
          order by r.urgent desc, r.created_at desc), '[]'::json)
        from prayer_requests r join partners p on p.id = r.partner_id
        where case p_view when 'reported' then r.report_count > 0 and r.status in ('live', 'pending')
                          when 'live' then r.audience = 'all' and r.status = 'live' and r.expires_at > now()
                          when 'hidden' then r.status = 'hidden'
                          else r.audience = 'all' and r.status = 'pending' end) end);
end $$;

create or replace function public.admin_set_prayer(p_request uuid, p_status text) returns boolean
language plpgsql security definer set search_path = public, private as $$
begin
  if not private.is_platform_admin() then raise exception 'Only the platform admin can do that.'; end if;
  if p_status not in ('live', 'hidden') then raise exception 'Choose Approve or Hide.'; end if;
  update prayer_requests set status = p_status, reviewed_at = now(),
    expires_at = case when p_status = 'live' and status = 'pending' then greatest(expires_at, now() + interval '30 days') else expires_at end where id = p_request;
  if not found then raise exception 'Request not found.'; end if;
  return true;
end $$;

-- ---------- church giving links ----------
create or replace function public.church_giving_info(p_church uuid) returns json
language plpgsql stable security definer set search_path = public, private as $$
begin
  if not private.leads_church(p_church) then raise exception 'Only this church’s leaders can see this.'; end if;
  return (select json_build_object('url', giving_url, 'cause', giving_cause, 'status', giving_status, 'note', giving_note) from churches where id = p_church);
end $$;

create or replace function public.set_church_giving(p_church uuid, p_url text, p_cause text) returns json
language plpgsql security definer set search_path = public, private as $$
declare u text := nullif(trim(coalesce(p_url, '')), ''); e text; cn text;
begin
  if not (private.is_church_admin(p_church) or private.is_platform_admin()) then raise exception 'Only a church admin can set the giving link.'; end if;
  if u is not null and u !~* '^https://[^\s/]+\.[^\s]+$' then raise exception 'Use a full web address that starts with https://'; end if;
  update churches set giving_url = u, giving_cause = nullif(left(trim(coalesce(p_cause, '')), 80), ''),
    giving_status = case when u is null then 'none' else 'pending' end, giving_note = null, giving_updated_at = now()
  where id = p_church returning name into cn;
  if u is not null then
    for e in select * from private.admin_emails() loop
      perform private.queue_email(e, 'Giving link to approve: ' || cn, array['<strong>' || private.html(cn) || '</strong> added a giving link:', private.html(u)],
        'Review it', 'https://time4god.app/leader.html#prayer', null, 'giving_review');
    end loop;
  end if;
  return public.church_giving_info(p_church);
end $$;

create or replace function public.admin_set_giving(p_church uuid, p_approve boolean, p_note text default null) returns boolean
language plpgsql security definer set search_path = public, private as $$
begin
  if not private.is_platform_admin() then raise exception 'Only the platform admin can approve giving links.'; end if;
  update churches set giving_status = case when p_approve then 'approved' else 'rejected' end, giving_note = nullif(trim(coalesce(p_note, '')), ''), giving_updated_at = now()
  where id = p_church and giving_url is not null;
  if not found then raise exception 'That church has no giving link.'; end if;
  return true;
end $$;

create or replace function public.my_church_giving() returns json
language sql stable security definer set search_path = public, private as $$
  select json_build_object('church', c.name, 'url', c.giving_url, 'cause', c.giving_cause)
  from churches c where c.id = (select church_id from private.my_church_row(private.my_partner_id())) and c.giving_status = 'approved' and c.giving_url is not null $$;

revoke all on function public.my_prayer_options(), public.post_prayer(text, text, boolean, boolean), public.prayer_feed(text),
  public.prayer_prayed(uuid, int), public.prayer_update(uuid, text, text), public.prayer_report(uuid, text), public.leader_prayers(uuid),
  public.leader_hide_prayer(uuid, boolean), public.admin_prayers(text), public.admin_set_prayer(uuid, text), public.church_giving_info(uuid),
  public.set_church_giving(uuid, text, text), public.admin_set_giving(uuid, boolean, text), public.my_church_giving() from public, anon;
grant execute on function public.my_prayer_options(), public.post_prayer(text, text, boolean, boolean), public.prayer_feed(text),
  public.prayer_prayed(uuid, int), public.prayer_update(uuid, text, text), public.prayer_report(uuid, text), public.leader_prayers(uuid),
  public.leader_hide_prayer(uuid, boolean), public.admin_prayers(text), public.admin_set_prayer(uuid, text), public.church_giving_info(uuid),
  public.set_church_giving(uuid, text, text), public.admin_set_giving(uuid, boolean, text), public.my_church_giving() to authenticated;
