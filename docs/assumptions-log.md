# Assumptions log

Notes on what I assumed while building. The final version of these, with the limitations, is in [technical-documentation.md](technical-documentation.md).

## Assumptions

- Using synthetic patient data. No test data was provided and I can't use real patient records. The organisers said synthetic is fine.
- Patients come from Synthea (seed 2026), so names are American. Everything else (district, phone, insurance plan, family doctor, clinic) is made up for Abu Dhabi.
- Adults 18 to 75 only. That's the age range given for this challenge.
- Every patient has insurance with a provider network. This was said for Abu Dhabi during the explainer session.
- Every patient has a primary care doctor, and flagged cases go back to them first.
- Malaffi and Sahatna are mocked for now. I don't have access to them. The data follows FHIR so a real connection later should be manageable.
- Abnormal results are flagged with fixed rules, not AI. Gemini only writes the messages patients read. I want the flagging to be something a doctor can check line by line.
- Thresholds come from ADA, AHA/ACC, WHO and KDIGO, plus the DoH 2025 cervical and breast screening standards. I couldn't find Abu Dhabi's own numbers for BP, sugar, BMI, cholesterol or kidney function.
- "5 working days" is coded as 7 calendar days. "Next screening" is coded as 3 years.
- A receiving service has 2 days to accept a referral before the coordinator is told. That's my default and a setting.
- A referral to the patient's own family doctor counts as accepted. Only referrals to another service wait for an answer.
- P1 and P2 cases need a confirmatory test result before a doctor can close them. P3 and P4 don't, since they're advice or recall.
- Text alerts default to SMS for patients with a phone who agreed to messages, because clinics in the UAE already text appointment reminders. The patient can switch to WhatsApp or turn texts off.
- Arabic messages use fixed templates, not Gemini, so the wording can be reviewed once and stays the same.

## Dependencies

- n8n (self-hosted in Docker). Needs to be reachable online so the judges can test it. Right now that's through ngrok.
- Supabase, free tier, Europe region. A real pilot would host the data in the UAE.
- Gemini API. If it's down, messages fall back to fixed templates.
- Synthea, for generating the test patients.

## Limitations

- Not tested on real patients or in a real clinic. Test results only show the logic works on synthetic cases.
- Some rules are my proposals and still need a doctor to confirm them: diastolic higher than systolic, patients over 75, cervical or mammogram results on a male record, random glucose between 11.1 and 16.6, and the low blood pressure rule (systolic under 90) added in December.
- The Arabic wording hasn't been checked by a native-speaking clinician yet.
- FIT, cervical and mammogram results use placeholder codes. A pilot would map them to proper LOINC or SNOMED codes.
- Lung cancer screening, full blood count, depression screening and the hearing and vision checks are left out to keep the build tight.

## Settled during the build

- Who handles follow-up day to day: the facility screening coordinator, as the DoH cancer screening standards describe. In the demo that's Layla. The family doctor approves messages and records outcomes.
- Submission format: a working prototype link, a demo video and technical documentation.
- A stable link for judges: n8n is reached through a fixed ngrok domain, so the address no longer changes when it restarts.

## Still open

- HPV-positive pathway. The DoH cervical standard points to an Appendix 1 that's empty in the published copy. CareLoop refers HPV-positive results for colposcopy within 3 months, which needs a clinician to confirm.
