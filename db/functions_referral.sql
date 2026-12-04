-- CareLoop referral functions, called by workflow 2.
-- Run in the Supabase SQL editor. Safe to re-run; does not touch data.
--
-- prepare_referrals   picks up new cases, chooses an in-network doctor or service for each,
--                     creates the referrals and returns what the message step needs (no names, no IDs)
-- save_message_draft  stores a drafted patient message, waiting for the doctor's approval

create or replace function prepare_referrals(p_limit int default 20)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  c        record;
  v_net    text;
  v_part   text;
  v_type   text;
  v_svc    services%rowtype;
  v_refs   jsonb;
  v_out    jsonb := '[]'::jsonb;
  v_gp     practitioners%rowtype;
  v_clinic clinics%rowtype;
  v_in_net boolean;
begin
  for c in
    select cs.*, p.gender, p.birth_date, p.plan_id, p.gp_id, p.clinic_id, p.consent_status, p.phone, p.language
      from cases cs join patients p on p.id = cs.patient_id
     where cs.status = 'new'
     order by cs.priority, cs.due_at
     limit p_limit
       for update of cs skip locked
  loop
    select network into v_net from plans where id = c.plan_id;
    select * into v_gp from practitioners where id = c.gp_id;
    select * into v_clinic from clinics where id = c.clinic_id;
    v_refs := '[]'::jsonb;

    foreach v_part in array string_to_array(c.route, '+') loop
      if v_part in ('same_day_call', 'in_person_family_doctor') then
        v_in_net := v_net = any(v_clinic.networks);
        -- The patient's own family doctor: no one needs to accept it
        insert into referrals (case_id, practitioner_id, mode, in_network, reason, acceptance, responded_at, responded_by)
        values (c.id, v_gp.id,
                case when v_part = 'same_day_call' then 'phone' else 'in-person' end,
                v_in_net,
                case when v_in_net then 'Patient''s own family doctor'
                     else 'Patient''s own family doctor, outside their plan network: coordinator to check cover' end,
                'accepted', now(), 'system:own-family-doctor');
        v_refs := v_refs || jsonb_build_object('to', v_gp.name, 'place', v_clinic.name,
                    'mode', case when v_part = 'same_day_call' then 'phone' else 'in-person' end, 'in_network', v_in_net);

      elsif v_part = 'message_recall' then
        null;  -- P4: advice and a recall date, no referral

      else
        v_type := case v_part
                    when 'teleconsult'        then 'teleconsult'
                    when 'colonoscopy'        then 'colonoscopy'
                    when 'colposcopy'         then 'colposcopy'
                    when 'breast_assessment'  then 'breast-assessment'
                    when 'gynae_oncology_now' then 'gynae-oncology'
                  end;
        if v_type is null then
          raise exception 'Unknown route part % on case %', v_part, c.id;
        end if;
        select * into v_svc from services where type = v_type and v_net = any(networks) order by id limit 1;
        v_in_net := found;
        if not found then
          select * into v_svc from services where type = v_type order by id limit 1;
        end if;
        insert into referrals (case_id, service_id, mode, in_network, reason)
        values (c.id, v_svc.id,
                case when v_type = 'teleconsult' then 'teleconsult' else 'in-person' end,
                v_in_net,
                case when v_in_net then 'In-network ' || v_type
                     else 'No in-network ' || v_type || ' service: coordinator to check cover' end);
        v_refs := v_refs || jsonb_build_object('to', v_svc.name, 'place', v_svc.name,
                    'mode', case when v_type = 'teleconsult' then 'teleconsult' else 'in-person' end, 'in_network', v_in_net);
      end if;
    end loop;

    update cases set status = 'referred' where id = c.id;

    insert into audit_log (actor, action, case_id, detail)
    values ('workflow:referral', 'referral.created', c.id, jsonb_build_object('referrals', v_refs));

    v_out := v_out || jsonb_build_object(
      'case_id', c.id,
      'priority', c.priority,
      'route', c.route,
      'due_at', c.due_at,
      'contact_flag', c.contact_flag,
      'channel', case when c.consent_status = 'rejected' then 'internal' else 'app' end,
      'sex', c.gender,
      'age', date_part('year', age(c.birth_date))::int,
      'findings', (select jsonb_agg(jsonb_build_object('rule_code', f.rule_code, 'priority', f.priority, 'value', f.value_text)
                                    order by f.priority)
                     from case_findings f where f.case_id = c.id),
      'referrals', v_refs,
      'family_doctor', v_gp.name,
      'language', c.language,
      'clinic', v_clinic.name
    );
  end loop;

  return v_out;
end $$;


-- ---------- Gap 3: the receiving side accepts or declines a referral ----------
-- respond_referral  the receiving service (or the coordinator on its behalf) accepts, or declines with a reason.
--                   A decline hands the case to the coordinator straight away.
-- refer_again       the coordinator sends a declined referral to another service of the same kind.

create or replace function respond_referral(p_referral_id bigint, p_by text, p_accept boolean, p_reason text default null)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  r     referrals%rowtype;
  v_to  text;
