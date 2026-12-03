// Локальные проверки без Docker: разбор команд и выписки, защита от выдуманных моделью реквизитов,
// зеркало правил PostgreSQL (сверка до копейки, лестница касаний по рабочим дням), права администратора.
// Функции из верхней части подставляются в узлы Code сценария n8n. SQL этим скриптом НЕ выполняется.
// Запуск: node validate_logic.mjs

export function isAdmin(fromId, adminId) {
  return Number(adminId) !== 0 && String(fromId) === String(adminId);
}

export function parseCommand(text) {
  const t = String(text || '').trim();
  if (/^\/start\b/.test(t)) return { kind: 'start' };
  let m = /^\/pay\s+([\s\S]{10,1000})$/.exec(t);
  if (m) return { kind: 'pay', line: m[1].replace(/\s+/g, ' ').trim() };
  m = /^\/assign\s+(\d{1,12})\s+(\d{4}-\d{4,})$/.exec(t);
  if (m) return { kind: 'assign', paymentId: Number(m[1]), number: m[2] };
  return { kind: 'help' };
}

export function parseCallback(data) {
  let m = /^ok:(\d{1,12}):(\d{1,12})$/.exec(String(data || ''));
  if (m) return { action: 'ok', paymentId: Number(m[1]), invoiceId: Number(m[2]) };
  m = /^no:(\d{1,12})$/.exec(String(data || ''));
  if (m) return { action: 'no', paymentId: Number(m[1]), invoiceId: 0 };
  return null;
}

// "90 000,00" -> 9000000. Только целые копейки, без вычислений с плавающей точкой.
export function parseRubles(value) {
  const s = String(value ?? '').replace(/[\s  ]/g, '').replace(/(руб(лей|ля|ль)?\.?|р\.|₽)$/i, '');
  const m = /^(\d{1,12})(?:[.,](\d{1,2}))?$/.exec(s);
  if (!m) return null;
  const k = Number(m[1]) * 100 + Number((m[2] || '').padEnd(2, '0'));
  return k > 0 ? k : null;
}

export function amountsInText(line) {
  const found = String(line).match(/\d{1,3}(?:[   ]\d{3})+(?:[.,]\d{1,2})?|\d+(?:[.,]\d{1,2})?/g) || [];
  return found.map(parseRubles).filter((k) => k !== null);
}

// Модели не верим на слово: ИНН, сумма и номер счёта обязаны буквально присутствовать в присланной строке.
export function checkExtraction(model, line) {
  const inn = String(model?.inn ?? '').replace(/\s/g, '');
  if (!/^(\d{10}|\d{12})$/.test(inn)) return { ok: false, why: 'ИНН не распознан' };
  if (!(String(line).match(/\d+/g) || []).includes(inn)) return { ok: false, why: 'такого ИНН нет в строке выписки' };
  const kopeks = parseRubles(model?.amount);
  if (kopeks === null) return { ok: false, why: 'сумма не распознана' };
  if (!amountsInText(line).includes(kopeks)) return { ok: false, why: 'такой суммы нет в строке выписки' };
  let number = String(model?.invoice_number ?? '').trim();
  if (!/^\d{4}-\d{4,}$/.test(number) || !String(line).includes(number)) number = null;
  return { ok: true, inn, kopeks, number };
}

export function rub(kopeks) {
  const k = Math.abs(Number(kopeks));
  return String(Math.floor(k / 100)).replace(/\B(?=(\d{3})+(?!\d))/g, ' ') + ',' + String(k % 100).padStart(2, '0') + ' ₽';
}

// ---------- зеркало SQL (только для проверки правил) ----------
export function matchPayment(open, kopeks, number = null) {
  const exact = open.filter((i) => i.paid === 0 && i.amount === kopeks && (number === null || i.number === number));
  if (exact.length === 1) return { status: 'auto', invoice: exact[0].id };
  const byNumber = open.find((i) => i.number === number);
  return { status: 'review', invoice: byNumber ? byNumber.id : open.length === 1 ? open[0].id : null };
}

export function confirmMirror(inv, kopeks) {
  const left = inv.amount - inv.paid - kopeks;
  if (left < 0) return { ok: false };
  return { ok: true, left, actClosed: left === 0 };
}

const addDays = (d, n) => new Date(Date.parse(d + 'T00:00:00Z') + n * 864e5).toISOString().slice(0, 10);

