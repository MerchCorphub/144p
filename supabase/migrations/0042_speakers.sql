-- 0042 Featured guest speakers
-- The platform admin and church leaders add speaker talks (uploaded audio or a link). Every talk needs a signed
-- speaker release uploaded with it, and the platform admin approves it before members can hear it.
-- Admin talks reach everyone (free or paid-only, the admin decides). Church/group talks reach paid members of that church or group.

create table if not exists public.speakers (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  speaker_name text not null,
  bio text,
  description text,
  photo_url text,
  media_kind text not null default 'link' check (media_kind in ('upload', 'link')),
  audio_path text,
  link_url text,
  minutes int check (minutes between 1 and 600),
  scope text not null default 'global' check (scope in ('global', 'church', 'group')),
  church_id uuid references public.churches(id) on delete cascade,
  table_id uuid references public.tables(id) on delete set null,
  access text not null default 'paid' check (access in ('free', 'paid')),
  feature_from date,
  feature_until date,
  release_path text,
  release_signed_by text,
  status text not null default 'draft' check (status in ('draft', 'pending', 'approved', 'rejected', 'archived')),
  admin_note text,
  created_by uuid references public.partners(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  approved_at timestamptz
);
alter table public.speakers enable row level security;

create table if not exists public.speaker_listens (
  speaker_id uuid not null references public.speakers(id) on delete cascade,
  partner_id uuid not null references public.partners(id) on delete cascade,
  minutes int not null default 0,
  plays int not null default 1,
  last_at timestamptz not null default now(),
  primary key (speaker_id, partner_id)
);
alter table public.speaker_listens enable row level security;

-- ---------- storage ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('speaker-audio', 'speaker-audio', false, 52428800, array['audio/mpeg', 'audio/mp3', 'audio/mp4', 'audio/x-m4a', 'audio/aac', 'audio/wav', 'audio/x-wav', 'audio/ogg']),
       ('speaker-photos', 'speaker-photos', true, 5242880, array['image/jpeg', 'image/png', 'image/webp']),
       ('speaker-releases', 'speaker-releases', false, 10485760, array['application/pdf', 'image/jpeg', 'image/png', 'image/heic', 'image/webp'])
on conflict (id) do nothing;

create or replace function private.leads_any_church() returns boolean
language sql stable security definer set search_path = public, private as $$
  select private.is_platform_admin() or exists (select 1 from role_assignments where user_id = auth.uid()
    and role in ('church_admin', 'table_leader', 'account_manager') and church_id is not null and verified_at is not null and revoked_at is null) $$;

create or replace function private.paid_member(pid uuid) returns boolean
language sql stable security definer set search_path = public, private as $$
  select pid is not null and (private.paid_access_base(pid) or private.family_access(pid)) $$;

create or replace function private.can_hear(s speakers, me uuid) returns boolean
language sql stable security definer set search_path = public, private as $$
  select s.status = 'approved' and (
    (s.scope = 'global' and (s.access = 'free' and me is not null or private.paid_member(me)))
    or (s.scope = 'church' and private.paid_member(me) and exists (select 1 from memberships m where m.partner_id = me and m.church_id = s.church_id and m.status = 'verified'))
    or (s.scope = 'group' and private.paid_member(me) and (exists (select 1 from memberships m where m.partner_id = me and m.table_id = s.table_id and m.status = 'verified')
        or exists (select 1 from tables t where t.id = s.table_id and t.leader_partner_id = me))))
  or private.is_platform_admin() or (s.church_id is not null and private.leads_church(s.church_id)) $$;

create or replace function private.can_hear_path(p_name text) returns boolean
language sql stable security definer set search_path = public, private as $$
  select private.is_platform_admin() or split_part(p_name, '/', 1) = auth.uid()::text
    or exists (select 1 from speakers s where s.audio_path = p_name and private.can_hear(s, private.my_partner_id())) $$;

do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'speaker_media_insert') then
    create policy speaker_media_insert on storage.objects for insert to authenticated
      with check (bucket_id in ('speaker-audio', 'speaker-photos', 'speaker-releases') and private.leads_any_church() and split_part(name, '/', 1) = auth.uid()::text);
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'speaker_media_update') then
    create policy speaker_media_update on storage.objects for update to authenticated
      using (bucket_id in ('speaker-audio', 'speaker-photos', 'speaker-releases') and split_part(name, '/', 1) = auth.uid()::text);
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'speaker_audio_read') then
    create policy speaker_audio_read on storage.objects for select to authenticated using (bucket_id = 'speaker-audio' and private.can_hear_path(name));
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'speaker_release_read') then
    create policy speaker_release_read on storage.objects for select to authenticated
      using (bucket_id = 'speaker-releases' and (private.is_platform_admin() or split_part(name, '/', 1) = auth.uid()::text));
  end if;
