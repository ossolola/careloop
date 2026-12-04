-- CareLoop, December 2026: the gaps from the challenge brief.
-- Run this whole file once in the Supabase SQL editor, BEFORE the updated function files. Safe to re-run.

-- ---------- Gap 1: Arabic ----------
-- The patient's language, and an English copy of every non-English message for the care team.

alter table patients add column if not exists language text not null default 'en';
alter table patients drop constraint if exists patients_language_check;
alter table patients add constraint patients_language_check check (language in ('en', 'ar'));

alter table messages add column if not exists language text not null default 'en';
alter table messages add column if not exists body_en text;

-- An Arabic-speaking demo patient for Dr Aisha Demo: CL-0025 (test case TC24), renamed to match.
update patients
   set given_name = 'Mariam', family_name = 'Saeed', language = 'ar',
       fhir = jsonb_set(fhir, '{entry}', (
         select jsonb_agg(case when e->'resource'->>'resourceType' = 'Patient'
                               then jsonb_set(jsonb_set(e, '{resource,name}', '[{"given": ["Mariam"], "family": "Saeed"}]'),
                                              '{resource,communication}', '[{"language": {"coding": [{"system": "urn:ietf:bcp:47", "code": "ar"}], "text": "Arabic"}, "preferred": true}]')
                               else e end)
           from jsonb_array_elements(fhir->'entry') e))
 where mrn = 'CL-0025';


-- ---------- Gap 2: "I understand" ----------
-- When the patient confirmed in the app that they understood their result and what to do next.
alter table cases add column if not exists understood_at timestamptz;

-- ---------- Gaps 3 and 5: referral accept or decline, and a view for the receiving service ----------
-- Every referral now has an answer from the receiving side: waiting, accepted or declined (with a reason).
-- Referrals made before this change count as accepted, so nothing already in progress gets escalated.
-- The backfill only runs the first time, when the column is being added.
do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'referrals' and column_name = 'acceptance') then
    alter table referrals add column acceptance text not null default 'waiting';
    alter table referrals add column responded_at timestamptz;
    alter table referrals add column responded_by text;
    alter table referrals add column decline_reason text;
    update referrals set acceptance = 'accepted', responded_at = created_at, responded_by = 'system:before-acceptance';
  end if;
end $$;
alter table referrals drop constraint if exists referrals_acceptance_check;
alter table referrals add constraint referrals_acceptance_check check (acceptance in ('waiting', 'accepted', 'declined'));

-- Staff at a receiving service sign in with this link to their service.
alter table practitioners add column if not exists service_id text references services(id);

insert into settings (key, value) values ('accept_within_days', '2') on conflict (key) do nothing;

-- ---------- Gap 4: clinicians ask each other a question inside the case ----------
create table if not exists case_questions (
  id           bigint generated always as identity primary key,
  case_id      bigint not null references cases(id) on delete cascade,
  asked_by     text not null references practitioners(id),
  asked_to     text not null references practitioners(id),
  question     text not null,
  asked_at     timestamptz not null default now(),
  answer       text,
  answered_by  text references practitioners(id),
  answered_at  timestamptz
);
create index if not exists case_questions_to_idx on case_questions (asked_to) where answered_at is null;
alter table case_questions enable row level security;

-- ---------- Gap 6: the confirmatory test is its own step before a case closes ----------
alter table cases add column if not exists confirm_test    text;
alter table cases add column if not exists confirm_result  text;
alter table cases add column if not exists confirm_finding text;
alter table cases drop constraint if exists cases_confirm_finding_check;
alter table cases add constraint cases_confirm_finding_check check (confirm_finding in ('confirmed', 'not_confirmed', 'inconclusive'));
alter table cases add column if not exists confirm_at      timestamptz;
alter table cases add column if not exists confirm_by      text;

-- ---------- Gap 7: text nudges by SMS or WhatsApp ----------
-- A text never carries results. It only tells the patient there's a new message and to open the app or call the clinic.
-- Texts wait in text_outbox; workflow 3 sends them once a gateway (e.g. Twilio) is connected and text_gateway is set.
alter table patients add column if not exists text_channel text not null default 'sms';
alter table patients drop constraint if exists patients_text_channel_check;
alter table patients add constraint patients_text_channel_check check (text_channel in ('none', 'sms', 'whatsapp'));

create table if not exists text_outbox (
  id          bigint generated always as identity primary key,
  message_id  bigint references messages(id) on delete cascade,
  case_id     bigint references cases(id) on delete cascade,
  channel     text not null check (channel in ('sms', 'whatsapp')),
  to_phone    text not null,
  body        text not null,
  status      text not null default 'queued' check (status in ('queued', 'sent', 'failed')),
  created_at  timestamptz not null default now(),
  sent_at     timestamptz,
  error       text
);
alter table text_outbox enable row level security;

insert into settings (key, value) values ('text_gateway', '') on conflict (key) do nothing;

-- ---------- Gap 11: after the visit, does the patient know what to do next? ----------
alter table cases add column if not exists next_steps_clear boolean;           -- the patient's answer after the visit
alter table cases add column if not exists next_steps_at    timestamptz;
alter table cases add column if not exists next_steps_done_at timestamptz;     -- the care team followed up an "I'm not sure"
alter table cases add column if not exists next_steps_done_by text;

-- ---------- P3 teleconsult link ----------
-- A booked video consultation gets its own hard-to-guess meeting link. The demo uses Jitsi Meet;
-- a pilot would put the teleconsult provider's own link format in the setting.
alter table referrals add column if not exists video_url text;
insert into settings (key, value) values ('video_link_template', 'https://meet.jit.si/CareLoop-{token}') on conflict (key) do nothing;

select mrn, given_name, family_name, language from patients where mrn = 'CL-0025';
