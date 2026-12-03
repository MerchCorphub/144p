-- 0045 Sign-up fixes
-- 1) A short only counts a "join" for accounts created after the person opened the link (an existing member
--    watching a short no longer counts). Corrects the one existing member who was counted by mistake.
-- 2) Admin can see sign-ups still waiting for email confirmation and confirm them by hand.

create or replace function public.claim_referral(p_ref text, p_short text, p_seen_ms bigint) returns boolean
language plpgsql security definer set search_path = public, private as $$
declare me uuid := private.my_partner_id(); inviter uuid; sid uuid; p partners; seen timestamptz;
begin
  if me is null then return false; end if;
  select * into p from partners where id = me;
  seen := case when p_seen_ms is not null then to_timestamp(p_seen_ms / 1000.0) end;
  if p.referred_at is not null then return false; end if;
  -- Only brand-new accounts: made after the link was opened (or within the last day for older app versions).
  if p.created_at < coalesce(seen - interval '10 minutes', now() - interval '1 day') then return false; end if;
  select id into inviter from partners where ref_code = upper(trim(coalesce(p_ref, '')));
  select id into sid from shorts where slug = lower(trim(coalesce(p_short, '')));
  if inviter is null and sid is null then return false; end if;
  if inviter = me then inviter := null; end if;
  update partners set referred_by = inviter, referred_short = sid, referred_at = now() where id = me;
  if sid is not null then update shorts set joins = joins + 1 where id = sid; end if;
  return true;
end $$;
revoke all on function public.claim_referral(text, text, bigint) from public, anon;
grant execute on function public.claim_referral(text, text, bigint) to authenticated;

-- Older app versions call the two-argument form; send them through the same rules.
create or replace function public.claim_referral(p_ref text, p_short text default null) returns boolean
language sql security definer set search_path = public, private as $$ select public.claim_referral(p_ref, p_short, null::bigint) $$;

-- Undo credit given to members who already had an account well before they opened a short, then recount.
update partners set referred_by = null, referred_short = null, referred_at = null
where referred_at is not null and created_at < referred_at - interval '1 day';
update shorts set joins = (select count(*) from partners p where p.referred_short = shorts.id);

create or replace function public.admin_pending_signups() returns json
language plpgsql stable security definer set search_path = public, private as $$
begin
  if not private.is_platform_admin() then raise exception 'Only the platform admin can see this.'; end if;
  return (select coalesce(json_agg(json_build_object('id', u.id, 'email', u.email, 'created_at', u.created_at, 'sent_at', u.confirmation_sent_at,
      'name', trim(coalesce(u.raw_user_meta_data->>'first_name', '') || ' ' || coalesce(u.raw_user_meta_data->>'last_name', ''))) order by u.created_at desc), '[]'::json)
    from auth.users u where u.email_confirmed_at is null and u.created_at > now() - interval '60 days');
end $$;

create or replace function public.admin_confirm_signup(p_user uuid) returns boolean
language plpgsql security definer set search_path = public, private as $$
begin
  if not private.is_platform_admin() then raise exception 'Only the platform admin can confirm sign-ups.'; end if;
  update auth.users set email_confirmed_at = now() where id = p_user and email_confirmed_at is null;
  if not found then raise exception 'That sign-up is already confirmed or no longer exists.'; end if;
  insert into audit_logs(action, resource_type) values ('signup.confirmed_by_admin', 'user');
  return true;
end $$;
revoke all on function public.admin_pending_signups(), public.admin_confirm_signup(uuid) from public, anon;
grant execute on function public.admin_pending_signups(), public.admin_confirm_signup(uuid) to authenticated;