end $$;

-- ---------- members ----------
create or replace function private.speaker_json(s speakers, me uuid) returns json
language sql stable security definer set search_path = public, private as $$
  select json_build_object('id', s.id, 'title', s.title, 'speaker', s.speaker_name, 'bio', s.bio, 'description', s.description, 'photo', s.photo_url,
    'kind', s.media_kind, 'minutes', s.minutes, 'scope', s.scope, 'access', s.access,
    'where', case s.scope when 'church' then (select name from churches where id = s.church_id) when 'group' then (select name from tables where id = s.table_id) else null end,
    'locked', not private.can_hear(s, me),
    'audio_path', case when private.can_hear(s, me) then s.audio_path end, 'link', case when private.can_hear(s, me) then s.link_url end,
    'featured', s.scope = 'global' and s.feature_from is not null and s.feature_from <= current_date and (s.feature_until is null or s.feature_until >= current_date),
    'listened', coalesce((select minutes from speaker_listens l where l.speaker_id = s.id and l.partner_id = me), 0), 'approved_at', s.approved_at) $$;

create or replace function public.speakers_for_me() returns json
language plpgsql stable security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id(); c record;
begin
  if me is null then return null; end if;
  select * into c from private.my_church_row(me);
  return (select coalesce(json_agg(private.speaker_json(s, me) order by
      (s.scope = 'global' and s.feature_from is not null and s.feature_from <= current_date and (s.feature_until is null or s.feature_until >= current_date)) desc,
      coalesce(s.feature_from, s.approved_at::date) desc nulls last), '[]'::json)
    from speakers s where s.status = 'approved' and (s.feature_from is null or s.feature_from <= current_date)
      and (s.scope = 'global' or (s.scope = 'church' and s.church_id = c.church_id) or (s.scope = 'group' and s.table_id = c.table_id and c.table_id is not null)));
end $$;

create or replace function public.speaker_listened(p_speaker uuid, p_minutes int) returns boolean
language plpgsql security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id(); s speakers;
begin
  if me is null then raise exception 'Please sign in again.'; end if;
  select * into s from speakers where id = p_speaker;
  if s.id is null or not private.can_hear(s, me) then raise exception 'That talk isn’t available on your account.'; end if;
  insert into speaker_listens (speaker_id, partner_id, minutes) values (p_speaker, me, greatest(coalesce(p_minutes, 0), 0))
  on conflict (speaker_id, partner_id) do update set minutes = speaker_listens.minutes + greatest(coalesce(p_minutes, 0), 0), plays = speaker_listens.plays + 1, last_at = now();
  return true;
end $$;

-- ---------- leaders and admin ----------
create or replace function public.my_speaker_scopes() returns json
language sql stable security definer set search_path = public, private as $$
  select json_build_object('admin', private.is_platform_admin(),
    'churches', (select coalesce(json_agg(json_build_object('id', c.id, 'name', c.name,
        'groups', (select coalesce(json_agg(json_build_object('id', t.id, 'name', t.name) order by t.name), '[]'::json) from tables t where t.church_id = c.id and coalesce(t.status, 'active') <> 'archived')) order by c.name), '[]'::json)
      from churches c where private.leads_church(c.id) and (private.is_platform_admin() is false or exists (select 1 from role_assignments r where r.user_id = auth.uid() and r.church_id = c.id and r.revoked_at is null)))) $$;

create or replace function private.speaker_admin_json(s speakers) returns json
language sql stable security definer set search_path = public, private as $$
  select json_build_object('id', s.id, 'title', s.title, 'speaker', s.speaker_name, 'bio', s.bio, 'description', s.description, 'photo', s.photo_url,
    'kind', s.media_kind, 'audio_path', s.audio_path, 'link', s.link_url, 'minutes', s.minutes, 'scope', s.scope, 'church_id', s.church_id, 'table_id', s.table_id,
    'church', (select name from churches where id = s.church_id), 'group', (select name from tables where id = s.table_id),
    'access', s.access, 'feature_from', s.feature_from, 'feature_until', s.feature_until, 'release_path', s.release_path, 'release_signed_by', s.release_signed_by,
    'status', s.status, 'admin_note', s.admin_note, 'updated_at', s.updated_at, 'approved_at', s.approved_at,
    'added_by', (select trim(first_name || ' ' || coalesce(last_name, '')) from partners where id = s.created_by),
    'listeners', (select count(*) from speaker_listens where speaker_id = s.id), 'listen_minutes', (select coalesce(sum(minutes), 0) from speaker_listens where speaker_id = s.id)) $$;

