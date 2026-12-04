-- CareLoop follow-up functions, called by workflow 3 and later by the dashboard and patient app.
-- Run in the Supabase SQL editor. Safe to re-run; keeps your data and your settings.
--
-- run_followups      every few minutes: sends approved messages, reminders, escalations, queues alerts
-- approve_message    doctor approves a draft (dashboard)
-- book_appointment   patient or coordinator books (app / dashboard)
-- record_attendance  clinic confirms the patient came, or didn't (dashboard)
-- record_outcome     doctor records what was done, which closes the loop (dashboard)
-- record_alert       workflow 3 logs that an alert email went out

create table if not exists settings (
  key   text primary key,
  value text not null
);
alter table settings enable row level security;

insert into settings (key, value) values
  ('text_gateway', ''),             -- set to 'twilio' once workflow 3 has a text gateway; until then texts wait in text_outbox
  ('demo_mode', 'false'),            -- true: one day passes in one minute, for demos
  ('reminder_1_day', '3'),
  ('reminder_2_day', '7'),
  ('escalate_day', '10'),
  ('missed_after_days', '1'),        -- appointment counts as missed this long after its time
  ('coordinator_email', ''),
  ('video_link_template', 'https://meet.jit.si/CareLoop-{token}'),   -- {token} becomes a random string per booking
  ('accept_within_days', '2')        -- a referral nobody accepts in this many days goes to the coordinator
on conflict (key) do nothing;

create or replace function setting(p_key text) returns text
language sql stable set search_path = public as $$
  select value from settings where key = p_key
$$;

-- Length of one follow-up "day": a real day, or one minute in demo mode
create or replace function followup_day() returns interval
language sql stable set search_path = public as $$
  select case when setting('demo_mode') = 'true' then interval '1 minute' else interval '1 day' end
$$;

create or replace function fmt_date(t timestamptz) returns text
language sql immutable as $$
  select to_char(t at time zone 'Asia/Dubai', 'FMDD FMMonth YYYY')
$$;

-- The same date in Arabic, with Western digits as used across the UAE: '15 ديسمبر 2026'
create or replace function fmt_date_ar(t timestamptz) returns text
language sql immutable as $$
  select extract(day from t at time zone 'Asia/Dubai')::int || ' ' ||
         (array['يناير','فبراير','مارس','أبريل','مايو','يونيو','يوليو','أغسطس','سبتمبر','أكتوبر','نوفمبر','ديسمبر'])
           [extract(month from t at time zone 'Asia/Dubai')::int] || ' ' ||
         extract(year from t at time zone 'Asia/Dubai')::int
$$;

create or replace function escalate_case(p_case_id bigint, p_reason text) returns void
language plpgsql set search_path = public as $$
begin
  update cases set status = 'escalated' where id = p_case_id and status not in ('escalated', 'closed', 'lost');
  if found then
    insert into audit_log (actor, action, case_id, detail)
    values ('workflow:followup', 'case.escalated', p_case_id, jsonb_build_object('reason', p_reason));
  end if;
end $$;


create or replace function run_followups()
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  d        interval := followup_day();
  r1       int := setting('reminder_1_day')::int;
  r2       int := setting('reminder_2_day')::int;
  esc      int := setting('escalate_day')::int;
  missed   int := setting('missed_after_days')::int;
  m        record;
  c        record;
  v_sent   int := 0;
  v_rem    int := 0;
  v_esc    int := 0;
  v_closed int := 0;
  v_alerts jsonb := '[]'::jsonb;
  v_texts  jsonb := '[]'::jsonb;
  v_to     text;
  v_en     text;
