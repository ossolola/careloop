-- CareLoop care-team dashboard backend, called by workflow 5 (the dashboard never talks to Supabase directly).
-- Run in the Supabase SQL editor after the other function files. Safe to re-run.
--
-- care_team(staff_id, pin_or_token, action, payload)
--   staff (no login), login (PIN in, session token out), logout, overview, case, approve, book, attendance, outcome, note,
--   referral_respond (accept or decline a referral), refer_again (coordinator sends a declined referral elsewhere),
--   ask and answer (one clinician asks another a question about the case, gap 4),
--   confirm (record the confirmatory test result, gap 6; needed before a doctor closes a case that has one),
--   reports (timing, funnel and drop-off, gaps 9 and 10), after_visit_done (followed up a patient unsure after the visit, gap 11)
--   Only family doctors may approve patient messages or close a case with an outcome.
--   The coordinator sees every case. A doctor only sees cases where they are the patient's family doctor
--   or the doctor the patient was referred to. Staff at a receiving service (role service-staff) only see
--   cases referred to their service, and can accept or decline, book, record attendance and add notes.
--   This is checked here, not just hidden in the page.

insert into practitioners (id, name, role, clinic_id)
values ('coord-01', 'Layla Demo', 'coordinator', null)
on conflict (id) do nothing;

-- One demo sign-in per receiving service (gap 5)
-- (only for services that exist, so this file also runs on an empty database)
insert into practitioners (id, name, role, clinic_id, service_id)
select v.id, v.name, v.role, null, v.service_id from (values
  ('staff-teleconsult', 'Teleconsult desk (Demo)',      'service-staff', null, 'svc-teleconsult'),
  ('staff-gastro-1',    'Endoscopy Unit desk (Demo)',   'service-staff', null, 'svc-gastro-1'),
  ('staff-gastro-2',    'Day Surgery desk (Demo)',      'service-staff', null, 'svc-gastro-2'),
  ('staff-colpo',       'Women''s Health desk (Demo)',  'service-staff', null, 'svc-colpo'),
  ('staff-gynonc',      'Gynae-Oncology desk (Demo)',   'service-staff', null, 'svc-gynonc'),
  ('staff-breast',      'Breast Assessment desk (Demo)', 'service-staff', null, 'svc-breast'),
  ('staff-breast-2',    'Imaging Centre desk (Demo)',   'service-staff', null, 'svc-breast-2')
) as v(id, name, role, clinic_id, service_id)
where exists (select 1 from services s where s.id = v.service_id)
on conflict (id) do update set name = excluded.name, role = excluded.role, service_id = excluded.service_id;

insert into settings (key, value) values ('staff_pin', '2026') on conflict (key) do nothing;

create or replace function team_case_row(p_case_id bigint) returns jsonb
language sql stable set search_path = public as $$
  select jsonb_build_object(
    'case_id', c.id, 'priority', c.priority, 'status', c.status, 'route', c.route,
    'patient', p.given_name || ' ' || p.family_name, 'mrn', p.mrn,
    'age', date_part('year', age(p.birth_date))::int, 'sex', p.gender,
    'clinic', cl.name, 'family_doctor', pr.name, 'gp_id', p.gp_id,
    'findings', (select string_agg(f.value_text, ', ' order by f.priority) from case_findings f where f.case_id = c.id),
    'due_at', c.due_at, 'deadline', fmt_date(c.due_at), 'overdue', c.due_at < now() and c.status not in ('closed', 'lost'),
    'opened_at', c.opened_at, 'contact_flag', c.contact_flag, 'test_case_id', c.test_case_id, 'understood_at', c.understood_at,
    'referral', (select jsonb_build_object('id', r.id, 'to', coalesce(rp.name, rs.name), 'acceptance', r.acceptance, 'status', r.status)
                   from referrals r left join practitioners rp on rp.id = r.practitioner_id left join services rs on rs.id = r.service_id
                  where r.case_id = c.id order by (r.status <> 'cancelled') desc, r.id desc limit 1),
    'escalation_reason', (select a.detail->>'reason' from audit_log a where a.case_id = c.id and a.action = 'case.escalated' order by a.id desc limit 1)
  )
  from cases c join patients p on p.id = c.patient_id
  left join clinics cl on cl.id = p.clinic_id
  left join practitioners pr on pr.id = p.gp_id
  where c.id = p_case_id