export function nextWorkday(d, holidays = []) {
  let x = d;
  for (let i = 0; i < 40; i++) {
    const w = new Date(x + 'T00:00:00Z').getUTCDay();
    if (w !== 0 && w !== 6 && !holidays.includes(x)) return x;
    x = addDays(x, 1);
  }
  throw new Error('нет рабочего дня');
}

export function dueTouch(dueOn, today, sent = [], holidays = []) {
  if (nextWorkday(today, holidays) !== today) return null;
  const ladder = [['escalate', 3], ['due', 0], ['before', -5]];
  const hit = ladder.find(([, s]) => nextWorkday(addDays(dueOn, s), holidays) <= today);
  return hit && !sent.includes(hit[0]) ? hit[0] : null;
}

// ---------- проверки ----------
if (process.argv[1] && process.argv[1].replace(/\\/g, '/').endsWith('validate_logic.mjs')) {
  let pass = 0, fail = 0;
  const t = (name, got, want) => {
    const ok = JSON.stringify(got) === JSON.stringify(want);
    ok ? pass++ : fail++;
    console.log((ok ? 'OK   ' : 'FAIL ') + name + (ok ? '' : ` -> ${JSON.stringify(got)}, ждали ${JSON.stringify(want)}`));
  };
  const line = 'ООО «Пример» ИНН 0000000000 сумма 90 000,00 назначение: поддержка, счет 2612-0001';
  t('команда /pay', parseCommand('/pay ' + line).kind, 'pay');
  t('команда /assign', parseCommand('/assign 7 2612-0001'), { kind: 'assign', paymentId: 7, number: '2612-0001' });
  t('мусор в кнопке отклонён', parseCallback('ok:1;DROP'), null);
  t('рубли в копейки без потерь', parseRubles('140 000,07'), 14000007);
  t('буквы вместо суммы', parseRubles('около 90 тысяч'), null);
  t('реквизиты из строки приняты', checkExtraction({ inn: '0000000000', amount: '90000.00', invoice_number: '2612-0001' }, line), { ok: true, inn: '0000000000', kopeks: 9000000, number: '2612-0001' });
  t('выдуманный моделью ИНН отклонён', checkExtraction({ inn: '1111111111', amount: '90000' }, line).ok, false);
  t('выдуманная моделью сумма отклонена', checkExtraction({ inn: '0000000000', amount: '140000' }, line).ok, false);
  t('выдуманный номер счёта отброшен', checkExtraction({ inn: '0000000000', amount: '90000', invoice_number: '2612-9999' }, line).number, null);
  const inv = { id: 1, number: '2612-0001', amount: 14000000, paid: 0 };
  t('точная сумма закрывает сама', matchPayment([inv], 14000000).status, 'auto');
  t('на копейку меньше: ждёт человека', matchPayment([inv], 13999999).status, 'review');
  t('частичная оплата: ждёт человека', matchPayment([inv], 9000000), { status: 'review', invoice: 1 });
  t('другое юрлицо без счёта: ждёт человека', matchPayment([], 9000000), { status: 'review', invoice: null });
  t('два счёта на одну сумму: ждёт человека', matchPayment([inv, { ...inv, id: 2, number: '2611-0001' }], 14000000).status, 'review');
  t('частичное подтверждение не закрывает акт', confirmMirror(inv, 9000000), { ok: true, left: 5000000, actClosed: false });
  t('переплата не принимается', confirmMirror(inv, 15000000), { ok: false });
  t('суббота переносится на понедельник', nextWorkday('2026-12-05'), '2026-12-07');
  t('праздник из календаря пропускается', nextWorkday('2026-12-07', ['2026-12-07']), '2026-12-08');
  t('в выходной клиенту не пишем', dueTouch('2026-12-10', '2026-12-05'), null);
  t('за 5 дней (выпало на субботу) в понедельник', dueTouch('2026-12-10', '2026-12-07'), 'before');
  t('в день срока', dueTouch('2026-12-10', '2026-12-10', ['before']), 'due');
  t('эскалация через 3 дня по рабочим', dueTouch('2026-12-10', '2026-12-14', ['before', 'due']), 'escalate');
  t('повторно ту же ступень не шлём', dueTouch('2026-12-10', '2026-12-15', ['before', 'due', 'escalate']), null);
  t('чужой не администратор', isAdmin(5, 7), false);
  t('нулевой ADMIN_CHAT_ID никого не пускает', isAdmin(0, 0), false);
  t('формат суммы', rub(14000007), '140 000,07 ₽');
  console.log(`\nИтог: ${pass}/${pass + fail}`);
  process.exitCode = fail ? 1 : 0;
}