begin
  -- 1. Coordinator notes (patient declined app messages): straight to the coordinator
  for m in select * from messages where kind = 'coordinator-note' and status = 'draft' loop
    update messages set status = 'sent', sent_at = now() where id = m.id;
    perform escalate_case(m.case_id, 'Patient declined app messages: coordinator to contact');
  end loop;

  -- 2. Send messages the doctor has approved
  for m in select * from messages
            where status = 'approved' and sent_at is null and (scheduled_for is null or scheduled_for <= now()) loop
    update messages set status = 'sent', sent_at = now() where id = m.id;
    insert into audit_log (actor, action, case_id, detail)
    values ('workflow:followup', 'message.sent', m.case_id, jsonb_build_object('message_id', m.id, 'channel', m.channel));
    v_sent := v_sent + 1;
    if m.kind = 'result' then
      update cases set status = 'notified' where id = m.case_id and status = 'referred';
    end if;
  end loop;

  -- 3. Advice-only P4 cases close once the advice has gone out
  for c in
    select cs.id from cases cs
     where cs.status = 'notified' and cs.priority = 'P4'
       and not exists (select 1 from referrals r where r.case_id = cs.id)
       and not exists (select 1 from case_findings f where f.case_id = cs.id and f.rule_code in ('CERVIX_UNSAT', 'MAMMO_SHORT_INTERVAL'))
  loop
    update cases set status = 'closed', outcome = 'Advice sent; recall at next screening', closed_at = now() where id = c.id;
    insert into audit_log (actor, action, case_id, detail)
    values ('workflow:followup', 'case.closed', c.id, jsonb_build_object('reason', 'advice-only case'));
    v_closed := v_closed + 1;
  end loop;

  -- 4. Reminders and escalation for patients who were told but haven't booked
  for c in
    select cs.*,
           (select min(sent_at) from messages where case_id = cs.id and kind = 'result' and status = 'sent') as told_at,
           (select count(*) from messages where case_id = cs.id and kind = 'reminder') as reminders,
           (select coalesce(pr.name, s.name) from referrals r
              left join practitioners pr on pr.id = r.practitioner_id
              left join services s on s.id = r.service_id
             where r.case_id = cs.id and r.status <> 'cancelled' order by r.id limit 1) as ref_to,
           (select cl.name from patients p join clinics cl on cl.id = p.clinic_id where p.id = cs.patient_id) as clinic,
           (select p.language from patients p where p.id = cs.patient_id) as lang
      from cases cs
     where cs.status = 'notified' and cs.priority <> 'P1'
  loop
    continue when c.told_at is null;
    v_to := coalesce(c.ref_to, c.clinic);
    if now() >= c.told_at + esc * d then
      perform escalate_case(c.id, format('No booking %s days after the patient was told', esc));
      v_esc := v_esc + 1;
    elsif now() >= c.told_at + r2 * d and c.reminders < 2 then
      v_en := format('Second reminder: we have not seen a booking yet for your follow-up with %s. Please book by %s, or tap "I need help" in the app and someone will call you.',
                     v_to, fmt_date(c.due_at));
      insert into messages (case_id, kind, channel, body, drafted_by, status, sent_at, language, body_en)
      values (c.id, 'reminder', 'app',
              case when c.lang = 'ar'
                   then format('تذكير ثانٍ: لم نرَ حجزًا حتى الآن لموعد المتابعة مع %s. يُرجى الحجز قبل %s، أو اضغط على "أحتاج إلى مساعدة" في التطبيق وسيتصل بك أحد أفراد فريق الرعاية.',
                               chr(8296) || v_to || chr(8297), fmt_date_ar(c.due_at))
                   else v_en end,
              'template', 'sent', now(), c.lang, case when c.lang = 'ar' then v_en end);
      insert into audit_log (actor, action, case_id, detail) values ('workflow:followup', 'reminder.sent', c.id, '{"number": 2}');
      v_rem := v_rem + 1;
    elsif now() >= c.told_at + r1 * d and c.reminders < 1 then
      v_en := format('Reminder: your screening results need a follow-up. Please book your appointment with %s by %s. You can book in the app.',
                     v_to, fmt_date(c.due_at));
      insert into messages (case_id, kind, channel, body, drafted_by, status, sent_at, language, body_en)
      values (c.id, 'reminder', 'app',
              case when c.lang = 'ar'
                   then format('تذكير: نتائج فحصك تحتاج إلى متابعة. يُرجى حجز موعدك مع %s قبل %s. يمكنك الحجز من خلال التطبيق.',
                               chr(8296) || v_to || chr(8297), fmt_date_ar(c.due_at))
                   else v_en end,
              'template', 'sent', now(), c.lang, case when c.lang = 'ar' then v_en end);
      insert into audit_log (actor, action, case_id, detail) values ('workflow:followup', 'reminder.sent', c.id, '{"number": 1}');
      v_rem := v_rem + 1;
    end if;
  end loop;

  -- 4b. Referrals nobody on the receiving side has answered in time go to the coordinator (gap 3).
  --     Declined referrals already went there the moment they were declined.
  for c in
    select r.case_id, coalesce(pr.name, s.name) as ref_to from referrals r
      join cases cs on cs.id = r.case_id
      left join practitioners pr on pr.id = r.practitioner_id
      left join services s on s.id = r.service_id
     where r.acceptance = 'waiting' and r.status = 'pending'          -- once booked, the appointment itself is moving
       and r.created_at + setting('accept_within_days')::int * d < now()
       and cs.status not in ('escalated', 'closed', 'lost', 'attended')
  loop
    perform escalate_case(c.case_id, format('Referral not accepted by %s within %s days', c.ref_to, setting('accept_within_days')));
    v_esc := v_esc + 1;
  end loop;

  -- 5. Appointment reminder, one day before
  for c in
    select r.*, coalesce(pr.name, s.name) as ref_to, pt.language as lang from referrals r
      left join practitioners pr on pr.id = r.practitioner_id
      left join services s on s.id = r.service_id
      join cases cs on cs.id = r.case_id
      join patients pt on pt.id = cs.patient_id
     where r.status = 'booked' and r.appointment_at > now() and r.appointment_at <= now() + d
       and cs.status in ('booked', 'escalated')
       and not exists (select 1 from messages mm where mm.case_id = r.case_id and mm.kind = 'appointment')
  loop
    v_en := format('Reminder: your appointment with %s is on %s at %s.', c.ref_to, fmt_date(c.appointment_at),
                   to_char(c.appointment_at at time zone 'Asia/Dubai', 'HH24:MI'));
    insert into messages (case_id, kind, channel, body, drafted_by, status, sent_at, language, body_en)
    values (c.case_id, 'appointment', 'app',
            case when c.lang = 'ar'
                 then format('تذكير: موعدك مع %s يوم %s الساعة %s.', chr(8296) || c.ref_to || chr(8297), fmt_date_ar(c.appointment_at),
                             to_char(c.appointment_at at time zone 'Asia/Dubai', 'HH24:MI'))
                 else v_en end,
            'template', 'sent', now(), c.lang, case when c.lang = 'ar' then v_en end);
    insert into audit_log (actor, action, case_id, detail) values ('workflow:followup', 'reminder.sent', c.case_id, '{"type": "appointment"}');
    v_rem := v_rem + 1;
  end loop;

  -- 6. Missed appointments
  for c in
    select r.* from referrals r join cases cs on cs.id = r.case_id
     where r.status = 'booked' and r.appointment_at + missed * d < now() and cs.status = 'booked'
  loop
    update referrals set status = 'no-show' where id = c.id;
    perform escalate_case(c.case_id, 'Missed appointment');
    v_esc := v_esc + 1;
  end loop;

  -- 7. Urgent cases not dealt with by the end of the day, and any deadline that has passed.
  --    Booked cases are left out: an appointment exists, and step 6 catches it if the patient misses it.
  for c in
    select id, priority from cases
     where status in ('new', 'referred', 'notified') and due_at < now()
  loop
    perform escalate_case(c.id, case when c.priority = 'P1' then 'Urgent case not actioned by end of day' else 'Deadline passed' end);
    v_esc := v_esc + 1;
  end loop;

  -- 8. Alerts for the coordinator: every new urgent case and every escalation.
  --    An alert counts as done only once workflow 3 logs it as sent. If the email failed
  --    (or the run died before logging it), it is queued again 15 minutes later, until it goes through.
  for c in
    select cs.id, cs.priority, cs.status, cs.due_at, p.mrn, cl.name as clinic,
           case when cs.status = 'escalated' then 'escalated' else 'urgent' end as alert_type,
           (select detail->>'reason' from audit_log a where a.case_id = cs.id and a.action = 'case.escalated' order by a.id desc limit 1) as reason,
           (select string_agg(f.value_text, ', ' order by f.priority) from case_findings f where f.case_id = cs.id) as readings
      from cases cs join patients p on p.id = cs.patient_id left join clinics cl on cl.id = p.clinic_id
     where (cs.status = 'escalated'
            and not exists (select 1 from audit_log a where a.case_id = cs.id and a.action = 'alert.sent' and a.detail->>'type' = 'escalated')
            and not exists (select 1 from audit_log a where a.case_id = cs.id and a.action = 'alert.queued' and a.detail->>'type' = 'escalated'
                              and a.at > now() - interval '15 minutes'))
        or (cs.priority = 'P1' and cs.status not in ('closed', 'lost', 'escalated')
            and not exists (select 1 from audit_log a where a.case_id = cs.id and a.action = 'alert.sent' and a.detail->>'type' = 'urgent')
            and not exists (select 1 from audit_log a where a.case_id = cs.id and a.action = 'alert.queued' and a.detail->>'type' = 'urgent'
                              and a.at > now() - interval '15 minutes'))
  loop
    insert into audit_log (actor, action, case_id, detail)
    values ('workflow:followup', 'alert.queued', c.id, jsonb_build_object('type', c.alert_type));
    v_alerts := v_alerts || jsonb_build_object(
      'case_id', c.id, 'type', c.alert_type, 'priority', c.priority, 'mrn', c.mrn, 'clinic', c.clinic,
      'reason', coalesce(c.reason, 'Urgent result: same-day action needed'),
      'readings', c.readings, 'deadline', fmt_date(c.due_at),
      'to', setting('coordinator_email'));
  end loop;

  -- 7. Text nudges (gap 7) for workflow 3 to send. Only handed out once a gateway is connected.
  if setting('text_gateway') <> '' then
    select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'channel', t.channel, 'to', t.to_phone, 'body', t.body) order by t.id), '[]'::jsonb)
      into v_texts
      from (select * from text_outbox where status = 'queued' order by id limit 50) t;
  end if;

  return jsonb_build_object('messages_sent', v_sent, 'reminders_sent', v_rem, 'escalated', v_esc,
                            'closed', v_closed, 'demo_mode', setting('demo_mode') = 'true', 'alerts', v_alerts,
                            'texts', v_texts, 'text_gateway', setting('text_gateway'));