$$;

create or replace function team_case_detail(p_case_id bigint) returns jsonb
language sql stable set search_path = public as $$
  select team_case_row(c.id) || jsonb_build_object(
    'outcome', c.outcome, 'closed_at', c.closed_at,
    'confirm', jsonb_build_object('needed', confirm_test_for(c.id), 'test', c.confirm_test, 'result', c.confirm_result,
                                  'finding', c.confirm_finding, 'at', c.confirm_at, 'by', (select name from practitioners where id = c.confirm_by)),
    'contact', jsonb_build_object('mrn', p.mrn, 'birth_date', p.birth_date, 'phone', p.phone, 'email', p.email, 'consent', p.consent_status, 'district', p.district, 'language', p.language, 'texts', p.text_channel),
    'plan', pl.name,
    'findings_list', (select jsonb_agg(jsonb_build_object('rule_code', f.rule_code, 'priority', f.priority, 'value', f.value_text, 'target_days', f.target_days) order by f.priority)
                        from case_findings f where f.case_id = c.id),
    'referrals', (select jsonb_agg(jsonb_build_object('id', r.id, 'to', coalesce(pr.name, s.name), 'mode', r.mode, 'status', r.status,
                                   'in_network', r.in_network, 'reason', r.reason, 'appointment_at', r.appointment_at, 'video_url', r.video_url,
                                   'practitioner_id', r.practitioner_id, 'service_id', r.service_id, 'created_at', r.created_at,
                                   'acceptance', r.acceptance, 'responded_at', r.responded_at, 'decline_reason', r.decline_reason,
                                   'responded_by', case when r.responded_by like 'system:%' then 'CareLoop' else coalesce(rb.name, r.responded_by) end) order by r.id)
                    from referrals r left join practitioners pr on pr.id = r.practitioner_id left join services s on s.id = r.service_id
                    left join practitioners rb on rb.id = r.responded_by
                   where r.case_id = c.id),
    -- Where a declined referral could go instead: same kind of service, not one that already said no
    'refer_options', (select jsonb_agg(jsonb_build_object('id', s2.id, 'name', s2.name, 'in_network', pl.network = any(s2.networks)) order by (pl.network = any(s2.networks)) desc, s2.name)
                        from services s2
                       where s2.type in (select s1.type from referrals r1 join services s1 on s1.id = r1.service_id where r1.case_id = c.id and r1.acceptance = 'declined')
                         and s2.id not in (select r2.service_id from referrals r2 where r2.case_id = c.id and r2.service_id is not null)),
    'messages', (select jsonb_agg(jsonb_build_object('id', m.id, 'kind', m.kind, 'channel', m.channel, 'body', m.body, 'drafted_by', m.drafted_by,
                                  'status', m.status, 'approved_by', ap.name, 'sent_at', m.sent_at, 'created_by_ai', m.drafted_by = 'gemini',
                                  'language', m.language, 'body_en', m.body_en,
                                  'text', (select jsonb_build_object('channel', t.channel, 'status', t.status, 'error', t.error) from text_outbox t
                                            where t.message_id = m.id order by t.id desc limit 1)) order by m.id)
                   from messages m left join practitioners ap on ap.id = m.approved_by where m.case_id = c.id),
    'questions', (select jsonb_agg(jsonb_build_object('id', q.id, 'asked_by', qa.name, 'asked_by_id', q.asked_by, 'asked_to', qt.name, 'asked_to_id', q.asked_to,
                                    'question', q.question, 'asked_at', q.asked_at, 'answer', q.answer, 'answered_at', q.answered_at) order by q.id)
                    from case_questions q join practitioners qa on qa.id = q.asked_by join practitioners qt on qt.id = q.asked_to
                   where q.case_id = c.id),
    -- Who can be asked: the family doctor, whoever the patient was referred to, and the coordinator
    'ask_options', (select jsonb_agg(distinct jsonb_build_object('id', x.id, 'name', x.name, 'role', x.role))
                      from practitioners x
                     where x.id = p.gp_id or x.role = 'coordinator'
                        or x.id in (select r.practitioner_id from referrals r where r.case_id = c.id and r.acceptance <> 'declined')
                        or x.service_id in (select r.service_id from referrals r where r.case_id = c.id and r.acceptance <> 'declined')),
    'timeline', (select jsonb_agg(jsonb_build_object('at', a.at, 'actor', coalesce(st.name, a.actor), 'action', a.action, 'detail', a.detail) order by a.at, a.id)
                   from audit_log a left join practitioners st on st.id = a.actor
                  where a.case_id = c.id or a.inbound_id = c.inbound_id)
  )
  from cases c join patients p on p.id = c.patient_id left join plans pl on pl.id = p.plan_id
  where c.id = p_case_id