create or replace function public.save_speaker(p jsonb, p_submit boolean default false) returns json
language plpgsql security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id(); adm boolean := private.is_platform_admin(); s speakers; sid uuid := nullif(p->>'id', '')::uuid;
  sc text := coalesce(p->>'scope', 'global'); cid uuid := nullif(p->>'church_id', '')::uuid; tid uuid := nullif(p->>'table_id', '')::uuid; e text;
  kind text := coalesce(p->>'kind', 'link'); lnk text := nullif(trim(coalesce(p->>'link', '')), ''); ap text := nullif(p->>'audio_path', ''); rp text := nullif(p->>'release_path', '');
begin
  if me is null then raise exception 'Please sign in again.'; end if;
  if sid is not null then select * into s from speakers where id = sid; if s.id is null then raise exception 'Talk not found.'; end if;
    if not (adm or (s.church_id is not null and private.leads_church(s.church_id))) then raise exception 'You can only edit your church’s talks.'; end if; end if;
  if sc = 'global' and not adm then raise exception 'Only the time4god team can post talks for everyone.'; end if;
  if sc in ('church', 'group') then
    if cid is null or not private.leads_church(cid) then raise exception 'Pick a church you lead.'; end if;
    if sc = 'group' and (tid is null or not exists (select 1 from tables where id = tid and church_id = cid)) then raise exception 'Pick one of your church’s groups.'; end if;
  else cid := null; tid := null; end if;
  if coalesce(trim(p->>'title'), '') = '' or coalesce(trim(p->>'speaker'), '') = '' then raise exception 'Add the talk title and the speaker’s name.'; end if;
  if lnk is not null and lnk !~* '^https://[^\s/]+\.[^\s]+$' then raise exception 'Use a full link that starts with https://'; end if;
  if ap is not null and split_part(ap, '/', 1) <> auth.uid()::text and not adm and (s.id is null or ap is distinct from s.audio_path) then raise exception 'Upload the audio again.'; end if;
  if p_submit then
    if kind = 'upload' and ap is null then raise exception 'Upload the audio file first.'; end if;
    if kind = 'link' and lnk is null then raise exception 'Add the link to the talk.'; end if;
    if rp is null then raise exception 'Upload the signed speaker release first.'; end if;
    if coalesce(trim(p->>'release_signed_by'), '') = '' then raise exception 'Type the name of the person who signed the release.'; end if;
  end if;
  if sid is null then insert into speakers (title, speaker_name, created_by, status) values ('x', 'x', me, 'draft') returning id into sid; end if;
  update speakers set title = left(trim(p->>'title'), 120), speaker_name = left(trim(p->>'speaker'), 80), bio = nullif(left(trim(coalesce(p->>'bio', '')), 600), ''),
    description = nullif(left(trim(coalesce(p->>'description', '')), 1000), ''), photo_url = nullif(p->>'photo', ''),
    media_kind = case when kind = 'upload' then 'upload' else 'link' end, audio_path = ap, link_url = lnk,
    minutes = nullif(p->>'minutes', '')::int, scope = sc, church_id = cid, table_id = tid,
    access = case when sc = 'global' and p->>'access' = 'free' then 'free' else 'paid' end,
    feature_from = nullif(p->>'feature_from', '')::date, feature_until = nullif(p->>'feature_until', '')::date,
    release_path = rp, release_signed_by = nullif(left(trim(coalesce(p->>'release_signed_by', '')), 120), ''),
    status = case when p_submit then (case when adm then 'approved' else 'pending' end) when status in ('approved', 'pending') then 'pending' else 'draft' end,
    approved_at = case when p_submit and adm then now() else approved_at end, admin_note = case when p_submit then null else admin_note end, updated_at = now()
  where id = sid returning * into s;
  if s.status = 'pending' then
    for e in select * from private.admin_emails() loop
      perform private.queue_email(e, 'Speaker talk to approve: ' || s.title,
        array['<strong>' || private.html(s.speaker_name) || '</strong> · ' || private.html(s.title) || ' was sent for approval' ||
          coalesce(' by ' || private.html((select name from churches where id = s.church_id)), '') || '.', 'Please check the signed release before approving.'],
        'Review it', 'https://time4god.app/admin.html#speakers', null, 'speaker_review');
    end loop;
  end if;
  return private.speaker_admin_json(s);