end $$;


-- ---------- Gap 7: text nudges ----------
-- Every time a patient message is sent in the app, a short text tells them it's there (if they have a phone,
-- agreed to messages and haven't turned texts off). The text has no results in it, on purpose.
create or replace function queue_text_nudge() returns trigger
language plpgsql set search_path = public as $$
declare
  p      patients%rowtype;
  v_cl   text;
  v_pri  text;
  v_body text;
begin
  if new.status <> 'sent' or (tg_op = 'UPDATE' and old.status = 'sent') or new.kind = 'coordinator-note' or new.channel <> 'app' then
    return new;
  end if;
  select pt.* into p from cases c join patients pt on pt.id = c.patient_id where c.id = new.case_id;
  if p.phone is null or p.consent_status = 'rejected' or p.text_channel = 'none' then
    return new;
  end if;
  select cl.name into v_cl from clinics cl where cl.id = p.clinic_id;
  select priority::text into v_pri from cases where id = new.case_id;
  v_cl := coalesce(v_cl, 'your clinic');
  if p.language = 'ar' then
    v_body := case when v_pri = 'P1' and new.kind = 'result'
      then format('%s: يُرجى قراءة رسالة %s بخصوص فحصك الصحي الأخير اليوم. افتح التطبيق، أو اتصل بعيادتك الآن.', chr(8296) || 'CareLoop' || chr(8297), chr(8296) || v_cl || chr(8297))
      else format('%s: لديك رسالة جديدة من %s بخصوص فحصك الصحي الأخير. افتح التطبيق لقراءتها، أو اتصل بعيادتك.', chr(8296) || 'CareLoop' || chr(8297), chr(8296) || v_cl || chr(8297)) end;
  else
    v_body := case when v_pri = 'P1' and new.kind = 'result'
      then format('CareLoop: please read today the message from %s about your recent health check. Open the app, or call your clinic now.', v_cl)
      else format('CareLoop: you have a new message from %s about your recent health check. Open the app to read it, or call your clinic.', v_cl) end;
  end if;
  insert into text_outbox (message_id, case_id, channel, to_phone, body) values (new.id, new.case_id, p.text_channel, p.phone, v_body);
  return new;
