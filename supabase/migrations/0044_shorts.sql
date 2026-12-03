-- 0044 Shareable shorts
-- The admin uploads short videos. Each has a public watch link (time4god.app/watch.html?v=<slug>) that anyone can open
-- from a text message; it ends with a "Join free" button. Members share links that carry their referral code, and
-- new accounts that join from a link are credited to the member who shared it.

alter table public.partners add column if not exists ref_code text unique;
alter table public.partners add column if not exists referred_by uuid references public.partners(id) on delete set null;
alter table public.partners add column if not exists referred_short uuid;
alter table public.partners add column if not exists referred_at timestamptz;

create table if not exists public.shorts (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique default lower(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8)),
  title text not null,
  caption text,
  video_path text not null,
  poster_url text,
  duration_sec int,
  status text not null default 'live' check (status in ('live', 'archived')),
  sort int not null default 0,
  views int not null default 0,
  joins int not null default 0,
  created_by uuid references public.partners(id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.shorts enable row level security;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('shorts', 'shorts', true, 52428800, array['video/mp4', 'video/quicktime', 'video/webm', 'image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'shorts_admin_insert') then
    create policy shorts_admin_insert on storage.objects for insert to authenticated
      with check (bucket_id = 'shorts' and private.is_platform_admin());
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'shorts_admin_update') then
    create policy shorts_admin_update on storage.objects for update to authenticated using (bucket_id = 'shorts' and private.is_platform_admin());
  end if;
end $$;

create or replace function private.short_url(p text) returns text language sql stable as $$
  select 'https://hevkjegnogadwybbmwjx.supabase.co/storage/v1/object/public/shorts/' || p $$;

-- Public: what the watch page needs. Counts a view. Safe to call signed out.
create or replace function public.public_short(p_slug text, p_ref text default null, p_count boolean default true) returns json
language plpgsql security definer set search_path = public, private as $$
declare s shorts; inv text;
begin
  select * into s from shorts where slug = lower(trim(p_slug)) and status = 'live';
  if s.id is null then return null; end if;
  if p_count then update shorts set views = views + 1 where id = s.id; end if;
  select nullif(initcap(trim(first_name)), '') into inv from partners where ref_code = upper(trim(coalesce(p_ref, ''))) and coalesce(p_ref, '') <> '';
  return json_build_object('slug', s.slug, 'title', s.title, 'caption', s.caption, 'video', private.short_url(s.video_path), 'poster', s.poster_url, 'inviter', inv,
    'more', (select coalesce(json_agg(json_build_object('slug', x.slug, 'title', x.title, 'poster', x.poster_url) order by x.sort, x.created_at desc), '[]'::json)
      from (select * from shorts where status = 'live' and id <> s.id order by sort, created_at desc limit 6) x));
end $$;

create or replace function public.my_ref_code() returns text
language plpgsql security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id(); c text;
begin
  if me is null then return null; end if;
  select ref_code into c from partners where id = me;
  while c is null loop
    c := upper(substr(translate(md5(random()::text || clock_timestamp()::text || me::text), '01', ''), 1, 6));
    if length(c) < 6 or exists (select 1 from partners where ref_code = c) then c := null; else update partners set ref_code = c where id = me; end if;
  end loop;
  return c;
end $$;

create or replace function public.shorts_for_me() returns json
language plpgsql security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id();
begin
  if me is null then return null; end if;
  return json_build_object('ref', public.my_ref_code(),
    'joined', (select count(*) from partners where referred_by = me),
    'items', (select coalesce(json_agg(json_build_object('slug', s.slug, 'title', s.title, 'caption', s.caption, 'video', private.short_url(s.video_path), 'poster', s.poster_url)
      order by s.sort, s.created_at desc), '[]'::json) from shorts s where s.status = 'live'));
end $$;

-- Called once by a brand-new account that arrived from a shared link.
create or replace function public.claim_referral(p_ref text, p_short text default null) returns boolean
language plpgsql security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id(); inviter uuid; sid uuid; p partners;
begin
  if me is null then return false; end if;
  select * into p from partners where id = me;
  if p.referred_at is not null or p.created_at < now() - interval '7 days' then return false; end if;
  select id into inviter from partners where ref_code = upper(trim(coalesce(p_ref, '')));
  select id into sid from shorts where slug = lower(trim(coalesce(p_short, '')));
  if inviter is null and sid is null then return false; end if;
  if inviter = me then inviter := null; end if;
  update partners set referred_by = inviter, referred_short = sid, referred_at = now() where id = me;
  if sid is not null then update shorts set joins = joins + 1 where id = sid; end if;
  return true;
end $$;

-- ---------- admin ----------
create or replace function public.admin_shorts() returns json
language plpgsql stable security definer set search_path = public, private as $$
begin
  if not private.is_platform_admin() then raise exception 'Only the platform admin can see this.'; end if;
  return json_build_object(
    'items', (select coalesce(json_agg(json_build_object('id', s.id, 'slug', s.slug, 'title', s.title, 'caption', s.caption, 'video', private.short_url(s.video_path),
        'poster', s.poster_url, 'status', s.status, 'sort', s.sort, 'views', s.views, 'joins', s.joins, 'created_at', s.created_at)
      order by (s.status = 'live') desc, s.sort, s.created_at desc), '[]'::json) from shorts s),
    'top_sharers', (select coalesce(json_agg(x order by x.joined desc), '[]'::json) from (
      select trim(r.first_name || ' ' || coalesce(r.last_name, '')) as name, r.email, count(*) as joined
      from partners p join partners r on r.id = p.referred_by group by r.id, r.first_name, r.last_name, r.email order by count(*) desc limit 10) x));
end $$;

create or replace function public.admin_save_short(p_id uuid, p_title text, p_caption text, p_video_path text, p_poster_url text, p_sort int default 0, p_status text default 'live') returns json
language plpgsql security definer set search_path = public, private as $$
declare s shorts;
begin
  if not private.is_platform_admin() then raise exception 'Only the platform admin can add shorts.'; end if;
  if coalesce(trim(p_title), '') = '' then raise exception 'Add a title.'; end if;
  if p_id is null and coalesce(p_video_path, '') = '' then raise exception 'Upload the video first.'; end if;
  if p_id is null then
    insert into shorts (title, caption, video_path, poster_url, sort, status, created_by)
    values (left(trim(p_title), 100), nullif(left(trim(coalesce(p_caption, '')), 300), ''), p_video_path, nullif(p_poster_url, ''), coalesce(p_sort, 0),
      case when p_status = 'archived' then 'archived' else 'live' end, private.my_partner_id()) returning * into s;
  else
    update shorts set title = left(trim(p_title), 100), caption = nullif(left(trim(coalesce(p_caption, '')), 300), ''),
      video_path = coalesce(nullif(p_video_path, ''), video_path), poster_url = coalesce(nullif(p_poster_url, ''), poster_url), sort = coalesce(p_sort, 0),
      status = case when p_status = 'archived' then 'archived' else 'live' end where id = p_id returning * into s;
    if s.id is null then raise exception 'Short not found.'; end if;
  end if;
  return json_build_object('id', s.id, 'slug', s.slug);
end $$;

revoke all on function public.my_ref_code(), public.shorts_for_me(), public.claim_referral(text, text), public.admin_shorts(),
  public.admin_save_short(uuid, text, text, text, text, int, text) from public, anon;
grant execute on function public.my_ref_code(), public.shorts_for_me(), public.claim_referral(text, text), public.admin_shorts(),
  public.admin_save_short(uuid, text, text, text, text, int, text) to authenticated;
grant execute on function public.public_short(text, text, boolean) to anon, authenticated;
