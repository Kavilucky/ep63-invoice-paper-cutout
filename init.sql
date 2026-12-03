-- Эп. 63: реестр договоров, счетов, актов, платежей и производственный календарь веб-студии.
-- Все клиенты, ИНН, суммы и даты ниже выдуманы (пример). Деньги хранятся в копейках целым числом.

CREATE TABLE clients (
  id          bigserial PRIMARY KEY,
  name        text NOT NULL,
  inn         text NOT NULL UNIQUE CHECK (inn ~ '^[0-9]{10}([0-9]{2})?$'),
  tg_chat_id  bigint               -- клиент должен сам написать боту /start, иначе бот не может ему писать
);

CREATE TABLE contracts (
  id             bigserial PRIMARY KEY,
  client_id      bigint NOT NULL REFERENCES clients(id),
  monthly_kopeks bigint NOT NULL CHECK (monthly_kopeks > 0),
  billing_day    int NOT NULL CHECK (billing_day BETWEEN 1 AND 28),
  due_days       int NOT NULL DEFAULT 7 CHECK (due_days BETWEEN 1 AND 60),
  active         boolean NOT NULL DEFAULT true
);

CREATE TABLE invoices (
  id            bigserial PRIMARY KEY,
  number        text NOT NULL UNIQUE,
  contract_id   bigint NOT NULL REFERENCES contracts(id),
  period        date NOT NULL,
  issued_on     date NOT NULL,
  due_on        date NOT NULL,
  amount_kopeks bigint NOT NULL CHECK (amount_kopeks > 0),
  paid_kopeks   bigint NOT NULL DEFAULT 0 CHECK (paid_kopeks >= 0 AND paid_kopeks <= amount_kopeks),
  status        text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'paid')),
  sent_at       timestamptz,
  UNIQUE (contract_id, period)
);

CREATE TABLE acts (
  id         bigserial PRIMARY KEY,
  invoice_id bigint NOT NULL UNIQUE REFERENCES invoices(id),
  status     text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'closed')),
  closed_at  timestamptz
);

CREATE TABLE payments (
  id            bigserial PRIMARY KEY,
  source_key    text NOT NULL UNIQUE,   -- отпечаток строки выписки: защита от повторной отправки
  payer_inn     text NOT NULL,
  amount_kopeks bigint NOT NULL CHECK (amount_kopeks > 0),
  purpose       text NOT NULL DEFAULT '',
  invoice_id    bigint REFERENCES invoices(id),
  status        text NOT NULL CHECK (status IN ('auto', 'review', 'confirmed', 'rejected')),
  reason        text NOT NULL DEFAULT '',
  decided_by    bigint,
  created_at    timestamptz NOT NULL DEFAULT now()
);

-- Производственный календарь заполняете вы по официальному календарю своего года.
-- Дата без строки в таблице означает ошибку, а не догадку.
CREATE TABLE work_calendar (
  d          date PRIMARY KEY,
  is_workday boolean NOT NULL,
  note       text NOT NULL DEFAULT ''
);

CREATE TABLE touches (
  invoice_id bigint NOT NULL REFERENCES invoices(id),
  stage      text NOT NULL CHECK (stage IN ('before', 'due', 'escalate')),
  sent_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (invoice_id, stage)
);

CREATE FUNCTION next_workday(p_d date) RETURNS date LANGUAGE plpgsql STABLE AS $$
DECLARE v date := p_d; w boolean;
BEGIN
  LOOP
    SELECT is_workday INTO w FROM work_calendar WHERE d = v;
    IF NOT FOUND THEN RAISE EXCEPTION 'в work_calendar нет даты %: дополните календарь', v; END IF;
    IF w THEN RETURN v; END IF;
    v := v + 1;
  END LOOP;
END $$;