end $$;

drop trigger if exists messages_text_nudge on messages;
create trigger messages_text_nudge after insert or update of status on messages
  for each row execute function queue_text_nudge();

-- Workflow 3 reports back on each text it tried to send
create or replace function record_text(p_id bigint, p_ok boolean, p_error text default null)
returns jsonb language plpgsql set search_path = public as $$
declare t text_outbox%rowtype;
begin
  update text_outbox set status = case when p_ok then 'sent' else 'failed' end, sent_at = case when p_ok then now() end,
                         error = case when p_ok then null else left(p_error, 500) end
   where id = p_id returning * into t;
  if found then
    insert into audit_log (actor, action, case_id, detail)
    values ('workflow:followup', case when p_ok then 'text.sent' else 'text.failed' end, t.case_id,
            jsonb_build_object('text_id', t.id, 'channel', t.channel, 'error', case when p_ok then null else left(p_error, 200) end));
  end if;
  return jsonb_build_object('id', p_id, 'ok', p_ok);
end $$;

revoke all on function queue_text_nudge() from public, anon, authenticated;
revoke all on function record_text(bigint, boolean, text) from public, anon, authenticated;
grant execute on function record_text(bigint, boolean, text) to service_role;


create or replace function record_alert(p_case_id bigint, p_type text, p_status text, p_detail text default null)
returns void language plpgsql set search_path = public as $$
begin
  insert into audit_log (actor, action, case_id, detail)
  values ('workflow:followup', 'alert.' || p_status, p_case_id, jsonb_build_object('type', p_type, 'detail', p_detail));
