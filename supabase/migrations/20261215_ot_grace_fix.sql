-- 加班門檻後續修正（2026-12-15，排班通同步時審查發現）
-- 1. 已核准的超時被後台改短到門檻內：仍超過表定下班就保留核准，照實際算（原本會清掉核准、工資變少）
-- 2. 改休息分鐘不再觸發契約重查（舊版模板寫的是當時的休息分鐘，重查會讓已確認的契約失效，後台已不提醒）
-- 3. 簽到不到 30 分鐘、已過表定下班（門檻內、未核准）簽退的提示：寫結算到表定下班，不是「現在」
-- 回滾：20261215_ot_grace_fix_rollback.sql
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
    -- 已核准的超時改短到加班門檻內：仍超過表定下班就保留核准，照實際算（門檻不能讓已核准的工資變少；改得比門檻長時走上面那條，與原本一樣保留核准）
    elsif v_out is not null and a.sched_out is not null and a.ot_approved_at is not null and a.out_notice = 'overtime'
        and v_out > a.sched_out then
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
        'text', format('你在 %s 才簽到（%s 分鐘前）。如果剛才只是又掃了一次 QR 碼，請按「先不要」；確定簽退的話，今天的工時會結算到%s。',
          to_char(v_open.clock_in at time zone 'Asia/Taipei', 'HH24:MI'), v_n,
          -- 已過表定下班（加班門檻內）：未核准的只算到表定下班
          case when v_open.sched_out is not null and v_now > v_open.sched_out and v_open.ot_approved_at is null then '表定下班時間 ' || to_char(v_open.sched_out at time zone 'Asia/Taipei', 'HH24:MI') else '現在' end))) || public.checkin_state(v_pid, e.id);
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

CREATE OR REPLACE FUNCTION public.trg_event_terms_changed()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r record;
begin
  if coalesce(new.end_date, new.start_date) < (now() at time zone 'Asia/Taipei')::date then return new; end if;
  -- 休息分鐘不寫進契約（2026-12-14 起），改休息不重查：舊版模板寫的是確認當時的休息分鐘，重查會讓已確認的契約失效
  if (new.name, new.location, new.default_hourly_rate, new.pay_date, new.pay_within_days, new.employer_id, new.pay_method)
     is distinct from (old.name, old.location, old.default_hourly_rate, old.pay_date, old.pay_within_days, old.employer_id, old.pay_method) then
    if new.pay_method is distinct from old.pay_method then
      update public.applications set contract_accepted_at = null, contract_text = null, updated_at = now() where event_id = new.id and contract_accepted_at is not null;
    end if;
    for r in select id from public.applications where event_id = new.id and contract_accepted_at is not null order by id loop
      perform public.contract_recheck_app(r.id);
    end loop;
  end if;
  return new;
end $function$
;