$$;


create or replace function team_can_see(p_staff_id text, p_case_id bigint) returns boolean
language sql stable set search_path = public as $$
  select exists (select 1 from practitioners where id = p_staff_id and role = 'coordinator')
      or exists (select 1 from cases c join patients p on p.id = c.patient_id where c.id = p_case_id and p.gp_id = p_staff_id)
      or exists (select 1 from referrals r where r.case_id = p_case_id and r.practitioner_id = p_staff_id)
      or exists (select 1 from referrals r join practitioners st on st.service_id = r.service_id
                  where r.case_id = p_case_id and st.id = p_staff_id and st.role = 'service-staff' and r.acceptance <> 'declined')
      or exists (select 1 from case_questions q where q.case_id = p_case_id and q.asked_to = p_staff_id)
$$;


-- ---------- Gaps 9, 10 and 11: timing, where patients drop out, and who left a visit unsure ----------
-- Times are in days of the follow-up clock, so in demo mode (1 day = 1 minute) they still read sensibly.
create or replace function team_reports(p_ids bigint[]) returns jsonb
language sql stable set search_path = public as $$
  with day as (select extract(epoch from followup_day()) as s),
  c as (
    select cs.*,
           (select min(m.sent_at) from messages m where m.case_id = cs.id and m.kind = 'result' and m.status = 'sent') as told_at,
           (select min(a.at) from audit_log a where a.case_id = cs.id and a.action = 'appointment.booked') as booked_at,
           (select min(a.at) from audit_log a where a.case_id = cs.id and a.action in ('appointment.attended', 'patient.reported_attended')) as seen_at,
           exists (select 1 from referrals r where r.case_id = cs.id) as needs_visit
      from cases cs where cs.id = any(p_ids)
  ),
  t as (
    select coalesce(priority::text, 'All') as priority, count(*) as cases,
           round((percentile_cont(0.5) within group (order by extract(epoch from told_at - opened_at)) / (select s from day) * 24)::numeric, 1) as notify_hours,
           round((percentile_cont(0.5) within group (order by extract(epoch from booked_at - opened_at)) / (select s from day))::numeric, 1) as book_days,
           round((percentile_cont(0.5) within group (order by extract(epoch from closed_at - opened_at)) / (select s from day))::numeric, 1) as close_days,
           round(100.0 * count(*) filter (where booked_at <= due_at) / nullif(count(*) filter (where needs_visit and (booked_at is not null or due_at < now())), 0)) as booked_on_time_pct,
           round(100.0 * count(*) filter (where status = 'closed' and closed_at <= due_at) / nullif(count(*) filter (where status in ('closed', 'lost') or due_at < now()), 0)) as closed_on_time_pct
      from c group by rollup (priority)
  ),
  esc as (
    select case
             when a.detail->>'reason' like 'No booking%' then 'Did not book after reminders'
             when a.detail->>'reason' like 'Missed appointment%' then 'Missed the appointment'
             when a.detail->>'reason' like 'Patient declined app messages%' then 'Declined app messages'
             when a.detail->>'reason' like 'Referral declined%' then 'Referral declined by the service'
             when a.detail->>'reason' like 'Referral not accepted%' then 'Referral not accepted in time'
             when a.detail->>'reason' like 'Urgent case not actioned%' then 'Urgent case not actioned same day'
             when a.detail->>'reason' like 'Deadline passed%' then 'Deadline passed'
             when a.detail->>'reason' like 'Patient asked for help%' then 'Patient asked for help'
             when a.detail->>'reason' like 'Confirmatory test inconclusive%' then 'Confirmatory test inconclusive'
             when a.detail->>'reason' like 'Patient not sure%' then 'Unsure what to do after the visit'
             else coalesce(a.detail->>'reason', 'Other') end as reason,
           a.case_id
      from audit_log a where a.action = 'case.escalated' and a.case_id = any(p_ids)
  )
  select jsonb_build_object(
    'day_is', case when setting('demo_mode') = 'true' then 'minute' else 'day' end,
    'timing', (select jsonb_agg(to_jsonb(t) order by t.priority = 'All', t.priority) from t),
    'funnel', (select jsonb_build_object(
                 'needs_visit', count(*) filter (where needs_visit),
                 'told', count(*) filter (where needs_visit and told_at is not null),
                 'understood', count(*) filter (where needs_visit and understood_at is not null),
                 'booked', count(*) filter (where needs_visit and booked_at is not null),
                 'seen', count(*) filter (where needs_visit and (seen_at is not null or status in ('attended', 'closed'))),
                 'confirmed', count(*) filter (where needs_visit and confirm_finding in ('confirmed', 'not_confirmed')),
                 'closed', count(*) filter (where needs_visit and status = 'closed'),
                 'lost', count(*) filter (where status = 'lost')) from c),
    'dropoff', (select coalesce(jsonb_agg(jsonb_build_object('reason', reason, 'cases', n, 'still_open', still_open, 'lost', lost) order by n desc), '[]'::jsonb)
                  from (select e.reason, count(distinct e.case_id) as n,
                               count(distinct e.case_id) filter (where cs.status not in ('closed', 'lost')) as still_open,
                               count(distinct e.case_id) filter (where cs.status = 'lost') as lost
                          from esc e join cases cs on cs.id = e.case_id group by e.reason) x),
    'next_steps', (select jsonb_build_object('asked', count(*) filter (where next_steps_at is not null),
                                             'clear', count(*) filter (where next_steps_clear)) from c),
    'unsure', (select coalesce(jsonb_agg(team_case_row(c.id) || jsonb_build_object('answered_at', c.next_steps_at) order by c.next_steps_at), '[]'::jsonb)
                 from c where c.next_steps_clear = false and c.next_steps_done_at is null)
  )