-- Выставляет счета и открывает акты тем договорам, чей день счёта (с переносом на рабочий) приходится на p_day.
CREATE FUNCTION issue_invoices(p_day date) RETURNS int LANGUAGE plpgsql AS $$
DECLARE c record; m date; v_id bigint; n int := 0;
BEGIN
  IF next_workday(p_day) <> p_day THEN RETURN 0; END IF;
  FOR c IN SELECT * FROM contracts WHERE active LOOP
    FOREACH m IN ARRAY ARRAY[date_trunc('month', p_day)::date, (date_trunc('month', p_day) - interval '1 month')::date] LOOP
      CONTINUE WHEN NOT EXISTS (SELECT 1 FROM work_calendar WHERE d = m + (c.billing_day - 1));
      CONTINUE WHEN next_workday(m + (c.billing_day - 1)) <> p_day;
      INSERT INTO invoices (number, contract_id, period, issued_on, due_on, amount_kopeks)
      VALUES (to_char(m, 'YYMM') || '-' || lpad(c.id::text, greatest(4, length(c.id::text)), '0'),
              c.id, m, p_day, p_day + c.due_days, c.monthly_kopeks)
      ON CONFLICT (contract_id, period) DO NOTHING RETURNING id INTO v_id;
      IF v_id IS NOT NULL THEN INSERT INTO acts (invoice_id) VALUES (v_id); n := n + 1; END IF;
    END LOOP;
  END LOOP;
  RETURN n;
END $$;

