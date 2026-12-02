-- 0043 Email the admins about every prayer request that waits for approval (not only urgent ones)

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
  if p_audience = 'all' then
    for e in select * from private.admin_emails() loop
      perform private.queue_email(e, case when r.urgent then 'URGENT prayer request waiting for approval' else 'Prayer request waiting for approval' end,
        array[case when r.urgent then 'An <strong>urgent</strong> prayer request' else 'A new prayer request' end || ' for all members is waiting for your approval.',
              '<strong>' || who || '</strong>' || case when r.anonymous then ' (posted anonymously)' else '' end || ': “' || private.html(left(r.body, 400)) || '”'],
        'Review it now', 'https://time4god.app/leader.html#prayer', null, case when r.urgent then 'prayer_urgent' else 'prayer_pending' end);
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


-- One catch-up email for requests that were already waiting before this change.
do $$ declare n int; e text;
begin
  select count(*) into n from prayer_requests where audience = 'all' and status = 'pending';
  if n > 0 then
    for e in select * from private.admin_emails() loop
      perform private.queue_email(e, n || ' prayer request' || case when n > 1 then 's' else '' end || ' waiting for approval',
        array[n || ' prayer request' || case when n > 1 then 's are' else ' is' end || ' waiting for your approval in Prayer approvals.', 'From now on you’ll get an email each time a request for all members is posted.'],
        'Review now', 'https://time4god.app/leader.html#prayer', null, 'prayer_pending');
    end loop;
  end if;
end $$;
