-- 加班門檻與契約刪除休息條文（2026-12-14，Sean 要求）
-- 1. 每場活動可設加班門檻（0–60 分，預設 0＝維持原本行為）：超過表定下班不到門檻分鐘數不提示、不標記「待核准」，工資照樣算到表定下班（計薪邏輯不變）。
--    後台出勤列表上，門檻內且未核准的舊超時標記一併不顯示。
-- 2. 勞動契約第三條刪除「每日連續工作逾 4 小時，於現場安排休息…」一句；上一版模板保留為 payroll_contract_text_v4，已確認的契約仍有效。
-- 回滾：supabase/migrations/20261214_ot_grace_rollback.sql
alter table public.events add column if not exists ot_grace_minutes integer not null default 0
  check (ot_grace_minutes >= 0 and ot_grace_minutes <= 60);

CREATE OR REPLACE FUNCTION public.event_ot_grace(p_event uuid)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select least(60, greatest(0, coalesce((select ot_grace_minutes from public.events where id = p_event), 0))) $function$
;

CREATE OR REPLACE FUNCTION public.admin_attendance_core(p_token text, p_event uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor text := public.admin_actor(p_token, 'events|today'); v_og int := public.event_ot_grace(p_event);
begin
  if v_actor is null then return jsonb_build_object('ok', false, 'error', 'session'); end if;
  return jsonb_build_object('ok', true,
    'settings', (select jsonb_build_object('default_break_minutes', default_break_minutes, 'default_hourly_rate', default_hourly_rate, 'insured_salary', insured_salary,
        'late_grace_minutes', late_grace_minutes, 'late_grace_default', coalesce(public.setting('late_grace_minutes'), '0'),
        'early_grace_minutes', coalesce(early_grace_minutes, 0), 'ot_grace_minutes', coalesce(ot_grace_minutes, 0)) from public.events where id = p_event),
    'default_break_minutes', (select default_break_minutes from public.events where id = p_event),
    'rows', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'person_id', a.person_id, 'name', p.name, 'work_date', a.work_date,
      'clock_in', to_char(a.clock_in at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'),
      'clock_out', to_char(a.clock_out at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'),
      'break_minutes', a.break_minutes, 'source', a.source, 'scheduled_text', a.scheduled_text, 'note', a.note,
      'sched_in', to_char(a.sched_in at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'sched_out', to_char(a.sched_out at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'),
      'in_notice', a.in_notice, 'in_notice_minutes', a.in_notice_minutes, 'in_notice_text', a.in_notice_text,
      -- 加班門檻內的超時（未核准）不顯示：工資本來就算到表定下班，不需要核准（2026-12-14）
      'out_notice', case when a.out_notice = 'overtime' and a.ot_approved_at is null and a.out_notice_minutes <= v_og then null else a.out_notice end,
      'out_notice_minutes', case when a.out_notice = 'overtime' and a.ot_approved_at is null and a.out_notice_minutes <= v_og then null else a.out_notice_minutes end,
      'out_notice_text', case when a.out_notice = 'overtime' and a.ot_approved_at is null and a.out_notice_minutes <= v_og then null else a.out_notice_text end,
      'early_approved', a.early_approved_at is not null, 'ot_approved', a.ot_approved_at is not null,
      'minutes', public.att_minutes(a),
      'holiday', (select h.name from public.holidays h where h.day = a.work_date),
      'staff', (select jsonb_build_object('role', s.role, 'relation', s.relation, 'pay_type', s.pay_type, 'rate', s.rate, 'insured_salary', s.insured_salary, 'deduct_insurance', s.deduct_insurance)
                from public.event_staff s where s.event_id = a.event_id and s.person_id = a.person_id))
      order by a.work_date desc, p.name)
      from public.attendance a join public.people p on p.id = a.person_id where a.event_id = p_event), '[]'::jsonb));
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_set_attendance(p_token text, p_id uuid, p_patch jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor text := public.admin_actor(p_token, 'events'); v_in timestamptz; v_out timestamptz; v_break int; a public.attendance;
  v_ik text; v_in_n int; v_ok text; v_out_n int;
begin
  if v_actor is null then return jsonb_build_object('ok', false, 'error', 'session'); end if;
  begin
    v_in := nullif(p_patch->>'clock_in','')::timestamp at time zone 'Asia/Taipei';
    v_out := nullif(p_patch->>'clock_out','')::timestamp at time zone 'Asia/Taipei';
    v_break := coalesce(nullif(p_patch->>'break_minutes','')::int, 0);
  exception when others then return jsonb_build_object('ok', false, 'error', 'bad_value'); end;
  if v_in is not null and v_out is not null and v_out <= v_in then return jsonb_build_object('ok', false, 'error', 'out_before_in'); end if;
  if v_break < 0 or v_break > 240 then return jsonb_build_object('ok', false, 'error', 'bad_value'); end if;
  select * into a from public.attendance where id = p_id for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  -- 改了時間就依新的時間重算提早／遲到／超時標記（與掃碼時同一套門檻），不再符合的核准一併清掉
  v_ik := a.in_notice; v_in_n := a.in_notice_minutes;
  if a.clock_in is distinct from v_in then
    v_ik := null; v_in_n := null;
    if v_in is not null and a.sched_in is not null then
      if v_in < a.sched_in - interval '1 minute' then
        v_ik := 'early'; v_in_n := ceil(extract(epoch from a.sched_in - v_in) / 60);
      elsif v_in >= a.sched_in + interval '1 minute' and v_in > a.sched_in + make_interval(mins => coalesce(a.grace_minutes, 0)) then
        v_ik := 'late'; v_in_n := floor(extract(epoch from v_in - a.sched_in) / 60);
      end if;
    end if;
  end if;
  v_ok := a.out_notice; v_out_n := a.out_notice_minutes;
  if a.clock_out is distinct from v_out then
    v_ok := null; v_out_n := null;
    -- 超過表定下班不到「加班門檻」分鐘不標記（工資照樣算到表定下班）
    if v_out is not null and a.sched_out is not null and v_out >= a.sched_out + make_interval(mins => public.event_ot_grace(a.event_id) + 1) then
      v_ok := 'overtime'; v_out_n := floor(extract(epoch from v_out - a.sched_out) / 60);
    end if;
  end if;
  update public.attendance set clock_in = v_in, clock_out = v_out, break_minutes = v_break,
    note = nullif(btrim(coalesce(p_patch->>'note','')), ''),
    source = case when source = 'qr' and (clock_in is distinct from v_in or clock_out is distinct from v_out) then 'manual' else source end,
    in_notice = v_ik, in_notice_minutes = v_in_n, out_notice = v_ok, out_notice_minutes = v_out_n,
    early_approved_at = case when v_ik is distinct from 'early' then null else early_approved_at end,
    early_approved_by = case when v_ik is distinct from 'early' then null else early_approved_by end,
    ot_approved_at = case when v_ok is distinct from 'overtime' then null else ot_approved_at end,
    ot_approved_by = case when v_ok is distinct from 'overtime' then null else ot_approved_by end,
    early_grace_minutes = case when a.clock_out is null and v_out is not null then public.event_early_grace(a.event_id) else early_grace_minutes end
  where id = p_id;
  insert into public.audit_log(actor, action, table_name, row_id, detail) values (v_actor, 'attendance_updated', 'attendance', p_id,
    p_patch || jsonb_build_object('before', jsonb_build_object('clock_in', a.clock_in, 'clock_out', a.clock_out, 'in_notice', a.in_notice, 'out_notice', a.out_notice,
      'early_approved', a.early_approved_at is not null, 'ot_approved', a.ot_approved_at is not null)));
  return jsonb_build_object('ok', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.payroll_clock(p_token text, p_ticket text, p_action text, p_ack boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_pid uuid := public.payroll_session_person(p_token); e public.events; v_open public.attendance; v_today date := (now() at time zone 'Asia/Taipei')::date; v_mins int;
  v_s_in timestamptz; v_s_out timestamptz; v_kind text; v_n int; v_text text; v_now timestamptz := now(); v_pay_in timestamptz; v_pay_out timestamptz; v_n_in timestamptz; v_n_out timestamptz;
  v_eg int; -- 早退緩衝：簽退時讀一次，計薪與存檔用同一個值
  v_og int; -- 加班門檻：重複掃碼判斷與超時提示用同一個值
  v_next jsonb := '{}'; -- 隔天凌晨的班：蓋掉「今天已完成」，讓畫面可以簽到
begin
  if v_pid is null then return jsonb_build_object('ok', false, 'error', 'session'); end if;
  select ev.* into e from public.checkin_tickets t join public.events ev on ev.id = t.event_id
  where t.ticket_hash = encode(extensions.digest(coalesce(p_ticket,''), 'sha256'), 'hex') and t.expires_at > now();
  if not found then return jsonb_build_object('ok', false, 'error', 'ticket'); end if;
  select s_in, s_out into v_s_in, v_s_out from public.today_schedule(v_pid, e.id, v_today);
  -- 跨夜班：凌晨時，昨天開始、還沒下班的班次算昨天的班（例如 23:00 的班 00:10 才到）
  if exists (select 1 from public.today_schedule(v_pid, e.id, v_today - 1) y where y.s_in <= v_now and y.s_out > v_now) then
    v_today := v_today - 1;
    select s_in, s_out into v_s_in, v_s_out from public.today_schedule(v_pid, e.id, v_today);
  -- 已經提早簽了隔天的班：過半夜前再掃碼（看狀態、重複簽到、簽退）都照隔天那筆
  elsif exists (select 1 from public.attendance a where a.person_id = v_pid and a.event_id = e.id and a.work_date = v_today + 1 and a.clock_in <= v_now) then
    v_today := v_today + 1;
    select s_in, s_out into v_s_in, v_s_out from public.today_schedule(v_pid, e.id, v_today);
  -- 半夜前提早到：隔天的班 2 小時內開始、今天沒有班或已下班、沒有還沒簽退的紀錄，就算隔天的班（例如 00:00 的班 23:30 到）
  elsif p_action in ('status', 'in') and (v_s_out is null or v_s_out <= v_now)
    and not exists (select 1 from public.attendance a where a.person_id = v_pid and a.event_id = e.id and a.clock_in is not null and a.clock_out is null and a.clock_in > v_now - interval '20 hours')
    and not exists (select 1 from public.attendance a where a.person_id = v_pid and a.event_id = e.id and a.work_date = v_today + 1) then
    select s_in, s_out into v_n_in, v_n_out from public.today_schedule(v_pid, e.id, v_today + 1);
    if v_n_in <= v_now + interval '2 hours' then
      v_today := v_today + 1; v_s_in := v_n_in; v_s_out := v_n_out;
      v_next := jsonb_build_object('state', 'none', 'clock_in', null, 'clock_out', null);
    end if;
  end if;
  if p_action = 'status' then
    return jsonb_build_object('ok', true, 'event', e.name, 'me', (select name from public.people where id = v_pid), 'block', case
        when e.start_date is null or v_today < e.start_date or v_today > coalesce(e.end_date, e.start_date) then 'not_event_day'
        when exists (select 1 from public.shifts where event_id = e.id) and v_s_in is null then 'not_scheduled'
        end,
      'sched_in', to_char(v_s_in at time zone 'Asia/Taipei', 'HH24:MI'), 'sched_out', to_char(v_s_out at time zone 'Asia/Taipei', 'HH24:MI')) || public.checkin_state(v_pid, e.id) || v_next;
  end if;
  if e.start_date is null or v_today < e.start_date or v_today > coalesce(e.end_date, e.start_date) + 1 then
    return jsonb_build_object('ok', false, 'error', 'not_event_day', 'event', e.name);
  end if;
  perform pg_advisory_xact_lock(hashtext('payroll_clock:' || v_pid::text));
  select * into v_open from public.attendance a where a.person_id = v_pid and a.event_id = e.id
    and a.clock_in is not null and a.clock_out is null and a.clock_in > now() - interval '20 hours' order by a.clock_in desc limit 1;
  if p_action = 'in' then
    if v_today > coalesce(e.end_date, e.start_date) then return jsonb_build_object('ok', false, 'error', 'not_event_day', 'event', e.name); end if;
    if exists (select 1 from public.shifts where event_id = e.id) and v_s_in is null then
      return jsonb_build_object('ok', false, 'error', 'not_scheduled', 'event', e.name) || public.checkin_state(v_pid, e.id);
    end if;
    if v_open.id is not null then return jsonb_build_object('ok', false, 'error', 'already_in', 'event', e.name) || public.checkin_state(v_pid, e.id); end if;
    if exists (select 1 from public.attendance where person_id = v_pid and event_id = e.id and work_date = v_today) then
      return jsonb_build_object('ok', false, 'error', 'already_done', 'event', e.name) || public.checkin_state(v_pid, e.id);
    end if;
    -- 提早到：從表定時間起算；遲到：照實際簽到時間起算，不另扣
    if v_s_in is not null and v_now < v_s_in - interval '1 minute' then
      v_kind := 'early'; v_n := ceil(extract(epoch from v_s_in - v_now) / 60);
      v_text := format('表定上班時間為 %s，你提早 %s 分鐘到場。提早到場的時間不計入工時，工資自 %s 起算。如果是主管要求你提早開始工作，請告訴現場主管，由主管在系統核准後改從實際簽到時間計薪。',
        to_char(v_s_in at time zone 'Asia/Taipei', 'HH24:MI'), v_n, to_char(v_s_in at time zone 'Asia/Taipei', 'HH24:MI'));
    elsif v_s_in is not null and v_now >= v_s_in + interval '1 minute' and v_now > v_s_in + make_interval(mins => public.event_grace(e.id)) then
      v_kind := 'late'; v_n := floor(extract(epoch from v_now - v_s_in) / 60);
      v_text := format('表定上班時間為 %s，你已遲到 %s 分鐘。工資自實際簽到時間 %s 起算，只少算未出勤的分鐘數，不另外扣款。',
        to_char(v_s_in at time zone 'Asia/Taipei', 'HH24:MI'), v_n, to_char(v_now at time zone 'Asia/Taipei', 'HH24:MI'));
    end if;
    if v_kind is not null and not coalesce(p_ack, false) then
      return jsonb_build_object('ok', false, 'error', 'need_ack', 'event', e.name, 'notice', jsonb_build_object('kind', v_kind, 'minutes', v_n, 'text', v_text)) || public.checkin_state(v_pid, e.id) || v_next;
    end if;
    insert into public.attendance(person_id, event_id, work_date, clock_in, source, sched_in, sched_out, in_notice, in_notice_minutes, in_notice_text, in_ack_at, grace_minutes)
    values (v_pid, e.id, v_today, v_now, 'qr', v_s_in, v_s_out, v_kind, v_n, v_text, case when v_kind is not null then v_now end, public.event_grace(e.id));
    insert into public.audit_log(actor, action, table_name, row_id, detail) values (v_pid::text, 'clock_in', 'events', e.id, case when v_kind is not null then jsonb_build_object('notice', v_kind, 'minutes', v_n) end);
  elsif p_action = 'out' then
    if v_open.id is null then return jsonb_build_object('ok', false, 'error', 'not_in', 'event', e.name) || public.checkin_state(v_pid, e.id); end if;
    v_og := public.event_ot_grace(e.id);
    -- 剛簽到不到 30 分鐘就簽退：多半是重複掃碼，先請本人確認，避免上班馬上變下班、工時歸零
    if v_now < v_open.clock_in + interval '30 minutes' and not coalesce(p_ack, false)
       and not (v_open.sched_out is not null and v_now >= v_open.sched_out + make_interval(mins => v_og + 1)) then
      v_n := floor(extract(epoch from v_now - v_open.clock_in) / 60);
      return jsonb_build_object('ok', false, 'error', 'need_ack', 'event', e.name, 'notice', jsonb_build_object('kind', 'quick_out', 'minutes', v_n,
        'text', format('你在 %s 才簽到（%s 分鐘前）。如果剛才只是又掃了一次 QR 碼，請按「先不要」；確定簽退的話，今天的工時會結算到現在。',
          to_char(v_open.clock_in at time zone 'Asia/Taipei', 'HH24:MI'), v_n))) || public.checkin_state(v_pid, e.id);
    end if;
    -- 超過表定下班：延長工時需主管核准才計薪；超過不到「加班門檻」分鐘不提示、不標記，工資算到表定下班
    if v_open.sched_out is not null and v_now >= v_open.sched_out + make_interval(mins => v_og + 1) then
      v_kind := 'overtime'; v_n := floor(extract(epoch from v_now - v_open.sched_out) / 60);
      v_text := format('表定下班時間為 %s，現在已超過 %s 分鐘。延長工時須經現場主管核准才計薪，未核准的部分工資計算到 %s。如果是主管要求你留下工作，請告訴主管在系統核准。',
        to_char(v_open.sched_out at time zone 'Asia/Taipei', 'HH24:MI'), v_n, to_char(v_open.sched_out at time zone 'Asia/Taipei', 'HH24:MI'));
      if v_now < v_open.clock_in + interval '30 minutes' then
        v_text := format('你在 %s 才簽到，如果只是又掃了一次 QR 碼請按「先不要」。', to_char(v_open.clock_in at time zone 'Asia/Taipei', 'HH24:MI')) || v_text;
      end if;
      if not coalesce(p_ack, false) then
        return jsonb_build_object('ok', false, 'error', 'need_ack', 'event', e.name, 'notice', jsonb_build_object('kind', v_kind, 'minutes', v_n, 'text', v_text)) || public.checkin_state(v_pid, e.id);
      end if;
    end if;
    v_pay_in := public.att_pay_in(v_open);
    v_eg := public.event_early_grace(e.id);
    v_pay_out := case when v_open.sched_out is not null and v_now > v_open.sched_out and v_open.ot_approved_at is null then v_open.sched_out
      when v_open.sched_out is not null and v_now < v_open.sched_out and v_now >= v_open.sched_out - make_interval(mins => v_eg)
        and v_open.clock_in < v_open.sched_out - make_interval(mins => v_eg) then v_open.sched_out
      else v_now end;
    v_mins := greatest(floor(extract(epoch from v_pay_out - v_pay_in) / 60), 0);
    update public.attendance set clock_out = v_now,
      break_minutes = case when v_mins >= 240 then least(e.default_break_minutes, v_mins) else 0 end,
      out_notice = v_kind, out_notice_minutes = v_n, out_notice_text = v_text, out_ack_at = case when v_kind is not null then v_now end,
      early_grace_minutes = v_eg
    where id = v_open.id;
    insert into public.audit_log(actor, action, table_name, row_id, detail) values (v_pid::text, 'clock_out', 'events', e.id, case when v_kind is not null then jsonb_build_object('notice', v_kind, 'minutes', v_n) end);
  else
    return jsonb_build_object('ok', false, 'error', 'bad_action');
  end if;
  return jsonb_build_object('ok', true, 'event', e.name, 'done', p_action) || public.checkin_state(v_pid, e.id);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_update_event(p_token text, p_id uuid, p_patch jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor text := public.admin_actor(p_token, 'events'); v_n int := 0; e public.events; v_pay date; v_days int; v_apply boolean := coalesce((p_patch->>'apply_to_payslips')::boolean, false);
  v_name text; v_start date; v_end date; v_out int;
begin
  if v_actor is null then return jsonb_build_object('ok', false, 'error', 'session'); end if;
  -- 時薪、投保薪資、發薪日屬薪資設定，沒有 event_pay 權限就不改（其餘欄位照存）
  if not public.admin_has_perm(p_token, 'event_pay') then
    p_patch := p_patch - 'default_hourly_rate' - 'insured_salary' - 'pay_date' - 'pay_within_days' - 'apply_to_payslips' - 'pay_method'; v_apply := false;
  end if;
  select * into e from public.events where id = p_id for update;
  if e.id is null then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  -- 活動名稱與日期（可不帶，沒帶就維持原值）
  v_name := case when p_patch ? 'name' then btrim(coalesce(p_patch->>'name','')) else e.name end;
  if v_name = '' or length(v_name) > 100 then return jsonb_build_object('ok', false, 'error', 'bad_name'); end if;
  begin
    v_start := case when p_patch ? 'start_date' then nullif(p_patch->>'start_date','')::date else e.start_date end;
    v_end := case when p_patch ? 'end_date' then nullif(p_patch->>'end_date','')::date else e.end_date end;
  exception when others then return jsonb_build_object('ok', false, 'error', 'bad_date'); end;
  if v_start is null or (v_end is not null and v_end < v_start) then return jsonb_build_object('ok', false, 'error', 'bad_date'); end if;
  -- 已開的班次或出勤不能落在新的日期範圍外
  select count(*) into v_out from (
    select work_date from public.shifts where event_id = p_id union all select work_date from public.attendance where event_id = p_id
    union all select work_date from public.event_posts where event_id = p_id) x
  where x.work_date < v_start or x.work_date > coalesce(v_end, v_start);
  if v_out > 0 then return jsonb_build_object('ok', false, 'error', 'outside_dates', 'count', v_out); end if;
  begin
    v_pay := case when p_patch ? 'pay_date' then nullif(p_patch->>'pay_date','')::date else e.pay_date end;
    v_days := case when p_patch ? 'pay_within_days' then nullif(p_patch->>'pay_within_days','')::int else e.pay_within_days end;
  exception when others then return jsonb_build_object('ok', false, 'error', 'bad_pay'); end;
  if v_pay is not null and v_pay < coalesce(v_end, v_start) and (p_patch ? 'pay_date' or p_patch ? 'end_date' or p_patch ? 'start_date') then return jsonb_build_object('ok', false, 'error', 'pay_before_end'); end if;
  if v_days is not null and (v_days < 0 or v_days > 90) then return jsonb_build_object('ok', false, 'error', 'bad_pay'); end if;
  -- 兩種方式互斥：指定日期優先
  if p_patch ? 'pay_date' and v_pay is not null then v_days := null; end if;
  if p_patch ? 'pay_method' and p_patch->>'pay_method' not in ('transfer', 'cash') then return jsonb_build_object('ok', false, 'error', 'bad_pay_method'); end if;
  begin
    update public.events set
      name = v_name, start_date = v_start, end_date = v_end,
      pay_date = v_pay, pay_within_days = v_days,
      default_break_minutes = case when p_patch ? 'default_break_minutes' then coalesce(nullif(p_patch->>'default_break_minutes','')::int, 0) else default_break_minutes end,
      default_hourly_rate = case when p_patch ? 'default_hourly_rate' then nullif(p_patch->>'default_hourly_rate','')::numeric else default_hourly_rate end,
      insured_salary = case when p_patch ? 'insured_salary' then coalesce(nullif(p_patch->>'insured_salary','')::numeric, 11100) else insured_salary end,
      pay_method = case when p_patch ? 'pay_method' then p_patch->>'pay_method' else pay_method end,
      late_grace_minutes = case when p_patch ? 'late_grace_minutes' then nullif(btrim(coalesce(p_patch->>'late_grace_minutes','')),'')::int else late_grace_minutes end,
      early_grace_minutes = case when p_patch ? 'early_grace_minutes' then coalesce(nullif(btrim(coalesce(p_patch->>'early_grace_minutes','')),'')::int, 0) else early_grace_minutes end,
      ot_grace_minutes = case when p_patch ? 'ot_grace_minutes' then coalesce(nullif(btrim(coalesce(p_patch->>'ot_grace_minutes','')),'')::int, 0) else ot_grace_minutes end
    where id = p_id;
  exception when others then return jsonb_build_object('ok', false, 'error', 'bad_value'); end;
  if v_apply and (p_patch ? 'pay_date' or p_patch ? 'pay_within_days') then
    update public.payslips set pay_date = coalesce(v_pay, case when v_days is not null then coalesce(v_end, v_start) + v_days end)
    where event_id = p_id and status <> 'void';
    get diagnostics v_n = row_count;
  end if;
  insert into public.audit_log(actor, action, table_name, row_id, detail) values (v_actor, 'event_updated', 'events', p_id, p_patch);
  return jsonb_build_object('ok', true, 'payslips_updated', v_n, 'pay_date', case when public.admin_has_perm(p_token, 'event_pay') then coalesce(v_pay, case when v_days is not null then coalesce(v_end, v_start) + v_days end) end);
end $function$
;

CREATE OR REPLACE FUNCTION public.payroll_contract_text_for_v4(p_event uuid, p_person uuid, p_shifts uuid[])
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a public.applications; e public.events; em public.employers; p public.people; lines text; roles text; rates numeric[]; one_rate boolean;
begin
  select * into e from public.events where id = p_event;
  select * into em from public.employers where id = e.employer_id;
  select * into p from public.people where id = p_person;
  select array_agg(distinct coalesce(s.rate, e.default_hourly_rate)), string_agg(distinct coalesce(s.role, '活動人員'), '、')
  into rates, roles
  from public.shifts s where s.id = any(p_shifts) and s.event_id = p_event;
  if roles is null then return null; end if;
  -- 全部班次同一個時薪就寫在第四條；不同時薪時逐行列出
  one_rate := cardinality(rates) = 1 and rates[1] is not null;
  select string_agg(format('　%s（%s）%s–%s%s%s', to_char(s.work_date, 'YYYY/MM/DD'),
      (array['日','一','二','三','四','五','六'])[extract(dow from s.work_date)::int + 1], to_char(s.start_time, 'HH24:MI'), to_char(s.end_time, 'HH24:MI'),
      case when s.end_time <= s.start_time then '（翌日）' else '' end,
      case when one_rate then '' else '　時薪 ' || coalesce(trim(to_char(coalesce(s.rate, e.default_hourly_rate), 'FM999999990.##')), '（未定）') || ' 元' end),
      E'\n' order by s.work_date, s.start_time)
  into lines
  from public.shifts s where s.id = any(p_shifts) and s.event_id = p_event;
  return '短期性僱用勞動契約' || E'\n\n'
    || '僱用人：' || coalesce(em.legal_name, em.name) || '（下稱甲方）' || E'\n'
    || coalesce('統一編號：' || nullif(btrim(em.tax_id), '') || E'\n', '')
    || '受僱人：' || p.name || '（下稱乙方）' || E'\n'
    || '身分證字號：' || public.payroll_mask_id(p.national_id) || E'\n\n'
    || '一、工作地點：' || coalesce(nullif(btrim(e.location), ''), '依甲方通知之地點') || E'\n'
    || '二、工作內容：乙方擔任「' || e.name || '」' || roles || '，從事活動現場相關工作，並遵守現場負責人之合理指揮。' || E'\n'
    || '三、工作日期與時間：' || E'\n' || lines || E'\n'
    || '　每日連續工作逾 4 小時，於現場安排休息 ' || greatest(e.default_break_minutes, 30) || ' 分鐘，休息時間不計入工時。' || E'\n'
    || '四、工資：' || case when one_rate then '時薪 ' || trim(to_char(rates[1], 'FM999999990.##')) || ' 元，' else '依上列時薪，' end
    || '甲方按乙方實際簽到退紀錄（記錄至分鐘）計算給付。延長工時、休息日及國定假日出勤，依勞動基準法第 24 條、第 39 條規定加給。工資不低於最低工資。' || E'\n'
    || '五、發薪：甲方' || case when e.pay_date is not null then '於 ' || to_char(e.pay_date, 'YYYY/MM/DD') when e.pay_within_days is not null then '於活動結束後 ' || e.pay_within_days || ' 日內' else '於活動結束後依甲方通知之日期' end
    || case when e.pay_method = 'cash' then '以現金當面發給乙方並由乙方簽收' else '將工資匯入乙方本人帳戶' end
    || '，並於系統提供工資各項目計算方式明細，乙方可隨時查閱及列印。'
    || case when e.pay_method = 'cash' then '' else '乙方帳戶如非系統「我的資料」頁所列免收手續費之銀行，每次跨行匯款手續費新臺幣 ' || public.transfer_fee_amount() || ' 元由乙方負擔，自當次工資中扣除。' end || E'\n'
    || '六、保險與退休金：甲方依法為勞工投保勞工保險、就業保險及職業災害保險，乙方應自付之保費自工資中扣除；甲方並依勞工退休金條例提繳退休金。' || E'\n'
    || '七、出勤紀錄：乙方應於現場以 QR 碼簽到、簽退。出勤紀錄依法保存五年，乙方得隨時申請副本。' || E'\n'
    || '八、請假與異動：乙方如無法出勤，應儘速於排定日前通知甲方。甲方如需取消或變更排班，應事先通知乙方。' || E'\n'
    || '九、契約期間：本契約為短期性職務代理人契約，自本契約效力僅於第三項所約定之期間，期滿自動終止。' || E'\n'
    || '十、本契約未約定事項，依勞動基準法及相關法令辦理。';
end $function$
;

CREATE OR REPLACE FUNCTION public.payroll_contract_text_v4(p_app uuid)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select public.payroll_contract_text_for_v4(a.event_id, a.person_id, array(select x.shift_id from public.application_shifts x where x.application_id = a.id and x.status = 'accepted'))
  from public.applications a where a.id = p_app
$function$
;

CREATE OR REPLACE FUNCTION public.contract_v4_match(p_new text, p_hash text)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
declare b int; c text;
begin
  if p_new is null or p_hash is null or position(E'\n四、工資：' in p_new) = 0 then return null; end if;
  for b in 30..240 loop
    c := replace(p_new, E'\n四、工資：', E'\n　每日連續工作逾 4 小時，於現場安排休息 ' || b || E' 分鐘，休息時間不計入工時。\n四、工資：');
    if md5(c) = p_hash then return c; end if;
  end loop;
  return null;
end $function$
;

CREATE OR REPLACE FUNCTION public.payroll_contract_text_for(p_event uuid, p_person uuid, p_shifts uuid[])
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a public.applications; e public.events; em public.employers; p public.people; lines text; roles text; rates numeric[]; one_rate boolean;
begin
  select * into e from public.events where id = p_event;
  select * into em from public.employers where id = e.employer_id;
  select * into p from public.people where id = p_person;
  select array_agg(distinct coalesce(s.rate, e.default_hourly_rate)), string_agg(distinct coalesce(s.role, '活動人員'), '、')
  into rates, roles
  from public.shifts s where s.id = any(p_shifts) and s.event_id = p_event;
  if roles is null then return null; end if;
  -- 2026-12-14 起第三條不再寫休息時間（Sean 要求刪除）；上一版模板保留為 payroll_contract_text_for_v4，已確認的契約仍有效
  -- 全部班次同一個時薪就寫在第四條；不同時薪時逐行列出
  one_rate := cardinality(rates) = 1 and rates[1] is not null;
  select string_agg(format('　%s（%s）%s–%s%s%s', to_char(s.work_date, 'YYYY/MM/DD'),
      (array['日','一','二','三','四','五','六'])[extract(dow from s.work_date)::int + 1], to_char(s.start_time, 'HH24:MI'), to_char(s.end_time, 'HH24:MI'),
      case when s.end_time <= s.start_time then '（翌日）' else '' end,
      case when one_rate then '' else '　時薪 ' || coalesce(trim(to_char(coalesce(s.rate, e.default_hourly_rate), 'FM999999990.##')), '（未定）') || ' 元' end),
      E'\n' order by s.work_date, s.start_time)
  into lines
  from public.shifts s where s.id = any(p_shifts) and s.event_id = p_event;
  return '短期性僱用勞動契約' || E'\n\n'
    || '僱用人：' || coalesce(em.legal_name, em.name) || '（下稱甲方）' || E'\n'
    || coalesce('統一編號：' || nullif(btrim(em.tax_id), '') || E'\n', '')
    || '受僱人：' || p.name || '（下稱乙方）' || E'\n'
    || '身分證字號：' || public.payroll_mask_id(p.national_id) || E'\n\n'
    || '一、工作地點：' || coalesce(nullif(btrim(e.location), ''), '依甲方通知之地點') || E'\n'
    || '二、工作內容：乙方擔任「' || e.name || '」' || roles || '，從事活動現場相關工作，並遵守現場負責人之合理指揮。' || E'\n'
    || '三、工作日期與時間：' || E'\n' || lines || E'\n'
    || '四、工資：' || case when one_rate then '時薪 ' || trim(to_char(rates[1], 'FM999999990.##')) || ' 元，' else '依上列時薪，' end
    || '甲方按乙方實際簽到退紀錄（記錄至分鐘）計算給付。延長工時、休息日及國定假日出勤，依勞動基準法第 24 條、第 39 條規定加給。工資不低於最低工資。' || E'\n'
    || '五、發薪：甲方' || case when e.pay_date is not null then '於 ' || to_char(e.pay_date, 'YYYY/MM/DD') when e.pay_within_days is not null then '於活動結束後 ' || e.pay_within_days || ' 日內' else '於活動結束後依甲方通知之日期' end
    || case when e.pay_method = 'cash' then '以現金當面發給乙方並由乙方簽收' else '將工資匯入乙方本人帳戶' end
    || '，並於系統提供工資各項目計算方式明細，乙方可隨時查閱及列印。'
    || case when e.pay_method = 'cash' then '' else '乙方帳戶如非系統「我的資料」頁所列免收手續費之銀行，每次跨行匯款手續費新臺幣 ' || public.transfer_fee_amount() || ' 元由乙方負擔，自當次工資中扣除。' end || E'\n'
    || '六、保險與退休金：甲方依法為勞工投保勞工保險、就業保險及職業災害保險，乙方應自付之保費自工資中扣除；甲方並依勞工退休金條例提繳退休金。' || E'\n'
    || '七、出勤紀錄：乙方應於現場以 QR 碼簽到、簽退。出勤紀錄依法保存五年，乙方得隨時申請副本。' || E'\n'
    || '八、請假與異動：乙方如無法出勤，應儘速於排定日前通知甲方。甲方如需取消或變更排班，應事先通知乙方。' || E'\n'
    || '九、契約期間：本契約為短期性職務代理人契約，自本契約效力僅於第三項所約定之期間，期滿自動終止。' || E'\n'
    || '十、本契約未約定事項，依勞動基準法及相關法令辦理。';
end $function$
;

CREATE OR REPLACE FUNCTION public.payroll_contract_text(p_app uuid)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select public.payroll_contract_text_for(a.event_id, a.person_id, array(select x.shift_id from public.application_shifts x where x.application_id = a.id and x.status = 'accepted'))
  from public.applications a where a.id = p_app
$function$
;

CREATE OR REPLACE FUNCTION public.contract_recheck_app(p_app uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare a public.applications; v_hash text; v_text text; v_full text;
begin
  select * into a from public.applications where id = p_app for update;
  if a.id is null then return; end if;
  if a.contract_accepted_at is not null then
    select text_hash into v_hash from public.contract_history where application_id = p_app and superseded_at is null order by id desc limit 1;
    -- 已確認的內容與新版或舊版模板任一相符就仍有效（換模板本身不讓已確認的契約失效）
    if v_hash is null or (v_hash is distinct from md5(coalesce(public.payroll_contract_text(p_app), ''))
                          and v_hash is distinct from md5(coalesce(public.payroll_contract_text_v2(p_app), ''))
                          and v_hash is distinct from md5(coalesce(public.payroll_contract_text_v4(p_app), ''))
                          and public.contract_v4_match(public.payroll_contract_text(p_app), v_hash) is null
                          and v_hash is distinct from md5(coalesce(public.payroll_contract_text_v3(p_app), ''))
                          and v_hash is distinct from md5(coalesce(public.payroll_contract_text_v1(p_app), ''))) then
      update public.applications set contract_accepted_at = null, contract_text = null, updated_at = now() where id = p_app;
      a.contract_accepted_at := null;
    end if;
  end if;
  -- 報名時已同意的契約：錄取的班次與內容和報名時一字不差就直接生效；不同（只錄取部分、名單制排班、活動資料改過）就要本人重新確認
  if a.contract_accepted_at is null and a.apply_contract_hash is not null then
    v_text := public.payroll_contract_text(p_app);
    -- 報名時同意的是上一版模板（還有休息時間那一句，分鐘數是當時的設定）也算數，存當時同意的內容
    if v_text is not null and md5(v_text) is distinct from a.apply_contract_hash then
      v_text := public.contract_v4_match(v_text, a.apply_contract_hash);
    end if;
    if v_text is not null and md5(v_text) = a.apply_contract_hash then
      update public.contract_history set superseded_at = now() where application_id = p_app and superseded_at is null;
      v_full := v_text || E'\n\n' || '乙方於 ' || to_char(a.apply_contract_at at time zone 'Asia/Taipei', 'YYYY/MM/DD HH24:MI') || ' 報名時以本人帳號登入系統線上確認同意。';
      update public.applications set contract_text = v_full, contract_accepted_at = a.apply_contract_at, updated_at = now() where id = p_app;
      insert into public.contract_history(application_id, text, text_hash, accepted_at) values (p_app, v_full, md5(v_text), a.apply_contract_at);
      insert into public.audit_log(actor, action, table_name, row_id, detail) values (a.person_id::text, 'contract_accepted', 'applications', p_app, jsonb_build_object('at_apply', true));
    end if;
  end if;
end $function$
;

revoke all on function public.event_ot_grace(uuid) from public, anon, authenticated;
revoke all on function public.payroll_contract_text_for_v4(uuid, uuid, uuid[]) from public, anon, authenticated;
revoke all on function public.payroll_contract_text_v4(uuid) from public, anon, authenticated;
revoke all on function public.contract_v4_match(text, text) from public, anon, authenticated;