begin
  select * into r from referrals where id = p_referral_id for update;
  if not found then
    raise exception 'Referral not found.';
  end if;
  if r.acceptance <> 'waiting' then
    raise exception 'This referral has already been %.', r.acceptance;
  end if;
  if not p_accept and coalesce(trim(p_reason), '') = '' then
    raise exception 'Give a reason for declining, so the coordinator knows what to do next.';
  end if;
  select coalesce(pr.name, s.name) into v_to
    from referrals x left join practitioners pr on pr.id = x.practitioner_id left join services s on s.id = x.service_id
   where x.id = r.id;

  update referrals
     set acceptance = case when p_accept then 'accepted' else 'declined' end,
         responded_at = now(), responded_by = p_by,
         decline_reason = case when p_accept then null else left(trim(p_reason), 500) end,
         status = case when p_accept then status else 'cancelled' end
   where id = r.id;

  insert into audit_log (actor, action, case_id, detail)
  values (p_by, case when p_accept then 'referral.accepted' else 'referral.declined' end, r.case_id,
          jsonb_build_object('referral_id', r.id, 'to', v_to, 'reason', case when p_accept then null else trim(p_reason) end));

  if not p_accept then
    perform escalate_case(r.case_id, format('Referral declined by %s: %s', v_to, left(trim(p_reason), 200)));
  end if;
  return jsonb_build_object('referral_id', r.id, 'acceptance', case when p_accept then 'accepted' else 'declined' end);
end $$;


create or replace function refer_again(p_case_id bigint, p_service_id text, p_by text)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_svc    services%rowtype;
  v_net    text;
  v_in_net boolean;
  v_id     bigint;
  v_lang   text;
  v_due    timestamptz;
  v_en     text;
begin
  select * into v_svc from services where id = p_service_id;
  if not found then
    raise exception 'Service not found.';
  end if;
  if exists (select 1 from referrals where case_id = p_case_id and acceptance <> 'declined' and status <> 'cancelled'
                                       and service_id is not null) then
    raise exception 'This case already has a live referral to a service. Only a declined one can be sent elsewhere.';
  end if;
  select pl.network, p.language, c.due_at into v_net, v_lang, v_due
    from cases c join patients p on p.id = c.patient_id left join plans pl on pl.id = p.plan_id where c.id = p_case_id;
  v_in_net := v_net = any(v_svc.networks);

  insert into referrals (case_id, service_id, mode, in_network, reason)
  values (p_case_id, v_svc.id, case when v_svc.type = 'teleconsult' then 'teleconsult' else 'in-person' end, v_in_net,
          'Referred again by the coordinator after a decline')
  returning id into v_id;

  insert into audit_log (actor, action, case_id, detail)
  values (p_by, 'referral.created', p_case_id,
          jsonb_build_object('referral_id', v_id, 'referrals', jsonb_build_array(jsonb_build_object('to', v_svc.name, 'in_network', v_in_net)),
                             'again', true));

  -- If the patient was already told where to go, tell them where to go now
  if exists (select 1 from messages where case_id = p_case_id and kind = 'result' and status = 'sent') then
    v_en := format('Update: your follow-up is now with %s. Please book by %s. You can book in the app.', v_svc.name, fmt_date(v_due));
    insert into messages (case_id, kind, channel, body, drafted_by, status, sent_at, language, body_en)
    values (p_case_id, 'update', 'app',
            case when v_lang = 'ar'
                 then format('تحديث: أصبحت متابعتك الآن مع %s. يُرجى الحجز قبل %s. يمكنك الحجز من خلال التطبيق.',
                             chr(8296) || v_svc.name || chr(8297), fmt_date_ar(v_due))
                 else v_en end,
            'template', 'sent', now(), v_lang, case when v_lang = 'ar' then v_en end);
  end if;
  return jsonb_build_object('referral_id', v_id, 'case_id', p_case_id);
end $$;

revoke all on function respond_referral(bigint, text, boolean, text) from public, anon, authenticated;
revoke all on function refer_again(bigint, text, text) from public, anon, authenticated;
grant execute on function respond_referral(bigint, text, boolean, text) to service_role;
grant execute on function refer_again(bigint, text, text) to service_role;

-- The old six-argument version is dropped so the API never has two to choose between.
drop function if exists save_message_draft(bigint, text, text, text, text, text);

create or replace function save_message_draft(p_case_id bigint, p_body text, p_drafted_by text,
                                              p_channel text, p_kind text default 'result',
                                              p_check_notes text default null,
                                              p_language text default 'en', p_body_en text default null)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_id bigint;
begin
  if p_drafted_by not in ('gemini', 'template') then
    raise exception 'drafted_by must be gemini or template';
  end if;
  if coalesce(p_language, 'en') not in ('en', 'ar') then
    raise exception 'language must be en or ar';
  end if;
  insert into messages (case_id, kind, channel, body, drafted_by, status, language, body_en)
  values (p_case_id, p_kind, p_channel, p_body, p_drafted_by, 'draft', coalesce(p_language, 'en'),
          case when coalesce(p_language, 'en') = 'en' then null else p_body_en end)
  returning id into v_id;

  insert into audit_log (actor, action, case_id, detail)
  values ('workflow:referral', 'message.drafted', p_case_id,
          jsonb_build_object('message_id', v_id, 'drafted_by', p_drafted_by, 'channel', p_channel,
                             'check_notes', p_check_notes, 'language', coalesce(p_language, 'en')));
  return jsonb_build_object('message_id', v_id, 'case_id', p_case_id, 'status', 'draft');
end $$;

revoke all on function prepare_referrals(int) from public, anon, authenticated;
revoke all on function save_message_draft(bigint, text, text, text, text, text, text, text) from public, anon, authenticated;
grant execute on function prepare_referrals(int) to service_role;
grant execute on function save_message_draft(bigint, text, text, text, text, text, text, text) to service_role;