-- Ловушка 1. Акт закрывается сам, только когда по ИНН найден ровно один открытый счёт без оплат на эту же сумму
-- до копейки (и номер счёта в назначении, если он есть, совпадает). Всё остальное ждёт кнопки человека.
CREATE FUNCTION register_payment(p_key text, p_inn text, p_kopeks bigint, p_purpose text, p_number text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_pay bigint; v_exact bigint[]; v_open bigint[]; v_inv bigint; v_reason text; v_status text;
BEGIN
  IF EXISTS (SELECT 1 FROM payments WHERE source_key = p_key) THEN RETURN jsonb_build_object('status', 'duplicate'); END IF;
  PERFORM 1 FROM invoices i JOIN contracts c ON c.id = i.contract_id JOIN clients k ON k.id = c.client_id
    WHERE k.inn = p_inn AND i.status = 'open' FOR UPDATE OF i;
  SELECT array_agg(i.id ORDER BY i.due_on),
         array_agg(i.id ORDER BY i.due_on) FILTER (WHERE i.paid_kopeks = 0 AND i.amount_kopeks = p_kopeks
                                                   AND (p_number IS NULL OR i.number = p_number))
    INTO v_open, v_exact
    FROM invoices i JOIN contracts c ON c.id = i.contract_id JOIN clients k ON k.id = c.client_id
    WHERE k.inn = p_inn AND i.status = 'open';
  IF coalesce(array_length(v_exact, 1), 0) = 1 THEN
    v_inv := v_exact[1]; v_status := 'auto'; v_reason := 'сумма совпала до копейки';
  ELSE
    v_status := 'review';
    SELECT id INTO v_inv FROM invoices WHERE id = ANY (coalesce(v_open, '{}')) AND number = p_number;
    IF v_inv IS NULL AND coalesce(array_length(v_open, 1), 0) = 1 THEN v_inv := v_open[1]; END IF;
    v_reason := CASE WHEN v_open IS NULL THEN 'по этому ИНН нет открытых счетов (возможно, платит другое юрлицо)'
                     WHEN coalesce(array_length(v_exact, 1), 0) > 1 THEN 'несколько счетов на эту сумму'
                     ELSE 'сумма или номер счёта не совпали' END;
  END IF;
  INSERT INTO payments (source_key, payer_inn, amount_kopeks, purpose, invoice_id, status, reason)
  VALUES (p_key, p_inn, p_kopeks, p_purpose, v_inv, v_status, v_reason) RETURNING id INTO v_pay;
  IF v_status = 'auto' THEN
    UPDATE invoices SET paid_kopeks = amount_kopeks, status = 'paid' WHERE id = v_inv;
    UPDATE acts SET status = 'closed', closed_at = now() WHERE invoice_id = v_inv;
  END IF;
  RETURN jsonb_build_object('status', v_status, 'reason', v_reason, 'payment_id', v_pay, 'invoice_id', v_inv,
    'number', (SELECT number FROM invoices WHERE id = v_inv),
    'left_kopeks', (SELECT amount_kopeks - paid_kopeks FROM invoices WHERE id = v_inv));
END $$;

-- Решение человека. Частичная оплата уменьшает остаток; акт закрывается, только когда остаток равен нулю.
-- Переплату база не принимает.
CREATE FUNCTION confirm_payment(p_payment bigint, p_invoice bigint, p_admin bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE p payments%ROWTYPE; i invoices%ROWTYPE; v_left bigint;
BEGIN
  SELECT * INTO p FROM payments WHERE id = p_payment FOR UPDATE;
  IF NOT FOUND OR p.status <> 'review' THEN RETURN jsonb_build_object('ok', false, 'reason', 'платёж не найден или уже решён'); END IF;
  SELECT * INTO i FROM invoices WHERE id = p_invoice FOR UPDATE;
  IF NOT FOUND OR i.status <> 'open' THEN RETURN jsonb_build_object('ok', false, 'reason', 'счёт не найден или уже оплачен'); END IF;
  v_left := i.amount_kopeks - i.paid_kopeks - p.amount_kopeks;
  IF v_left < 0 THEN RETURN jsonb_build_object('ok', false, 'reason', 'платёж больше остатка по счёту: разберите переплату вручную'); END IF;
  UPDATE invoices SET paid_kopeks = paid_kopeks + p.amount_kopeks,
                      status = CASE WHEN v_left = 0 THEN 'paid' ELSE 'open' END WHERE id = i.id;
  IF v_left = 0 THEN UPDATE acts SET status = 'closed', closed_at = now() WHERE invoice_id = i.id; END IF;
  UPDATE payments SET status = 'confirmed', invoice_id = i.id, decided_by = p_admin WHERE id = p.id;
  RETURN jsonb_build_object('ok', true, 'number', i.number, 'left_kopeks', v_left);
END $$;

CREATE FUNCTION reject_payment(p_payment bigint, p_admin bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  UPDATE payments SET status = 'rejected', decided_by = p_admin WHERE id = p_payment AND status = 'review';
  IF FOUND THEN RETURN jsonb_build_object('ok', true); END IF;
  RETURN jsonb_build_object('ok', false, 'reason', 'платёж не найден или уже решён');
END $$;

-- Ловушка 2. Лестница касаний только по рабочим дням: за 5 дней до срока, в день срока, эскалация менеджеру через 3 дня.
-- Для каждого счёта берётся только самая поздняя наступившая ступень, чтобы после простоя клиент не получил пачку писем.
CREATE FUNCTION due_touches(p_day date)
RETURNS TABLE (invoice_id bigint, number text, stage text, client text, chat_id bigint, left_kopeks bigint, due_on date)
LANGUAGE plpgsql STABLE AS $$
BEGIN
  IF next_workday(p_day) <> p_day THEN RETURN; END IF;
  RETURN QUERY
  SELECT i.id, i.number, s.stage, k.name, k.tg_chat_id, i.amount_kopeks - i.paid_kopeks, i.due_on
  FROM invoices i
  JOIN contracts c ON c.id = i.contract_id
  JOIN clients k ON k.id = c.client_id
  CROSS JOIN LATERAL (
    SELECT v.stage FROM (VALUES ('before', -5, 1), ('due', 0, 2), ('escalate', 3, 3)) AS v(stage, shift, ord)
    WHERE i.due_on + v.shift <= p_day AND next_workday(i.due_on + v.shift) <= p_day
    ORDER BY v.ord DESC LIMIT 1
  ) s
  WHERE i.status = 'open' AND NOT EXISTS (SELECT 1 FROM touches t WHERE t.invoice_id = i.id AND t.stage = s.stage);
END $$;

-- Выдуманные примеры: 2 клиента и календарь 2026-2027, где отмечены только субботы и воскресенья.
-- Праздники и переносы ОБЯЗАТЕЛЬНО внесите сами по официальному производственному календарю.
INSERT INTO clients (name, inn) VALUES ('ООО «Пример»', '0000000000'), ('ИП Пример', '000000000000');
INSERT INTO contracts (client_id, monthly_kopeks, billing_day, due_days) VALUES (1, 1400000, 1, 7), (2, 900000, 15, 7);
INSERT INTO work_calendar (d, is_workday)
  SELECT g::date, extract(isodow FROM g) < 6 FROM generate_series('2026-01-01'::date, '2027-12-31'::date, interval '1 day') g;