end $$;

create or replace function public.leader_speakers(p_church uuid) returns json
language plpgsql stable security definer set search_path = public, private as $$
begin
  if not private.leads_church(p_church) then raise exception 'Only this church’s leaders can see its talks.'; end if;
  return (select coalesce(json_agg(private.speaker_admin_json(s) order by s.updated_at desc), '[]'::json) from speakers s where s.church_id = p_church and s.status <> 'archived');
end $$;

create or replace function public.admin_speakers(p_view text default 'pending') returns json
language plpgsql stable security definer set search_path = public, private as $$
begin
  if not private.is_platform_admin() then raise exception 'Only the platform admin can see this.'; end if;
  return json_build_object('counts', json_build_object('pending', (select count(*) from speakers where status = 'pending'),
      'global', (select count(*) from speakers where scope = 'global' and status in ('draft', 'approved', 'rejected')),
      'church', (select count(*) from speakers where scope <> 'global' and status in ('approved', 'rejected')),
      'archived', (select count(*) from speakers where status = 'archived')),
    'items', (select coalesce(json_agg(private.speaker_admin_json(s) order by s.feature_from desc nulls last, s.updated_at desc), '[]'::json) from speakers s
      where case p_view when 'global' then s.scope = 'global' and s.status in ('draft', 'approved', 'rejected')
                        when 'church' then s.scope <> 'global' and s.status in ('approved', 'rejected')
                        when 'archived' then s.status = 'archived' else s.status = 'pending' end));
end $$;

create or replace function public.set_speaker_status(p_speaker uuid, p_status text, p_note text default null) returns boolean
language plpgsql security definer set search_path = public, private as $$
declare s speakers; e text;
begin
  select * into s from speakers where id = p_speaker;
  if s.id is null then raise exception 'Talk not found.'; end if;
  if p_status = 'archived' then
    if not (private.is_platform_admin() or (s.church_id is not null and private.leads_church(s.church_id))) then raise exception 'You can’t remove this talk.'; end if;
  elsif not private.is_platform_admin() then raise exception 'Only the platform admin can approve talks.';
  elsif p_status = 'approved' and (s.release_path is null or (s.media_kind = 'upload' and s.audio_path is null) or (s.media_kind = 'link' and s.link_url is null)) then
    raise exception 'This talk is missing its audio or signed release.';
  elsif p_status not in ('approved', 'rejected') then raise exception 'Choose Approve or Send back.'; end if;
  update speakers set status = p_status, admin_note = nullif(trim(coalesce(p_note, '')), ''), approved_at = case when p_status = 'approved' then now() else approved_at end, updated_at = now() where id = p_speaker;
  if p_status in ('approved', 'rejected') and s.created_by is not null then
    select email into e from partners where id = s.created_by;
    perform private.queue_email(e, case when p_status = 'approved' then 'Your speaker talk is live' else 'Your speaker talk needs changes' end,
      array[private.html(s.speaker_name) || ' · ' || private.html(s.title) || case when p_status = 'approved' then ' is approved and members can listen now.' else ' was sent back.' end]
        || case when nullif(trim(coalesce(p_note, '')), '') is not null then array['Note from the time4god team: ' || private.html(p_note)] else array[]::text[] end,
      'Open the Leader Console', 'https://time4god.app/leader.html#speakers', null, 'speaker_status');
  end if;
  return true;
end $$;

revoke all on function public.speakers_for_me(), public.speaker_listened(uuid, int), public.my_speaker_scopes(), public.save_speaker(jsonb, boolean),
  public.leader_speakers(uuid), public.admin_speakers(text), public.set_speaker_status(uuid, text, text) from public, anon;
grant execute on function public.speakers_for_me(), public.speaker_listened(uuid, int), public.my_speaker_scopes(), public.save_speaker(jsonb, boolean),
  public.leader_speakers(uuid), public.admin_speakers(text), public.set_speaker_status(uuid, text, text) to authenticated;