end $$;


create or replace function approve_message(p_message_id bigint, p_practitioner_id text, p_body text default null)
returns jsonb language plpgsql set search_path = public as $$
declare v_case bigint;
begin
  update messages
     set status = 'approved', approved_by = p_practitioner_id, approved_at = now(), body = coalesce(p_body, body)
   where id = p_message_id and status = 'draft'
  returning case_id into v_case;
  if v_case is null then raise exception 'Message % is not a draft', p_message_id; end if;
  insert into audit_log (actor, action, case_id, detail)
  values (p_practitioner_id, 'message.approved', v_case,
          jsonb_build_object('message_id', p_message_id, 'edited', p_body is not null));
  return jsonb_build_object('message_id', p_message_id, 'case_id', v_case, 'status', 'approved');
end $$;


-- p_referral_id lets a receiving service book its own referral when a case has more than one
drop function if exists book_appointment(bigint, timestamptz, text);
create or replace function book_appointment(p_case_id bigint, p_appointment_at timestamptz, p_by text default 'patient', p_referral_id bigint default null)
returns jsonb language plpgsql set search_path = public as $$
declare v_ref bigint; v_gp text;
begin
  select id into v_ref from referrals
   where case_id = p_case_id and status in ('pending', 'no-show') and (p_referral_id is null or id = p_referral_id)
   order by id limit 1;
  if v_ref is null and p_referral_id is not null then
    raise exception 'That referral cannot be booked.';
  end if;
  if v_ref is null then
    -- repeat-test cases have no referral yet: book with the patient's own clinic doctor
    select p.gp_id into v_gp from cases c join patients p on p.id = c.patient_id where c.id = p_case_id;
    insert into referrals (case_id, practitioner_id, mode, in_network, reason, acceptance, responded_at, responded_by)
    values (p_case_id, v_gp, 'in-person', true, 'Repeat test with own family doctor', 'accepted', now(), 'system:own-family-doctor')
    returning id into v_ref;
  end if;
  update referrals set status = 'booked', appointment_at = p_appointment_at,
         -- a video consultation gets its own meeting link, made from an unguessable token
         video_url = case when mode = 'teleconsult' and setting('video_link_template') <> ''
                          then coalesce(video_url, replace(setting('video_link_template'), '{token}', left(replace(gen_random_uuid()::text, '-', ''), 20)))
                          else video_url end
   where id = v_ref;
  update cases set status = 'booked' where id = p_case_id and status not in ('closed', 'lost', 'attended');
  insert into audit_log (actor, action, case_id, detail)
  values (p_by, 'appointment.booked', p_case_id, jsonb_build_object('referral_id', v_ref, 'appointment_at', p_appointment_at));
  return jsonb_build_object('case_id', p_case_id, 'referral_id', v_ref, 'status', 'booked');