$$;

create or replace function care_team(p_staff_id text, p_pin text, p_action text, p_payload jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_me     practitioners%rowtype;
  v_case   bigint := nullif(p_payload->>'case_id', '')::bigint;
  v_doctor boolean;
  v_ids    bigint[];
  v_msg    bigint;
  v_svc    boolean;
  v_ref    referrals%rowtype;
  v_token  text;
  v_sess   staff_sessions%rowtype;
begin
  if p_action = 'staff' then
    return jsonb_build_object('ok', true, 'staff',
      (select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'role', role) order by role desc, name) from practitioners where role in ('coordinator', 'family-doctor', 'service-staff')));
  end if;

  select * into v_me from practitioners where id = p_staff_id;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'Name or PIN not recognised.');
  end if;

  -- Sign-in: the PIN is checked here only, and swapped for a session token
  if p_action = 'login' then
    if p_pin is distinct from setting('staff_pin') then
      return jsonb_build_object('ok', false, 'error', 'Name or PIN not recognised.');
    end if;
    v_token := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
    insert into staff_sessions (token, staff_id) values (v_token, v_me.id);
    delete from staff_sessions where created_at < now() - interval '7 days';   -- keep the table small
    insert into audit_log (actor, action, detail) values (v_me.id, 'staff.signed_in', '{}'::jsonb);
    return jsonb_build_object('ok', true, 'token', v_token, 'idle_minutes', setting('session_idle_minutes')::int);
  end if;

  -- Every other call needs a live session. It ends after a spell without activity (the dashboard's own
  -- 30-second refresh doesn't count as activity) or a fixed time after sign-in.
  select * into v_sess from staff_sessions where token = p_pin and staff_id = v_me.id and ended_at is null;
  if not found
     or v_sess.last_seen < now() - setting('session_idle_minutes')::int * interval '1 minute'
     or v_sess.created_at < now() - setting('session_max_hours')::int * interval '1 hour' then
    if found then update staff_sessions set ended_at = now() where token = v_sess.token; end if;
    return jsonb_build_object('ok', false, 'session_expired', true, 'error', 'Your session has ended. Please sign in again.');
  end if;
  if p_action = 'logout' then
    update staff_sessions set ended_at = now() where token = v_sess.token;
    return jsonb_build_object('ok', true);
  end if;
  if coalesce((p_payload->>'_poll')::boolean, false) is false then
    update staff_sessions set last_seen = now() where token = v_sess.token;
  end if;
  v_doctor := v_me.role = 'family-doctor';
  v_svc    := v_me.role = 'service-staff';

  if p_action = 'answer' then
    v_case := (select case_id from case_questions where id = nullif(p_payload->>'question_id', '')::bigint);
    if v_case is null then
      return jsonb_build_object('ok', false, 'error', 'Question not found.');
    end if;
  end if;

  if p_action = 'referral_respond' then
    select * into v_ref from referrals where id = nullif(p_payload->>'referral_id', '')::bigint;
    if not found then
      return jsonb_build_object('ok', false, 'error', 'Referral not found.');
    end if;
    v_case := v_ref.case_id;
  end if;

  if p_action = 'approve' then
    v_msg  := nullif(p_payload->>'message_id', '')::bigint;
    v_case := (select case_id from messages where id = v_msg);
    if v_case is null then
      return jsonb_build_object('ok', false, 'error', 'Message not found.');
    end if;
  end if;

  if v_case is not null and (not exists (select 1 from cases where id = v_case) or not team_can_see(v_me.id, v_case)) then
    return jsonb_build_object('ok', false, 'error', 'Case not found.');
  end if;

  -- The cases this person is allowed to see
  v_ids := array(select id from cases where team_can_see(v_me.id, id));

  if p_action = 'overview' then
    return jsonb_build_object('ok', true,
      'me', jsonb_build_object('id', v_me.id, 'name', v_me.name, 'role', v_me.role, 'service_id', v_me.service_id, 'service', (select name from services where id = v_me.service_id)),
      'demo_mode', setting('demo_mode') = 'true',
      'kpis', jsonb_build_object(
        'open', (select count(*) from cases where id = any(v_ids) and status not in ('closed', 'lost')),
        'urgent', (select count(*) from cases where id = any(v_ids) and priority = 'P1' and status not in ('closed', 'lost')),
        'awaiting_approval', (select count(*) from messages where case_id = any(v_ids) and status = 'draft' and kind = 'result' and not v_svc),
        'escalated', (select count(*) from cases where id = any(v_ids) and status = 'escalated'),
        'overdue', (select count(*) from cases where id = any(v_ids) and due_at < now() and status not in ('closed', 'lost')),
        'closed', (select count(*) from cases where id = any(v_ids) and status = 'closed'),
        'lost', (select count(*) from cases where id = any(v_ids) and status = 'lost'),
        -- Of the patients told in the app, how many confirmed they understood (gap 2)
        'told_in_app', (select count(distinct m.case_id) from messages m where m.case_id = any(v_ids) and m.kind = 'result' and m.status = 'sent' and m.channel = 'app'),
        'understood', (select count(*) from cases where id = any(v_ids) and understood_at is not null),
        -- Referrals the receiving side has not answered yet, and ones it turned down (gap 3)
        'referrals_waiting', (select count(*) from referrals r join cases c on c.id = r.case_id
                               where r.case_id = any(v_ids) and r.acceptance = 'waiting' and r.status <> 'cancelled' and c.status not in ('closed', 'lost')),
        'referrals_declined', (select count(*) from referrals r where r.case_id = any(v_ids) and r.acceptance = 'declined'),
        'unsure_after_visit', (select count(*) from cases where id = any(v_ids) and next_steps_clear = false and next_steps_done_at is null),
        'closed_on_time_pct', (select round(100.0 * count(*) filter (where closed_at <= due_at) / nullif(count(*), 0)) from cases where id = any(v_ids) and status = 'closed'),
        'median_days_to_close', (select round(extract(epoch from percentile_cont(0.5) within group (order by closed_at - opened_at)) / 86400.0, 1) from cases where id = any(v_ids) and status = 'closed')
      ),
      'approvals', coalesce((select jsonb_agg(team_case_row(m.case_id) || jsonb_build_object(
            'message_id', m.id, 'body', m.body, 'drafted_by', m.drafted_by, 'language', m.language, 'body_en', m.body_en,
            'check_notes', (select a.detail->>'check_notes' from audit_log a where a.case_id = m.case_id and a.action = 'message.drafted' and (a.detail->>'message_id')::bigint = m.id limit 1),
            'mine', (select p.gp_id from cases c join patients p on p.id = c.patient_id where c.id = m.case_id) = v_me.id)
          order by (select priority from cases where id = m.case_id), m.id)
          from messages m where m.case_id = any(v_ids) and m.status = 'draft' and m.kind = 'result' and not v_svc), '[]'::jsonb),
      -- Referrals to services from the last 60 days: the ones needing an answer, and the history of what was accepted
      -- or declined. A service desk sees everything sent to it, including the ones it declined (gap 5).
      'referrals', coalesce((select jsonb_agg(x.j order by x.waiting desc, x.created_at desc) from (
          select (r.acceptance = 'waiting' and r.status <> 'cancelled') as waiting, r.created_at,
                 team_case_row(r.case_id) || jsonb_build_object(
                   'referral_id', r.id, 'referred_to', coalesce(rp.name, rs.name), 'acceptance', r.acceptance, 'referral_status', r.status,
                   'referred_at', r.created_at, 'decline_reason', r.decline_reason, 'in_network', r.in_network,
                   'responded_at', r.responded_at,
                   'responded_by', case when r.responded_by like 'system:%' then 'CareLoop' else coalesce(rb.name, r.responded_by) end,
                   'answer_by', r.created_at + setting('accept_within_days')::int * followup_day(),
                   'case_open', c.status not in ('closed', 'lost'),
                   'can_open', team_can_see(v_me.id, r.case_id),
                   'sent_on_to', (select coalesce(np.name, ns.name) from referrals n left join practitioners np on np.id = n.practitioner_id
                                    left join services ns on ns.id = n.service_id where n.case_id = r.case_id and n.id > r.id order by n.id limit 1),
                   'can_answer', r.acceptance = 'waiting' and r.status <> 'cancelled'
                                 and (v_me.role = 'coordinator' or r.practitioner_id = v_me.id or (v_svc and r.service_id = v_me.service_id))) as j
            from referrals r join cases c on c.id = r.case_id
            left join practitioners rp on rp.id = r.practitioner_id left join services rs on rs.id = r.service_id
            left join practitioners rb on rb.id = r.responded_by
           where (r.service_id is not null or r.acceptance <> 'accepted')
             and (case when v_svc then r.service_id = v_me.service_id else r.case_id = any(v_ids) end)
             and r.created_at > now() - interval '60 days'
             and not (r.status = 'cancelled' and r.acceptance = 'waiting')
           order by (r.acceptance = 'waiting') desc, r.created_at desc
           limit 300) x), '[]'::jsonb),
      -- Questions waiting for my answer, and answers to my questions from the last week
      'questions', coalesce((select jsonb_agg(team_case_row(q.case_id) || jsonb_build_object(
            'question_id', q.id, 'question', q.question, 'asked_at', q.asked_at, 'asked_by', qa.name, 'asked_to', qt.name,
            'answer', q.answer, 'answered_at', q.answered_at, 'for_me', q.asked_to = v_me.id)
          order by (q.answered_at is null) desc, q.asked_at desc)
          from case_questions q join practitioners qa on qa.id = q.asked_by join practitioners qt on qt.id = q.asked_to
         where (q.asked_to = v_me.id and q.answered_at is null)
            or (q.asked_by = v_me.id and q.answered_at > now() - interval '7 days')), '[]'::jsonb),
      'cases', coalesce((select jsonb_agg(team_case_row(c.id) order by c.priority, c.due_at)
          from cases c where c.id = any(v_ids) and c.status not in ('closed', 'lost')), '[]'::jsonb),
      'closed', coalesce((select jsonb_agg(team_case_row(c.id) || jsonb_build_object('outcome', c.outcome, 'closed_at', c.closed_at) order by c.closed_at desc)
          from (select * from cases where id = any(v_ids) and status in ('closed', 'lost') order by closed_at desc limit 30) c), '[]'::jsonb),
      'data_check', coalesce((select jsonb_agg(jsonb_build_object('inbound_id', i.id, 'received_at', i.received_at, 'reason', i.stop_reason,
            'test_case_id', i.test_case_id, 'patient_ref', i.patient_ref,
            'detail', (select a.detail->>'detail' from audit_log a where a.inbound_id = i.id and a.action = 'result.stopped' limit 1)) order by i.received_at desc)
          from inbound_results i where i.status = 'stopped' and not v_doctor), '[]'::jsonb)
    );

  elsif p_action = 'case' then
    return jsonb_build_object('ok', true, 'case', team_case_detail(v_case));

  elsif p_action = 'reports' then
    return jsonb_build_object('ok', true, 'reports', team_reports(v_ids));

  elsif p_action = 'after_visit_done' then
    -- Someone called the patient who wasn't sure what to do after the visit
    update cases set next_steps_done_at = now(), next_steps_done_by = v_me.id
     where id = v_case and next_steps_clear = false and next_steps_done_at is null;
    insert into audit_log (actor, action, case_id, detail)
    values (v_me.id, 'team.next_steps_followed_up', v_case, jsonb_build_object('note', left(p_payload->>'note', 500)));

  elsif p_action = 'referral_respond' then
    if not (v_me.role = 'coordinator' or v_ref.practitioner_id = v_me.id or (v_svc and v_ref.service_id = v_me.service_id)) then
      return jsonb_build_object('ok', false, 'error', 'Only the service or doctor this referral went to, or the coordinator, can answer it.');
    end if;
    perform respond_referral(v_ref.id, v_me.id, coalesce((p_payload->>'accept')::boolean, false), p_payload->>'reason');

  elsif p_action = 'refer_again' then
    if v_me.role <> 'coordinator' then
      return jsonb_build_object('ok', false, 'error', 'Only the coordinator can send a referral somewhere else.');
    end if;
    perform refer_again(v_case, p_payload->>'service_id', v_me.id);

  elsif p_action = 'approve' then
    if not v_doctor then
      return jsonb_build_object('ok', false, 'error', 'Only a doctor can approve a patient message.');
    end if;
    perform approve_message(v_msg, v_me.id, nullif(trim(coalesce(p_payload->>'body', '')), ''));

  elsif p_action = 'book' then
    if v_svc then
      -- A service desk books its own referral, and booking counts as accepting it
      select * into v_ref from referrals where case_id = v_case and service_id = v_me.service_id and status in ('pending', 'no-show')
       order by id desc limit 1;
      if not found then
        return jsonb_build_object('ok', false, 'error', 'There is no open referral to your service on this case.');
      end if;
      if v_ref.acceptance = 'waiting' then
        perform respond_referral(v_ref.id, v_me.id, true);
      end if;
      perform book_appointment(v_case, (p_payload->>'appointment_at')::timestamptz, v_me.id, v_ref.id);
    else
      perform book_appointment(v_case, (p_payload->>'appointment_at')::timestamptz, v_me.id);
    end if;

  elsif p_action = 'attendance' then
    perform record_attendance(v_case, (p_payload->>'attended')::boolean, v_me.id);

  elsif p_action = 'outcome' then
    if v_svc then
      return jsonb_build_object('ok', false, 'error', 'The patient''s family doctor or the coordinator closes the case.');
    elsif coalesce((p_payload->>'lost')::boolean, false) then
      perform record_outcome(v_case, p_payload->>'outcome', v_me.id, true);
    elsif not v_doctor then
      return jsonb_build_object('ok', false, 'error', 'Only a doctor can record the clinical outcome and close the case.');
    elsif confirm_test_for(v_case) is not null and (select confirm_finding from cases where id = v_case) is distinct from 'confirmed'
          and (select confirm_finding from cases where id = v_case) is distinct from 'not_confirmed' then
      return jsonb_build_object('ok', false, 'error', 'Record the confirmatory test result first (' || confirm_test_for(v_case) || ').');
    else
      perform record_outcome(v_case, p_payload->>'outcome', v_me.id, false);
    end if;

  elsif p_action = 'confirm' then
    if not (v_doctor or v_svc) then
      return jsonb_build_object('ok', false, 'error', 'A doctor or the receiving service records the confirmatory test.');
    end if;
    perform record_confirmatory(v_case, v_me.id, p_payload->>'test', p_payload->>'result', p_payload->>'finding');

  elsif p_action = 'ask' then
    if coalesce(trim(p_payload->>'question'), '') = '' then
      return jsonb_build_object('ok', false, 'error', 'Write the question first.');
    end if;
    if not exists (select 1 from jsonb_array_elements(team_case_detail(v_case)->'ask_options') o
                    where o->>'id' = p_payload->>'to' and o->>'id' <> v_me.id) then
      return jsonb_build_object('ok', false, 'error', 'You can ask the family doctor, the service the patient was referred to, or the coordinator.');
    end if;
    with q as (
      insert into case_questions (case_id, asked_by, asked_to, question)
      values (v_case, v_me.id, p_payload->>'to', left(trim(p_payload->>'question'), 1000)) returning id, asked_to)
    insert into audit_log (actor, action, case_id, detail)
    select v_me.id, 'question.asked', v_case,
           jsonb_build_object('question_id', q.id, 'to', (select name from practitioners where id = q.asked_to), 'question', left(trim(p_payload->>'question'), 1000))
      from q;

  elsif p_action = 'answer' then
    if coalesce(trim(p_payload->>'answer'), '') = '' then
      return jsonb_build_object('ok', false, 'error', 'Write the answer first.');
    end if;
    update case_questions set answer = left(trim(p_payload->>'answer'), 1000), answered_by = v_me.id, answered_at = now()
     where id = (p_payload->>'question_id')::bigint and asked_to = v_me.id and answered_at is null;
    if not found then
      return jsonb_build_object('ok', false, 'error', 'Only the person asked can answer, and only once.');
    end if;
    insert into audit_log (actor, action, case_id, detail)
    values (v_me.id, 'question.answered', v_case,
            jsonb_build_object('question_id', (p_payload->>'question_id')::bigint, 'answer', left(trim(p_payload->>'answer'), 1000)));

  elsif p_action = 'note' then
    if coalesce(trim(p_payload->>'note'), '') = '' then
      return jsonb_build_object('ok', false, 'error', 'Write a note first.');
    end if;
    insert into audit_log (actor, action, case_id, detail)
    values (v_me.id, 'team.note', v_case, jsonb_build_object('note', left(p_payload->>'note', 1000)));

  else
    return jsonb_build_object('ok', false, 'error', 'Unknown action');
  end if;

  return jsonb_build_object('ok', true, 'case', team_case_detail(v_case));
exception when others then
  return jsonb_build_object('ok', false, 'error', sqlerrm);
end $$;

revoke all on function care_team(text, text, text, jsonb) from public, anon, authenticated;
revoke all on function team_case_row(bigint) from public, anon, authenticated;
revoke all on function team_case_detail(bigint) from public, anon, authenticated;
revoke all on function team_can_see(text, bigint) from public, anon, authenticated;
grant execute on function care_team(text, text, text, jsonb) to service_role;
grant execute on function team_case_row(bigint) to service_role;
grant execute on function team_case_detail(bigint) to service_role;
grant execute on function team_can_see(text, bigint) to service_role;
revoke all on function team_reports(bigint[]) from public, anon, authenticated;
grant execute on function team_reports(bigint[]) to service_role;
