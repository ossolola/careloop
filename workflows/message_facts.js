// Workflow 2, "Build message facts" (Run once for all items).
// Turns each referred case into plain facts for the message. No names, no IDs, no contact details.
const LABEL = {
  BP_SEVERE: 'blood pressure', BP_STAGE2: 'blood pressure', BP_STAGE1: 'blood pressure', BP_ELEVATED: 'blood pressure', BP_LOW: 'blood pressure',
  A1C_DIABETES: 'HbA1c (average blood sugar)', A1C_PREDIABETES: 'HbA1c (average blood sugar)',
  GLU_SEVERE: 'blood sugar', GLU_FASTING_DIABETES: 'fasting blood sugar', GLU_FASTING_PREDIABETES: 'fasting blood sugar', GLU_RANDOM_HIGH: 'blood sugar',
  BMI_OBESE: 'BMI (weight for height)', BMI_OVERWEIGHT: 'BMI (weight for height)',
  LDL_SEVERE: 'LDL cholesterol', EGFR_G5: 'kidney function (eGFR)', EGFR_G4: 'kidney function (eGFR)', EGFR_G3: 'kidney function (eGFR)',
  FIT_POS: 'bowel screening test (FIT)', HPV_POS: 'cervical screening test', CERVIX_LESION: 'cervical screening check', CERVIX_UNSAT: 'cervical screening sample',
  MAMMO_SUSPICIOUS: 'mammogram', MAMMO_SHORT_INTERVAL: 'mammogram',
};
const fmtDate = iso => new Date(iso).toLocaleDateString('en-GB', { day: 'numeric', month: 'long', year: 'numeric', timeZone: 'Asia/Dubai' });

// Arabic. A fixed template, written once and checked by people: no AI rewording in Arabic, so nothing
// can slip past the diagnosis-word check. Names of doctors, clinics and services stay as they are.
const LABEL_AR = {
  BP_SEVERE: 'ضغط الدم', BP_STAGE2: 'ضغط الدم', BP_STAGE1: 'ضغط الدم', BP_ELEVATED: 'ضغط الدم', BP_LOW: 'ضغط الدم',
  A1C_DIABETES: 'السكر التراكمي (HbA1c)', A1C_PREDIABETES: 'السكر التراكمي (HbA1c)',
  GLU_SEVERE: 'سكر الدم', GLU_FASTING_DIABETES: 'سكر الدم الصائم', GLU_FASTING_PREDIABETES: 'سكر الدم الصائم', GLU_RANDOM_HIGH: 'سكر الدم',
  BMI_OBESE: 'مؤشر كتلة الجسم (BMI)', BMI_OVERWEIGHT: 'مؤشر كتلة الجسم (BMI)',
  LDL_SEVERE: 'الكوليسترول الضار (LDL)', EGFR_G5: 'وظائف الكلى (eGFR)', EGFR_G4: 'وظائف الكلى (eGFR)', EGFR_G3: 'وظائف الكلى (eGFR)',
  FIT_POS: 'فحص الدم الخفي في البراز (FIT)', HPV_POS: 'فحص عنق الرحم', CERVIX_LESION: 'فحص عنق الرحم', CERVIX_UNSAT: 'عينة فحص عنق الرحم',
  MAMMO_SUSPICIOUS: 'صورة الثدي الشعاعية (الماموغرام)', MAMMO_SHORT_INTERVAL: 'صورة الثدي الشعاعية (الماموغرام)',
};
const AR_MONTHS = ['يناير', 'فبراير', 'مارس', 'أبريل', 'مايو', 'يونيو', 'يوليو', 'أغسطس', 'سبتمبر', 'أكتوبر', 'نوفمبر', 'ديسمبر'];
const fmtDateAr = iso => {   // '15 ديسمبر 2026', the same as fmt_date_ar() in the database
  const d = new Date(new Date(iso).getTime() + 4 * 3600e3);
  return `${d.getUTCDate()} ${AR_MONTHS[d.getUTCMonth()]} ${d.getUTCFullYear()}`;
};

const iso = s => `\u2068${s}\u2069`;   // keeps English names in an Arabic sentence in their own direction