end $$;


create or replace function record_attendance(p_case_id bigint, p_attended boolean, p_by text)
returns jsonb language plpgsql set search_path = public as $$
begin
  update referrals set status = case when p_attended then 'attended' else 'no-show' end
   where case_id = p_case_id and status = 'booked';
  if p_attended then
    update cases set status = 'attended' where id = p_case_id;
  else
    perform escalate_case(p_case_id, 'Missed appointment (recorded by clinic)');
  end if;
  insert into audit_log (actor, action, case_id, detail)
  values (p_by, case when p_attended then 'appointment.attended' else 'appointment.missed' end, p_case_id, '{}');
  return jsonb_build_object('case_id', p_case_id, 'attended', p_attended);
end $$;


-- ---------- Gap 6: confirmatory test ----------
-- confirm_test_for  which confirmatory test a case needs, from its P1 and P2 findings (null when none is needed)
-- record_confirmatory  the doctor or the receiving service records what the confirmatory test showed.
--   An inconclusive result goes to the coordinator so a repeat gets arranged.
create or replace function confirm_test_for(p_case_id bigint) returns text
language sql stable set search_path = public as $$
  select case
    when bool_or(rule_code = 'FIT_POS') then 'Colonoscopy'
    when bool_or(rule_code like 'HPV%' or rule_code like 'CERVIX%') then 'Colposcopy'
    when bool_or(rule_code like 'MAMMO%') then 'Diagnostic breast imaging or biopsy'
    when bool_or(rule_code like 'A1C%' or rule_code like 'GLU%') then 'Repeat HbA1c or fasting glucose'
    when bool_or(rule_code like 'BP%') then 'Repeat blood pressure readings (clinic or home)'
    when bool_or(rule_code like 'EGFR%') then 'Repeat eGFR and urine ACR'
    when bool_or(rule_code like 'LDL%') then 'Repeat lipid profile'
  end
  from case_findings where case_id = p_case_id and priority::text in ('P1', 'P2')   -- P3/P4 are advice and recall, no confirmation step
$$;

create or replace function record_confirmatory(p_case_id bigint, p_by text, p_test text, p_result text, p_finding text)
returns jsonb language plpgsql set search_path = public as $$
declare v_status text;
begin
  select status into v_status from cases where id = p_case_id for update;
  if v_status is null then raise exception 'Case not found.'; end if;
  if v_status in ('closed', 'lost') then raise exception 'This case is already closed.'; end if;
  if p_finding not in ('confirmed', 'not_confirmed', 'inconclusive') then
    raise exception 'Choose confirmed, not confirmed or inconclusive.';
  end if;
  if coalesce(trim(p_result), '') = '' then raise exception 'Write what the test showed.'; end if;
  update cases set confirm_test = coalesce(nullif(trim(p_test), ''), confirm_test_for(p_case_id), 'Confirmatory test'),
                   confirm_result = left(trim(p_result), 1000), confirm_finding = p_finding,
                   confirm_at = now(), confirm_by = p_by
   where id = p_case_id;
  insert into audit_log (actor, action, case_id, detail)
  values (p_by, 'confirmatory.recorded', p_case_id,
          jsonb_build_object('test', coalesce(nullif(trim(p_test), ''), confirm_test_for(p_case_id)), 'finding', p_finding, 'result', left(trim(p_result), 1000)));
  if p_finding = 'inconclusive' then
    perform escalate_case(p_case_id, 'Confirmatory test inconclusive: arrange a repeat');
  end if;
  return jsonb_build_object('case_id', p_case_id, 'finding', p_finding);
end $$;

revoke all on function confirm_test_for(bigint) from public, anon, authenticated;
revoke all on function record_confirmatory(bigint, text, text, text, text) from public, anon, authenticated;
grant execute on function confirm_test_for(bigint) to service_role;
grant execute on function record_confirmatory(bigint, text, text, text, text) to service_role;

create or replace function record_outcome(p_case_id bigint, p_outcome text, p_practitioner_id text, p_lost boolean default false)
returns jsonb language plpgsql set search_path = public as $$
begin
  if coalesce(trim(p_outcome), '') = '' then raise exception 'An outcome is required to close a case'; end if;
  update cases
     set status = case when p_lost then 'lost'::case_status else 'closed'::case_status end,
         outcome = p_outcome, outcome_by = p_practitioner_id, closed_at = now()
   where id = p_case_id;
  -- Referrals nobody used are no longer needed once the loop is closed
  update referrals set status = 'cancelled' where case_id = p_case_id and status in ('pending', 'no-show');
  insert into audit_log (actor, action, case_id, detail)
  values (p_practitioner_id, case when p_lost then 'case.lost' else 'case.closed' end, p_case_id,
          jsonb_build_object('outcome', p_outcome));
  return jsonb_build_object('case_id', p_case_id, 'status', case when p_lost then 'lost' else 'closed' end);
end $$;


-- Internal helpers: only other CareLoop functions use these, never the API directly
revoke all on function setting(text) from public, anon, authenticated;
revoke all on function followup_day() from public, anon, authenticated;
revoke all on function fmt_date(timestamptz) from public, anon, authenticated;
revoke all on function fmt_date_ar(timestamptz) from public, anon, authenticated;
revoke all on function escalate_case(bigint, text) from public, anon, authenticated;
grant execute on function setting(text) to service_role;
grant execute on function followup_day() to service_role;
grant execute on function fmt_date(timestamptz) to service_role;
grant execute on function fmt_date_ar(timestamptz) to service_role;
grant execute on function escalate_case(bigint, text) to service_role;
revoke all on function run_followups() from public, anon, authenticated;
revoke all on function record_alert(bigint, text, text, text) from public, anon, authenticated;
revoke all on function approve_message(bigint, text, text) from public, anon, authenticated;
revoke all on function book_appointment(bigint, timestamptz, text, bigint) from public, anon, authenticated;
revoke all on function record_attendance(bigint, boolean, text) from public, anon, authenticated;
revoke all on function record_outcome(bigint, text, text, boolean) from public, anon, authenticated;
grant execute on function run_followups() to service_role;
grant execute on function record_alert(bigint, text, text, text) to service_role;
grant execute on function approve_message(bigint, text, text) to service_role;
grant execute on function book_appointment(bigint, timestamptz, text, bigint) to service_role;
grant execute on function record_attendance(bigint, boolean, text) to service_role;
grant execute on function record_outcome(bigint, text, text, boolean) to service_role;