function buildArabic(c) {
  const valueAr = v => String(v).replace(/, fasting$/, '، صائم').replace(/, random$/, '، عشوائي');
  const readings = (c.findings || []).filter(f => LABEL_AR[f.rule_code]).map(f => `${LABEL_AR[f.rule_code]}: ${valueAr(f.value)}`);
  const refs = c.referrals || [];
  const first = refs[0];
  const deadline = fmtDateAr(c.due_at);
  let next_step;
  if (c.priority === 'P1' && c.route === 'same_day_call') {
    next_step = `سيتصل بك فريق الرعاية في ${iso(c.clinic)} اليوم للحديث عن نتائجك.`;
  } else if (c.priority === 'P1') {
    next_step = `تحتاج إلى موعد مع ${iso(first.to)} على الفور. سيتصل بك فريق الرعاية اليوم لترتيب الموعد.`;
  } else if (!first) {
    const codes = (c.findings || []).map(f => f.rule_code);
    if (codes.includes('CERVIX_UNSAT')) {
      next_step = `تعذّرت قراءة العينة المأخوذة في فحص عنق الرحم، لذلك يجب إعادة الفحص. يُرجى حجز موعد لإعادة الفحص في ${iso(c.clinic)} قبل ${deadline}.`;
    } else if (codes.includes('MAMMO_SHORT_INTERVAL')) {
      next_step = `تحتاج صورة الثدي الشعاعية إلى صورة متابعة للتأكد من عدم حدوث أي تغيير. يُرجى حجزها قبل ${deadline}.`;
    } else {
      next_step = 'لا تحتاج إلى موعد الآن. يمكن أن تساعدك تغييرات بسيطة، مثل ممارسة النشاط البدني بانتظام والتقليل من الملح والسكر، وسنذكّرك بموعد فحصك القادم.';
    }
  } else if (first.mode === 'teleconsult') {
    next_step = `يُرجى حجز استشارة عبر الفيديو مع ${iso(first.to)} قبل ${deadline}.`;
  } else {
    const places = refs.map(r => r.to === r.place ? iso(r.to) : `${iso(r.to)} في ${iso(r.place)}`);
    next_step = `يُرجى حجز موعد مع ${places.join(' ومع ')} قبل ${deadline}.`;
  }
  const safety = c.priority === 'P1'
    ? 'إذا شعرت بألم في الصدر أو صداع شديد أو صعوبة في التنفس أو بتوعّك شديد، فاتصل بالرقم 998 فورًا.' : '';
  return [
    'نتائج فحصك الصحي الأخير تحتاج إلى متابعة.',
    readings.length ? `النتائج التي سيناقشها طبيبك معك: ${readings.join('؛ ')}.` : '',
    next_step,
    'هذا ليس تشخيصًا. سيشرح لك طبيبك ما تعنيه هذه النتائج بالنسبة لك.',
    safety,
  ].filter(Boolean).join(' ');
}

function build(c) {
  const readings = (c.findings || []).filter(f => LABEL[f.rule_code]).map(f => `${LABEL[f.rule_code]}: ${f.value}`);
  const refs = c.referrals || [];
  const first = refs[0];
  const deadline = fmtDate(c.due_at);
  let next_step, must_mention = [deadline];
  if (c.priority === 'P1' && c.route === 'same_day_call') {
    next_step = `Your care team at ${c.clinic} will call you today to talk about your results.`;
    must_mention = [c.clinic];
  } else if (c.priority === 'P1') {
    next_step = `You need an appointment with the ${first.to} straight away. Your care team will call you today to arrange it.`;
    must_mention = [first.to];
  } else if (!first) {
    const codes = (c.findings || []).map(f => f.rule_code);
    if (codes.includes('CERVIX_UNSAT')) {
      next_step = `The sample from your cervical screening could not be read, so the test needs to be repeated. Please book a repeat test at ${c.clinic} by ${deadline}.`;
      must_mention.push(c.clinic);
    } else if (codes.includes('MAMMO_SHORT_INTERVAL')) {
      next_step = `Your mammogram needs a follow-up scan to check that nothing has changed. Please book it by ${deadline}.`;
    } else {
      next_step = `You don't need an appointment now. Small changes like regular activity and less salt and sugar can help, and we will remind you about your next check.`;
      must_mention = [];
    }
  } else if (first.mode === 'teleconsult') {
    next_step = `Please book a video consultation with the ${first.to} by ${deadline}.`;
    must_mention.push(first.to);
  } else {
    const places = refs.map(r => r.to === r.place ? `the ${r.to}` : `${r.to} at ${r.place}`);
    next_step = `Please book an appointment with ${places.join(' and with ')} by ${deadline}.`;
    must_mention.push(...refs.map(r => r.to));
  }
  const safety = c.priority === 'P1'
    ? 'If you have chest pain, a severe headache, trouble breathing or feel very unwell, call 998 now.' : '';
  const template = [
    'Your recent health screening results need a follow-up.',
    readings.length ? `Results to discuss: ${readings.join('; ')}.` : '',
    next_step,
    'This is not a diagnosis. Your doctor will explain what the results mean for you.',
    safety,
  ].filter(Boolean).join(' ');
  const coordinator_note = `Patient declined app messages. Contact by phone or at the clinic. ${c.priority} case, `
    + `${readings.join('; ') || 'see findings'}. Next step: ${next_step} Deadline ${deadline}.`;
  const internal = c.channel === 'internal';
  const arabic = !internal && c.language === 'ar';   // coordinator notes stay in English: they're for staff
  return {
    case_id: c.case_id, priority: c.priority, channel: c.channel,
    language: arabic ? 'ar' : 'en',
    facts: { age_band: `${Math.floor(c.age / 10) * 10}s`, sex: c.sex, urgency: c.priority, readings, next_step, deadline },
    must_mention, safety, template,
    needs_ai: !internal && !arabic,
    kind: internal ? 'coordinator-note' : 'result',
    final_body: internal ? coordinator_note : arabic ? buildArabic(c) : null,
    body_en: arabic ? template : null,     // the English copy the doctor reads beside the Arabic
    drafted_by: internal || arabic ? 'template' : null,
    check_notes: internal ? 'consent declined: coordinator note, no AI' : arabic ? 'Arabic: fixed template, no AI' : null,
  };
}
if (typeof module !== 'undefined') module.exports = { build };
