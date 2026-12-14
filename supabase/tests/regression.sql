-- 安全與商業邏輯回歸測試。整段在單一交易內執行，最後一定以例外結束，所有資料都會回滾。
-- 執行：把整份貼進 Supabase SQL Editor（或 execute_sql）。結果訊息以 PASS 或 FAIL 開頭。
-- 限制：單一交易無法測併發（雙連線競態），那部分靠鎖定順序的程式審查。
do $$
declare
  v_today date := (now() at time zone 'Asia/Taipei')::date;
  emp uuid; ev uuid; ev2 uuid; ev3 uuid; s1 uuid; s2 uuid; s3 uuid; s_other uuid;
  p1 uuid; p2 uuid; tok1 text := encode(extensions.gen_random_bytes(16), 'hex'); tok2 text := encode(extensions.gen_random_bytes(16), 'hex');
  atok text := encode(extensions.gen_random_bytes(16), 'hex'); ev4 uuid; ev5 uuid; att uuid; a1 uuid; a2 uuid; r jsonb; r2 jsonb; c jsonb; v_code text; v_slip uuid; i int; n int; txt text; nid uuid;
  p3 uuid; tok3 text := encode(extensions.gen_random_bytes(16), 'hex'); sl uuid; base jsonb;
  fails text := '';
begin
  -- 測試用：報名時一併同意保密條款與當下的勞動契約（第 40 組另外測不同意的情況）；沒有匯款帳戶的測試人員先補一組（轉帳活動報名需要，第 54 組另外測）
  create function pg_temp.tapply(t text, j text, d jsonb) returns jsonb language sql as $f$
    update public.people set bank_code = '822', bank_account = '123456789012' where id = public.payroll_session_person(t) and bank_account is null;
    select public.payroll_apply(t, j, d || jsonb_build_object('nda', true, 'contract_hash', public.payroll_contract_preview(t, j, d)->>'hash')) $f$;
  -- 測試以預設報名方式（自選、不須綁 LINE）進行，不受正式設定影響（整段會回滾）
  update public.app_settings set value = 'pick' where key = 'recruit_mode';
  update public.app_settings set value = 'false' where key = 'recruit_require_line';
  -- 隔離既有佇列，避免影響通知測試
  update public.notifications set send_after = now() + interval '1 year' where status = 'pending';
  select id into emp from public.employers order by created_at limit 1;
  insert into public.people(national_id, name, birth_date, password_hash, profile_source) values ('Z999990001', '測試甲', '2000-01-01', extensions.crypt('0890101', extensions.gen_salt('bf', 4)), 'test') returning id into p1;
  insert into public.people(national_id, name, birth_date, password_hash, profile_source) values ('Z999990002', '測試乙', '2000-01-01', extensions.crypt('0890101', extensions.gen_salt('bf', 4)), 'test') returning id into p2;
  insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(tok1, 'sha256'), 'hex'), p1, now() + interval '1 hour'), (encode(extensions.digest(tok2, 'sha256'), 'hex'), p2, now() + interval '1 hour');
  insert into public.admins(username, password_hash, role_id) values ('regression-admin', 'x', (select id from public.admin_roles where is_full order by created_at limit 1));
  insert into public.admin_sessions(token_hash, admin_id, expires_at) select encode(extensions.digest(atok, 'sha256'), 'hex'), id, now() + interval '1 hour' from public.admins where username = 'regression-admin';

  -- 1. 登入失敗不洩漏帳號是否存在
  r := public.payroll_login('Z999990001', 'wrong'); r2 := public.payroll_login('Z999990099', 'wrong');
  if r <> r2 then fails := fails || ' [1 login responses differ]'; end if;
  -- 已鎖定的帳號也回同樣的失敗（不透露帳號存在或被鎖），鎖定中輸入正確也不能登入
  update public.people set locked_until = now() + interval '5 minutes' where id = p1;
  if public.payroll_login('Z999990001', 'wrong') <> r2 or public.payroll_login('Z999990001', '0890101') <> r2 then fails := fails || ' [1b locked response differs]'; end if;
  update public.people set locked_until = null, failed_logins = 0 where id = p1;

  -- 2. LINE 綁定碼：一次性、錯 5 次暫停
  update public.app_settings set value = '@regress' where key = 'line_basic_id';
  v_code := public.payroll_line_code(tok1)->>'code';
  if (public.line_bind(v_code, 'Uregress1')->>'ok')::boolean is not true then fails := fails || ' [2a bind failed]'; end if;
  if (public.line_bind(v_code, 'Uregress2')->>'ok')::boolean then fails := fails || ' [2b code reusable]'; end if;
  for i in 1..5 loop perform public.line_bind('000000', 'Uattacker'); end loop;
  v_code := public.payroll_line_code(tok2)->>'code';
  if public.line_bind(v_code, 'Uattacker')->>'error' is distinct from 'too_many' then fails := fails || ' [2c no rate limit]'; end if;
  perform public.payroll_line_unlink(tok2);
  if exists (select 1 from public.line_link_codes where person_id = p2) then fails := fails || ' [2d unlink kept code]'; end if;

  -- 3. 設定碼只能用一次
  insert into public.admin_setup_codes(code_hash, expires_at) values (encode(extensions.digest('regress-code', 'sha256'), 'hex'), now() + interval '1 hour');
  if (public.admin_setup('regress-code', 'regress-a', '0123456789ab')->>'ok')::boolean is not true then fails := fails || ' [3a setup failed]'; end if;
  if (public.admin_setup('regress-code', 'regress-b', '0123456789ab')->>'ok')::boolean then fails := fails || ' [3b setup code reusable]'; end if;

  -- 4. cron token 不接受空字串
  if public.line_cron_ok('') then fails := fails || ' [4 empty cron token accepted]'; end if;

  -- 準備活動與班次：今天 PT（無班次時薪，用活動預設 200）、今天 PG 250、明天 PG 250
  insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate, location, pay_date) values (emp, '回歸測試', v_today, v_today + 1, 200, '甲地', v_today + 20) returning id into ev;
  insert into public.events(employer_id, name, start_date, end_date) values (emp, '回歸測試二', v_today, v_today) returning id into ev2;
  insert into public.events(employer_id, name, start_date, end_date) values (emp, '回歸測試三', v_today - 3, v_today - 1) returning id into ev3;
  insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount, rate) values (ev, v_today, '10:00', '18:30', 'PT', 1, null) returning id into s1;
  insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount, rate) values (ev, v_today, '12:00', '20:00', 'PG', 1, 250) returning id into s2;
  insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount, rate) values (ev, v_today + 1, '10:00', '18:30', 'PG', 1, 250) returning id into s3;
  update public.events set signup_code = 'regress-join-1' where id = ev;
  update public.events set signup_code = 'regress-join-2', recruiting = true where id = ev2;

  -- 15. 沒上傳身分證正反面與存摺不能報名；補齊後可以
  r := pg_temp.tapply(tok1, 'regress-join-1', jsonb_build_object('shift_ids', jsonb_build_array(s1)));
  if r->>'error' is distinct from 'missing_docs' or jsonb_array_length(r->'missing') <> 3 then fails := fails || ' [15a apply without documents: ' || r::text || ']'; end if;
  insert into public.people_documents(person_id, kind, path) values (p1, 'id_front', p1 || '/id_front-x.jpg'), (p1, 'id_back', p1 || '/id_back-x.jpg');
  r := pg_temp.tapply(tok1, 'regress-join-1', jsonb_build_object('shift_ids', jsonb_build_array(s1)));
  if r->>'error' is distinct from 'missing_docs' or r->'missing' <> '["bankbook"]'::jsonb then fails := fails || ' [15b partial documents: ' || r::text || ']'; end if;
  insert into public.people_documents(person_id, kind, path) values (p1, 'bankbook', p1 || '/bankbook-x.jpg'),
    (p2, 'id_front', p2 || '/id_front-x.jpg'), (p2, 'id_back', p2 || '/id_back-x.jpg'), (p2, 'bankbook', p2 || '/bankbook-x.jpg');

  -- 5. 報名不能夾帶別場活動的班次（即使該場沒有班次）
  insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (ev, v_today, '21:00', '22:00', 1) returning id into s_other;
  if pg_temp.tapply(tok1, 'regress-join-2', jsonb_build_object('shift_ids', jsonb_build_array(s_other)))->>'error' is distinct from 'bad_shift' then fails := fails || ' [5 cross-event shift accepted]'; end if;

  perform pg_temp.tapply(tok1, 'regress-join-1', jsonb_build_object('shift_ids', jsonb_build_array(s1, s2, s3)));
  perform pg_temp.tapply(tok2, 'regress-join-1', jsonb_build_object('shift_ids', jsonb_build_array(s1)));
  select id into a1 from public.applications where event_id = ev and person_id = p1;
  select id into a2 from public.applications where event_id = ev and person_id = p2;
  if a1 is null or a2 is null then fails := fails || ' [15c apply with documents failed]'; end if;

  -- 6. 未錄取的人不能簽到；活動結束隔天不能簽到
  insert into public.checkin_tickets(ticket_hash, event_id, expires_at) values (encode(extensions.digest('regress-ticket', 'sha256'), 'hex'), ev, now() + interval '10 minutes');
  if public.payroll_clock(tok2, 'regress-ticket', 'in')->>'error' is distinct from 'not_scheduled' then fails := fails || ' [6a unscheduled check-in allowed]'; end if;
  if public.payroll_clock(tok2, 'regress-ticket', 'status')->>'block' is distinct from 'not_scheduled' then fails := fails || ' [6b status does not warn]'; end if;
  insert into public.checkin_tickets(ticket_hash, event_id, expires_at) values (encode(extensions.digest('regress-ticket-3', 'sha256'), 'hex'), ev3, now() + interval '10 minutes');
  if public.payroll_clock(tok1, 'regress-ticket-3', 'in')->>'error' is distinct from 'not_event_day' then fails := fails || ' [6c check-in after event end allowed]'; end if;

  -- 7. 名額與時段重疊
  perform public.admin_decide(atok, jsonb_build_array(jsonb_build_object('app', a1, 'shift', s1)), 'accepted');
  r := public.admin_decide(atok, jsonb_build_array(jsonb_build_object('app', a2, 'shift', s1)), 'accepted');
  if jsonb_array_length(r->'full') <> 1 then fails := fails || ' [7a capacity not enforced]'; end if;
  r := public.admin_decide(atok, jsonb_build_array(jsonb_build_object('app', a1, 'shift', s2)), 'accepted');
  if jsonb_array_length(r->'clash') <> 1 then fails := fails || ' [7b overlap not blocked]'; end if;
  perform public.admin_decide(atok, jsonb_build_array(jsonb_build_object('app', a1, 'shift', s3)), 'accepted');
  if (select rate from public.event_staff where event_id = ev and person_id = p1) is not null then fails := fails || ' [7c shift rate copied to staff]'; end if;

  -- 8. 修改已錄取班次的時間不可造成重疊
  r := public.admin_save_shifts(atok, ev, s3, jsonb_build_object('work_date', v_today, 'start', '11:00', 'end', '15:00', 'headcount', 1, 'rate', 250));
  if r->>'error' is distinct from 'overlap' then fails := fails || ' [8 edit overlap allowed]'; end if;

  -- 9. 契約：版本比對、重送冪等、只有內容改變才失效、歷史保留
  c := public.payroll_contract(tok1, a1);
  if public.payroll_accept_contract(tok1, a1, 'stale')->>'error' is distinct from 'changed' then fails := fails || ' [9a stale contract accepted]'; end if;
  if (public.payroll_accept_contract(tok1, a1, c->>'hash')->>'ok')::boolean is not true then fails := fails || ' [9b accept failed]'; end if;
  if (public.payroll_accept_contract(tok1, a1, c->>'hash')->>'already')::boolean is not true then fails := fails || ' [9c resend not idempotent]'; end if;
  perform public.admin_save_shifts(atok, ev, s3, jsonb_build_object('work_date', v_today + 1, 'start', '10:00', 'end', '18:30', 'role', 'PG', 'headcount', 2, 'rate', 250, 'note', '新備註'));
  if (select contract_accepted_at from public.applications where id = a1) is null then fails := fails || ' [9d note/headcount edit voided contract]'; end if;
  update public.events set pay_within_days = 15 where id = ev;
  if (select contract_accepted_at from public.applications where id = a1) is null then fails := fails || ' [9e irrelevant field voided contract]'; end if;
  update public.events set location = '乙地' where id = ev;
  if (select contract_accepted_at from public.applications where id = a1) is not null then fails := fails || ' [9f location change kept contract]'; end if;
  if (select count(*) from public.contract_history where application_id = a1 and superseded_at is not null) <> 1 then fails := fails || ' [9g history not kept]'; end if;

  -- 10. 計薪：今天沒有班次時薪 → 活動預設 200；明天班次 250；人員設定 220 會蓋過活動預設但不蓋過班次
  --     休息 30 分不計入工時但照常給薪：另列 paid_break（200×0.5＋250×0.5＝225），不推高加班
  insert into public.attendance(person_id, event_id, work_date, clock_in, clock_out, break_minutes, source) values
    (p1, ev, v_today, (v_today + time '10:00') at time zone 'Asia/Taipei', (v_today + time '18:30') at time zone 'Asia/Taipei', 30, 'manual'),
    (p1, ev, v_today + 1, (v_today + 1 + time '10:00') at time zone 'Asia/Taipei', (v_today + 1 + time '18:30') at time zone 'Asia/Taipei', 30, 'manual');
  c := public.payroll_compute(ev, p1);
  if (c->>'gross')::numeric <> 3825 then fails := fails || ' [10a per-day rates gross=' || (c->>'gross') || ' expected 3825]'; end if;
  if (select sum((it->>'amount')::numeric) from jsonb_array_elements(c->'items') it where it->>'code' = 'paid_break') is distinct from 225
     or exists (select 1 from jsonb_array_elements(c->'items') it where it->>'code' like 'ot_%') then fails := fails || ' [10c paid break ' || (c->'items')::text || ']'; end if;
  update public.event_staff set rate = 220 where event_id = ev and person_id = p1;
  c := public.payroll_compute(ev, p1);
  if (c->>'gross')::numeric <> 3995 then fails := fails || ' [10b staff override gross=' || (c->>'gross') || ' expected 3995]'; end if;

  -- 11. 發布：薪資單本身、或本人在這場活動的「須處理」問題都要擋
  insert into public.payslips(person_id, event_id, gross, net, deductions, status, pay_date) values (p1, ev, 100, 100, 0, 'draft', v_today + 20) returning id into v_slip;
  insert into public.data_issues(event_id, payslip_id, person_id, severity, code, detail) values (ev, v_slip, p1, 'error', 'below_min_wage', 'x');
  r := public.admin_set_status(atok, array[v_slip], 'published');
  if (r->>'updated')::int <> 0 or (r->>'blocked_errors')::int <> 1 then fails := fails || ' [11a slip-level gate]'; end if;
  update public.data_issues set resolved = true where payslip_id = v_slip;
  insert into public.data_issues(event_id, person_id, severity, code, detail) values (ev, p1, 'error', 'minor', '未滿 18 歲');
  r := public.admin_set_status(atok, array[v_slip], 'published');
  if (r->>'updated')::int <> 0 then fails := fails || ' [11b person-level gate]'; end if;
  update public.data_issues set resolved = true where person_id = p1 and code = 'minor';

  -- 12. 通知：指定的薪資單通知只被領取一次、不含金額；只計實際發送；卡住超過 3 次轉失敗
  perform public.admin_set_status(atok, array[v_slip], 'published');
  select id into nid from public.notifications where kind = 'payslip' and ref_id = v_slip;
  if nid is null then fails := fails || ' [12a no payslip notification]'; end if;
  update public.notifications set send_after = now() where person_id = p1 and status = 'pending';
  r := public.notify_batch(50); r2 := public.notify_batch(50);
  if not exists (select 1 from jsonb_array_elements(r) x where (x->>'id')::uuid = nid) then fails := fails || ' [12b payslip notification not claimed]'; end if;
  if exists (select 1 from jsonb_array_elements(r2) x where (x->>'id')::uuid = nid) then fails := fails || ' [12c double claim]'; end if;
  select x->>'text' into txt from jsonb_array_elements(r) x where (x->>'id')::uuid = nid;
  if txt like '%實發%' or txt like '%NT$%' or txt like '%100%' then fails := fails || ' [12d amount in LINE message]'; end if;
  perform public.notify_mark(jsonb_build_array(jsonb_build_object('id', nid, 'claim', (select x->>'claim' from jsonb_array_elements(r) x where (x->>'id')::uuid = nid), 'status', 'release', 'error', 'deferred')));
  if (select status || ':' || attempts from public.notifications where id = nid) <> 'pending:0' then fails := fails || ' [12e release counted as attempt]'; end if;
  perform public.notify_mark(jsonb_build_array(jsonb_build_object('id', nid, 'claim', gen_random_uuid(), 'status', 'sent')));
  if (select status from public.notifications where id = nid) <> 'pending' then fails := fails || ' [12f stale claim overwrote]'; end if;
  update public.notifications set status = 'sending', claimed_at = now() - interval '1 hour', attempts = 3, send_after = now() where id = nid;
  perform public.notify_batch(50);
  if (select status from public.notifications where id = nid) <> 'failed' then fails := fails || ' [12g stuck notification not failed]'; end if;

  -- 13. 匯款清單：沒有帳號的人被擋下（報名輔助函式會替測試人員補帳戶，這裡先清掉再還原）
  update public.people set bank_account = null where id = p1;
  r := public.admin_payout(atok, ev);
  if (select x->>'hold' from jsonb_array_elements(r->'rows') x where x->>'national_id' = 'Z999990001') is distinct from 'bad_account' then fails := fails || ' [13 payout hold missing]'; end if;
  update public.people set bank_account = '123456789012' where id = p1;

  -- 14. 管理員密碼至少 8 個字（設定碼、新增、重設、自己改）
  insert into public.admin_setup_codes(code_hash, expires_at) values (encode(extensions.digest('regress-code-8', 'sha256'), 'hex'), now() + interval '1 hour');
  if public.admin_setup('regress-code-8', 'regress-c', '1234567')->>'error' is distinct from 'too_short' then fails := fails || ' [14a setup 7 accepted]'; end if;
  if (public.admin_setup('regress-code-8', 'regress-c', '12345678')->>'ok')::boolean is not true then fails := fails || ' [14b setup 8 rejected]'; end if;
  if public.admin_create_admin(atok, 'regress-d', '1234567')->>'error' is distinct from 'too_short' then fails := fails || ' [14c create 7 accepted]'; end if;
  if (public.admin_create_admin(atok, 'regress-d', '12345678')->>'ok')::boolean is not true then fails := fails || ' [14d create 8 rejected]'; end if;
  if public.admin_reset_admin(atok, 'regress-d', '1234567')->>'error' is distinct from 'too_short' then fails := fails || ' [14e reset 7 accepted]'; end if;
  if (public.admin_reset_admin(atok, 'regress-d', '87654321')->>'ok')::boolean is not true then fails := fails || ' [14f reset 8 rejected]'; end if;
  update public.admins set password_hash = extensions.crypt('oldpass99', extensions.gen_salt('bf', 4)) where username = 'regression-admin';
  if public.admin_change_password(atok, 'oldpass99', '1234567')->>'error' is distinct from 'too_short' then fails := fails || ' [14g change 7 accepted]'; end if;
  if (public.admin_change_password(atok, 'oldpass99', '12345678')->>'ok')::boolean is not true then fails := fails || ' [14h change 8 rejected]'; end if;

  -- 16. 發薪方式：指定日期或活動後 N 天內，兩者互斥；日期不能早於活動結束
  r := public.admin_create_event(atok, jsonb_build_object('name', '發薪測試', 'start_date', '2026-12-01', 'end_date', '2026-12-03', 'pay_date', '2026-12-02'));
  if r->>'error' is distinct from 'pay_before_end' then fails := fails || ' [16a pay date before end accepted]'; end if;
  r := public.admin_create_event(atok, jsonb_build_object('name', '發薪測試', 'start_date', '2026-12-01', 'end_date', '2026-12-03', 'pay_date', '2026-12-20', 'pay_within_days', '30'));
  ev2 := (r->>'id')::uuid;
  if (select pay_date from public.events where id = ev2) <> '2026-12-20' or (select pay_within_days from public.events where id = ev2) is not null then fails := fails || ' [16b date mode]'; end if;
  insert into public.payslips(person_id, event_id, gross, net, deductions, status) values (p2, ev2, 100, 100, 0, 'draft');
  r := public.admin_update_event(atok, ev2, jsonb_build_object('pay_date', '', 'pay_within_days', '15', 'apply_to_payslips', true));
  if (select pay_date from public.payslips where event_id = ev2) <> '2026-12-18' or (select pay_date from public.events where id = ev2) is not null then fails := fails || ' [16c days mode]'; end if;
  r := public.admin_update_event(atok, ev2, jsonb_build_object('default_hourly_rate', '210'));
  if (select pay_within_days from public.events where id = ev2) <> 15 then fails := fails || ' [16d other fields changed pay mode]'; end if;
  r := public.admin_update_event(atok, ev2, jsonb_build_object('pay_within_days', '120'));
  if r->>'error' is distinct from 'bad_pay' then fails := fails || ' [16e days out of range accepted]'; end if;

  -- 17. 班表行事曆：只回傳區間內的活動與班次，需要登入，區間上限 62 天
  insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (ev2, '2026-12-02', '09:00', '17:00', 3);
  r := public.admin_calendar(atok, '2026-11-29', '2027-01-02');
  if not exists (select 1 from jsonb_array_elements(r->'events') x where (x->>'id')::uuid = ev2) then fails := fails || ' [17a event missing]'; end if;
  if not exists (select 1 from jsonb_array_elements(r->'shifts') x where (x->>'event_id')::uuid = ev2 and x->>'work_date' = '2026-12-02' and x ? 'names') then fails := fails || ' [17b shift missing]'; end if;
  r := public.admin_calendar(atok, '2027-02-01', '2027-02-28');
  if exists (select 1 from jsonb_array_elements(r->'shifts') x where (x->>'event_id')::uuid = ev2) then fails := fails || ' [17c out of range shift]'; end if;
  if public.admin_calendar('bad-token', '2026-12-01', '2026-12-31')->>'error' is distinct from 'session' then fails := fails || ' [17d no session]'; end if;
  if public.admin_calendar(atok, '2026-01-01', '2026-12-31')->>'error' is distinct from 'bad_range' then fails := fails || ' [17e range too long]'; end if;

  -- 18. 加保名冊：只限管理員、依狀態與日期篩選、身分證字號檢查；匯出一定留紀錄
  r := public.admin_roster(atok, jsonb_build_object('event_id', ev, 'statuses', jsonb_build_array('accepted')));
  if (select count(*) from jsonb_array_elements(r->'rows') x where (x->>'person_id')::uuid = p1) <> 2 then fails := fails || ' [18a accepted days for p1: ' || coalesce(r->>'total', 'null') || ']'; end if;
  if exists (select 1 from jsonb_array_elements(r->'rows') x where (x->>'person_id')::uuid = p2) then fails := fails || ' [18b non-accepted included]'; end if;
  r := public.admin_roster(atok, jsonb_build_object('event_id', ev, 'statuses', jsonb_build_array('accepted'), 'from', v_today + 1, 'to', v_today + 1));
  if (r->>'total')::int <> 1 then fails := fails || ' [18c date filter]'; end if;
  if (select (x->>'id_valid')::boolean from jsonb_array_elements(r->'rows') x limit 1) is not false then fails := fails || ' [18d test ID should be invalid]'; end if;
  if public.admin_roster('bad-token', '{}')->>'error' is distinct from 'session' then fails := fails || ' [18e no session]'; end if;
  if public.admin_roster(atok, '{"from":"not-a-date"}')->>'error' is distinct from 'bad_filter' then fails := fails || ' [18f bad filter]'; end if;
  if public.admin_log_export('bad-token', 'insurance_roster', 1, '{}')->>'error' is distinct from 'session' then fails := fails || ' [18g export log without session]'; end if;
  -- 分兩句：同一個運算式看不到函式內剛寫入的紀錄
  if (public.admin_log_export(atok, 'insurance_roster', 3, '{}')->>'ok')::boolean is not true then fails := fails || ' [18h export log failed]'; end if;
  if not exists (select 1 from public.audit_log where actor = 'regression-admin' and action = 'export_insurance_roster') then fails := fails || ' [18i export not logged]'; end if;

  -- 19. 簽到退提示：提早到從表定時間起算、遲到照實際分鐘、超過表定下班要主管核准才計薪
  -- 班次日期跟著「開始時間」走，半夜 00:00–00:15 或 23:30 後跑也不會跨日誤判
  insert into public.events(employer_id, name, start_date, end_date) values (emp, '提示測試早', v_today - 1, v_today + 1) returning id into ev4;
  insert into public.events(employer_id, name, start_date, end_date) values (emp, '提示測試遲', v_today - 1, v_today + 1) returning id into ev5;
  insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values
    (ev4, ((now() at time zone 'Asia/Taipei') + interval '30 minutes')::date, ((now() at time zone 'Asia/Taipei') + interval '30 minutes')::time(0), ((now() at time zone 'Asia/Taipei') + interval '4 hours 30 minutes')::time(0), 2) returning id into s1;
  insert into public.applications(event_id, person_id, status) values (ev4, p1, 'active') returning id into a1;
  insert into public.application_shifts(application_id, shift_id, status) values (a1, s1, 'accepted');
  insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values
    (ev5, ((now() at time zone 'Asia/Taipei') - interval '15 minutes')::date, ((now() at time zone 'Asia/Taipei') - interval '15 minutes')::time(0), ((now() at time zone 'Asia/Taipei') + interval '3 hours')::time(0), 2) returning id into s2;
  insert into public.applications(event_id, person_id, status) values (ev5, p2, 'active') returning id into a2;
  insert into public.application_shifts(application_id, shift_id, status) values (a2, s2, 'accepted');
  insert into public.checkin_tickets(ticket_hash, event_id, expires_at) values
    (encode(extensions.digest('regress-ticket-4', 'sha256'), 'hex'), ev4, now() + interval '10 minutes'), (encode(extensions.digest('regress-ticket-5', 'sha256'), 'hex'), ev5, now() + interval '10 minutes');
  r := public.payroll_clock(tok1, 'regress-ticket-4', 'in');
  if r->>'error' is distinct from 'need_ack' or r->'notice'->>'kind' is distinct from 'early' then fails := fails || ' [19a early not asked: ' || r::text || ']'; end if;
  if exists (select 1 from public.attendance where event_id = ev4) then fails := fails || ' [19b clocked in without ack]'; end if;
  r := public.payroll_clock(tok1, 'regress-ticket-4', 'in', true);
  select id into att from public.attendance where event_id = ev4 and person_id = p1;
  if att is null or (select in_notice from public.attendance where id = att) is distinct from 'early' or (select in_ack_at from public.attendance where id = att) is null then fails := fails || ' [19c early ack not recorded]'; end if;
  r := public.payroll_clock(tok2, 'regress-ticket-5', 'in');
  if r->>'error' is distinct from 'need_ack' or r->'notice'->>'kind' is distinct from 'late' or (r->'notice'->>'minutes')::int not between 14 and 16 then fails := fails || ' [19d late notice: ' || r::text || ']'; end if;
  -- 計薪工時：提早 30 分不計、超時 25 分待核准不計；核准後才計
  update public.attendance set clock_in = sched_in - interval '30 minutes', clock_out = sched_out + interval '25 minutes', break_minutes = 0, out_notice = 'overtime' where id = att;
  if (select public.att_minutes(a) from public.attendance a where id = att) <> 240 then fails := fails || ' [19e capped minutes ' || (select public.att_minutes(a) from public.attendance a where id = att) || ']'; end if;
  perform public.admin_approve_attendance(atok, att, 'early', true);
  perform public.admin_approve_attendance(atok, att, 'overtime', true);
  if (select public.att_minutes(a) from public.attendance a where id = att) <> 295 then fails := fails || ' [19f approved minutes]'; end if;
  perform public.admin_approve_attendance(atok, att, 'overtime', false);
  if (select public.att_minutes(a) from public.attendance a where id = att) <> 270 then fails := fails || ' [19g revoke overtime]'; end if;
  if public.admin_approve_attendance('bad-token', att, 'early', true)->>'error' is distinct from 'session' then fails := fails || ' [19h approve without session]'; end if;
  -- 19i. 跨夜班凌晨才到：昨天開始、還沒下班的班次要找得到（算昨天的班、提示遲到），不能回「沒有排班」
  --      昨天 23:00 開始、今天 現在+1 小時 結束；22:00 以後改用 昨天 23:59 到今天 23:58；23:55 以後建不出這種班，略過
  if (now() at time zone 'Asia/Taipei')::time < '23:55' then
    declare e19 uuid; s19 uuid; ap19 uuid; p19 uuid; t19 text := encode(extensions.gen_random_bytes(16), 'hex');
    begin
      insert into public.people(national_id, name, profile_source) values ('Z999990019', '測試十九', 'test') returning id into p19;
      insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(t19, 'sha256'), 'hex'), p19, now() + interval '1 hour');
      insert into public.events(employer_id, name, start_date, end_date) values (emp, '跨夜測試', v_today - 1, v_today - 1) returning id into e19;
      insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values
        (e19, v_today - 1, case when (now() at time zone 'Asia/Taipei')::time < '21:55' then '23:00'::time else '23:59' end, case when (now() at time zone 'Asia/Taipei')::time < '21:55' then ((now() at time zone 'Asia/Taipei') + interval '1 hour')::time(0) else '23:58' end, 1) returning id into s19;
      insert into public.applications(event_id, person_id, status) values (e19, p19, 'active') returning id into ap19;
      insert into public.application_shifts(application_id, shift_id, status) values (ap19, s19, 'accepted');
      insert into public.checkin_tickets(ticket_hash, event_id, expires_at) values (encode(extensions.digest('regress-ticket-19', 'sha256'), 'hex'), e19, now() + interval '10 minutes');
      r := public.payroll_clock(t19, 'regress-ticket-19', 'in');
      if r->>'error' is distinct from 'need_ack' or r->'notice'->>'kind' is distinct from 'late' then fails := fails || ' [19i overnight after midnight: ' || r::text || ']'; end if;
      r := public.payroll_clock(t19, 'regress-ticket-19', 'in', true);
      if (select work_date from public.attendance where person_id = p19 and event_id = e19) is distinct from v_today - 1 then fails := fails || ' [19j overnight work_date]'; end if;
    end;
  end if;

  -- 19k–19s. 半夜前提早到隔天的班：22:05 以後才建得出來（隔天 00:01 開始），其他時間略過
  --          活動只有隔天：還沒到活動日也要能提早簽到；今天的班已簽退不擋；今天的班還沒結束、2 小時外、還沒簽退都不算隔天的班
  if (now() at time zone 'Asia/Taipei')::time between '22:05' and '23:57' then
    declare e2 uuid; sn uuid; st uuid; ap2 uuid; pn uuid; tn text := encode(extensions.gen_random_bytes(16), 'hex');
    begin
      insert into public.people(national_id, name, profile_source) values ('Z999990029', '測試半夜', 'test') returning id into pn;
      insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(tn, 'sha256'), 'hex'), pn, now() + interval '1 hour');
      insert into public.events(employer_id, name, start_date, end_date) values (emp, '半夜測試', v_today + 1, v_today + 1) returning id into e2;
      insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (e2, v_today + 1, '00:01', '04:00', 1) returning id into sn;
      insert into public.applications(event_id, person_id, status) values (e2, pn, 'active') returning id into ap2;
      insert into public.application_shifts(application_id, shift_id, status) values (ap2, sn, 'accepted');
      insert into public.checkin_tickets(ticket_hash, event_id, expires_at) values (encode(extensions.digest('regress-ticket-29', 'sha256'), 'hex'), e2, now() + interval '10 minutes');
      if public.payroll_clock(tn, 'regress-ticket-29', 'status')->>'block' is not null then fails := fails || ' [19k midnight status blocked]'; end if;
      if public.payroll_clock(tn, 'regress-ticket-29', 'out')->>'error' is distinct from 'not_event_day' then fails := fails || ' [19l out without in]'; end if;
      update public.shifts set start_time = '02:30' where id = sn;
      if public.payroll_clock(tn, 'regress-ticket-29', 'in', true)->>'error' is distinct from 'not_event_day' then fails := fails || ' [19m more than 2 hours]'; end if;
      update public.events set start_date = v_today where id = e2;
      if public.payroll_clock(tn, 'regress-ticket-29', 'in', true)->>'error' is distinct from 'not_scheduled' then fails := fails || ' [19m2 more than 2 hours, event today]'; end if;
      update public.events set start_date = v_today + 1 where id = e2;
      update public.shifts set start_time = '00:01' where id = sn;
      -- 活動隔天才開始：前一晚簽到後，過半夜前也能簽退（先問是不是重複掃碼）
      if (public.payroll_clock(tn, 'regress-ticket-29', 'in', true)->>'ok')::boolean is not true then fails := fails || ' [19u in before event day]'; end if;
      if public.payroll_clock(tn, 'regress-ticket-29', 'in', true)->>'error' is distinct from 'already_in' then fails := fails || ' [19w double in before event day]'; end if;
      r := public.payroll_clock(tn, 'regress-ticket-29', 'status');
      if r->>'state' is distinct from 'in' or r->>'block' is not null or r->>'sched_in' is distinct from '00:01' then fails := fails || ' [19x status before event day: ' || r::text || ']'; end if;
      r := public.payroll_clock(tn, 'regress-ticket-29', 'out');
      if r->'notice'->>'kind' is distinct from 'quick_out' then fails := fails || ' [19v out before event day: ' || r::text || ']'; end if;
      delete from public.attendance where person_id = pn;
      -- 今天的班：還沒結束時照今天的班
      update public.events set start_date = v_today where id = e2;
      insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (e2, v_today, '09:00', '23:59', 1) returning id into st;
      insert into public.application_shifts(application_id, shift_id, status) values (ap2, st, 'accepted');
      r := public.payroll_clock(tn, 'regress-ticket-29', 'in');
      if r->'notice'->>'kind' is distinct from 'late' then fails := fails || ' [19n today shift first: ' || r::text || ']'; end if;
      -- 今天的班已下班：還沒簽退先處理今天的，簽退後才輪到隔天
      update public.shifts set end_time = '22:00' where id = st;
      insert into public.attendance(person_id, event_id, work_date, clock_in, source) values (pn, e2, v_today, now() - interval '2 hours', 'qr');
      if public.payroll_clock(tn, 'regress-ticket-29', 'in', true)->>'error' is distinct from 'already_in' then fails := fails || ' [19o open row]'; end if;
      update public.attendance set clock_out = now() - interval '1 minute' where person_id = pn;
      r := public.payroll_clock(tn, 'regress-ticket-29', 'status');
      if r->>'state' is distinct from 'none' or r->>'block' is not null or r->>'sched_in' is distinct from '00:01' then fails := fails || ' [19p done today hides next: ' || r::text || ']'; end if;
      r := public.payroll_clock(tn, 'regress-ticket-29', 'in');
      if r->'notice'->>'kind' is distinct from 'early' then fails := fails || ' [19q midnight early: ' || r::text || ']'; end if;
      r := public.payroll_clock(tn, 'regress-ticket-29', 'in', true);
      if r->>'state' is distinct from 'in' or not exists (select 1 from public.attendance where person_id = pn and work_date = v_today + 1 and in_notice = 'early' and sched_in = ((v_today + 1) + '00:01'::time) at time zone 'Asia/Taipei') then fails := fails || ' [19r midnight clock in]'; end if;
      if public.payroll_clock(tn, 'regress-ticket-29', 'in', true)->>'error' is distinct from 'already_in' then fails := fails || ' [19s double in]'; end if;
      update public.attendance set clock_out = now() where person_id = pn and clock_out is null;
      -- 隔天那筆已簽退：拿掉今天的班和出勤，也不能再簽一次隔天的班
      delete from public.attendance where person_id = pn and work_date = v_today;
      update public.application_shifts set status = 'rejected' where application_id = ap2 and shift_id = st;
      if public.payroll_clock(tn, 'regress-ticket-29', 'in', true)->>'error' is distinct from 'already_done' then fails := fails || ' [19t in twice for tomorrow]'; end if;
    end;
  end if;

  -- 20. 工讀生密碼至少 7 個字（與民國生日 7 碼一致）；管理員仍至少 8 個字
  if public.payroll_change_password(tok2, '0890101', '123456')->>'error' is distinct from 'too_short' then fails := fails || ' [20a worker 6 accepted]'; end if;
  if public.payroll_change_password(tok2, 'wrong00', '0730407')->>'error' is distinct from 'invalid' then fails := fails || ' [20d wrong old password accepted]'; end if;
  if (public.payroll_change_password(tok2, '0890101', '0730407')->>'ok')::boolean is not true then fails := fails || ' [20b worker 7 rejected]'; end if;
  if (public.payroll_login('Z999990002', '0730407')->>'ok')::boolean is not true then fails := fails || ' [20c login with new 7]'; end if;
  -- 改密碼時猜舊密碼也算錯誤次數：錯 10 次鎖定，鎖定中輸入正確也拒絕
  for i in 1..10 loop perform public.payroll_change_password(tok2, 'wrong00', '7654321'); end loop;
  if public.payroll_change_password(tok2, '0730407', '7654321')->>'error' is distinct from 'locked' then fails := fails || ' [20e change-password guessing not locked]'; end if;

  -- 21. 登入容忍全形字、小寫與空白；全形密碼猜錯只算一次
  update public.people set failed_logins = 0, locked_until = null where id = p1;
  if (public.payroll_login('Ｚ９９９９９０００１', '0890101')->>'ok')::boolean is not true then fails := fails || ' [21a fullwidth id]'; end if;
  if (public.payroll_login(' z999990001 ', '０８９０１０１')->>'ok')::boolean is not true then fails := fails || ' [21b lowercase id + fullwidth password]'; end if;
  perform public.payroll_login('Z999990001', '０８９０１０２');
  if (select failed_logins from public.people where id = p1) <> 1 then fails := fails || ' [21c wrong fullwidth counted twice]'; end if;

  -- 22. 登入錯 9 次不鎖、錯 10 次鎖 15 分鐘
  update public.people set failed_logins = 0, locked_until = null where id = p1;
  for i in 1..9 loop perform public.payroll_login('Z999990001', 'wrong'); end loop;
  if (select locked_until from public.people where id = p1) is not null then fails := fails || ' [22a locked after 9]'; end if;
  perform public.payroll_login('Z999990001', 'wrong');
  if (select locked_until from public.people where id = p1) is null then fails := fails || ' [22b not locked after 10]'; end if;

  -- 23. 缺生日的人自行開通：核對姓名＋帳號末 5 碼或手機；不符、查無此人、已有密碼回應相同；開通後不能再改生日
  insert into public.people(national_id, name, bank_account, phone, profile_source) values ('Z999990003', '黃測試', '00012345678901', '912345678', 'test') returning id into p3;
  base := public.payroll_claim('Z999990099', '黃測試', '78901', '2001-02-03', true);
  if base->>'error' is distinct from 'mismatch' then fails := fails || ' [23a]'; end if;
  if public.payroll_claim('Z999990001', '測試甲', '78901', '2001-02-03', true) <> base then fails := fails || ' [23b has password differs]'; end if;
  if public.payroll_claim('Z999990003', '黃測試', '78900', '2001-02-03', true) <> base then fails := fails || ' [23c wrong proof differs]'; end if;
  if public.payroll_claim('Z999990003', '王測試', '78901', '2001-02-03', true) <> base then fails := fails || ' [23d wrong name differs]'; end if;
  r := public.payroll_claim('ｚ999990003', '黄 測試', '0912-345-678', '2001-02-03', true);
  if (r->>'ok')::boolean is not true then fails := fails || ' [23e claim ' || r::text || ']'; end if;
  if (public.payroll_login('Z999990003', '0900203')->>'ok')::boolean is not true then fails := fails || ' [23f login after claim]'; end if;
  if public.payroll_claim('Z999990003', '黃測試', '78901', '1999-01-01', true) <> base or (select birth_date from public.people where id = p3) <> '2001-02-03' then fails := fails || ' [23g reclaim]'; end if;
  update public.people set password_hash = null, failed_logins = 0 where id = p3;
  for i in 1..10 loop perform public.payroll_claim('Z999990003', '黃測試', '00000', '2001-02-03', true); end loop;
  if public.payroll_claim('Z999990003', '黃測試', '78901', '2001-02-03', true) <> base then fails := fails || ' [23h locked claim allowed]'; end if;

  -- 24. 缺證件或匯款資料時看不到薪資單；補齊後才看得到（舊表雲端連結的證件也算有）
  update public.people set locked_until = null, password_hash = 'x', bank_code = null, bank_account = null where id = p3;
  insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(tok3, 'sha256'), 'hex'), p3, now() + interval '1 hour');
  insert into public.payslips(person_id, event_id, gross, net, deductions, status) values (p3, ev, 100, 100, 0, 'published') returning id into sl;
  r := public.payroll_my_payslips(tok3);
  if r->'incomplete' = 'null'::jsonb or jsonb_array_length(r->'payslips') <> 0 or (r->'incomplete'->>'bank')::boolean is not true then fails := fails || ' [24a gate ' || r::text || ']'; end if;
  if public.payroll_payslip(tok3, sl)->>'error' is distinct from 'incomplete' then fails := fails || ' [24b slip gate]'; end if;
  update public.people set bank_code = '822', bank_account = '123456789012' where id = p3;
  insert into public.people_documents(person_id, kind, path, drive_file_id) values (p3, 'id_front', p3 || '/id_front-1.jpg', null), (p3, 'id_back', p3 || '/id_back-1.jpg', null), (p3, 'bankbook', null, 'DRIVEaaaaaaaaaaaaaaaaaaaaaa');
  r := public.payroll_my_payslips(tok3);
  if r->'incomplete' <> 'null'::jsonb or jsonb_array_length(r->'payslips') <> 1 then fails := fails || ' [24c complete ' || r::text || ']'; end if;
  if (public.payroll_payslip(tok3, sl)->>'ok')::boolean is not true then fails := fails || ' [24d slip]'; end if;

  -- 25. 活動人員資料下載：需要登入、活動要存在、一定留下含人員清單的紀錄
  if public.admin_event_people_export('bad-token', ev)->>'error' is distinct from 'session' then fails := fails || ' [25a no session]'; end if;
  if public.admin_event_people_export(atok, gen_random_uuid())->>'error' is distinct from 'not_found' then fails := fails || ' [25b unknown event]'; end if;
  r := public.admin_event_people_export(atok, ev);
  if not exists (select 1 from jsonb_array_elements(r->'rows') x where (x->>'person_id')::uuid = p1) then fails := fails || ' [25c accepted person missing]'; end if;
  if not exists (select 1 from public.audit_log where actor = 'regression-admin' and action = 'export_event_people' and row_id = ev and detail->'people' @> to_jsonb(array[p1::text])) then fails := fails || ' [25d export not audited]'; end if;

  -- 26. AI 匯入：要登入、預覽不寫入、寫入建活動／人員／出勤／薪資草稿、錯的列略過、同一份表不能重複匯入、既有人只補空白
  select x into txt from (select 'Y1' || lpad((floor(random() * 10000000))::int::text, 7, '0') b) q,
    lateral (select q.b || d::text x from generate_series(0, 9) d where public.valid_tw_id(q.b || d::text)) z limit 1;
  base := jsonb_build_object('v', 1, 'source', jsonb_build_object('file_id', 'regressionAiImportFile000001'),
    'event', jsonb_build_object('name', '回歸 AI 匯入', 'start_date', v_today + 30, 'end_date', v_today + 31, 'pay_date', v_today + 60),
    'shifts', jsonb_build_array(jsonb_build_object('work_date', v_today + 30, 'start_time', '10:00', 'end_time', '18:00', 'role', 'PG', 'headcount', 2, 'rate', 200)),
    'people', jsonb_build_array(
      jsonb_build_object('row', 2, 'national_id', txt, 'name', '匯入丙', 'birth_date', '2000-02-03', 'bank_code', '822 中信', 'bank_account', '1234-5678-9012', 'bank_account_name', '匯入丙',
        'role', 'PG', 'days', jsonb_build_array(jsonb_build_object('date', v_today + 30, 'amount', 1800), jsonb_build_object('date', v_today + 31, 'amount', 1800)), 'labor_ins', 20, 'net', 3580,
        'docs', jsonb_build_object('bankbook', 'regressionDriveDocument00001')),
      jsonb_build_object('row', 3, 'national_id', 'A12345', 'name', '壞資料')));
  if public.admin_ai_import('bad-token', base)->>'error' is distinct from 'session' then fails := fails || ' [26a no session]'; end if;
  r := public.admin_ai_import(atok, base);
  if not (r->>'preview')::boolean or r#>>'{people,0,status}' <> 'new' or r#>>'{people,1,status}' <> 'error'
     or exists (select 1 from public.people where national_id = txt) then fails := fails || ' [26b preview wrong or wrote]'; end if;
  r := public.admin_ai_import(atok, base, null, true);
  if (r->>'new_people')::int <> 1 or (r->>'payslips')::int <> 1 or (r->>'skipped')::int <> 1 or (r->>'shifts')::int <> 1 or (r->>'attendance')::int <> 2 then fails := fails || ' [26c commit counts ' || r::text || ']'; end if;
  nid := (r->>'event')::uuid;
  if not exists (select 1 from public.payslips where event_id = nid and gross = 3600 and deductions = 20 and net = 3580 and basis = 'daily_total' and status = 'draft' and not generated and pay_account = '123456789012' and pay_bank_code = '822')
    then fails := fails || ' [26d payslip wrong]'; end if;
  if (select count(*) from public.payslip_items i join public.payslips p on p.id = i.payslip_id where p.event_id = nid and i.code = 'daily_wage') <> 2 then fails := fails || ' [26e day items]'; end if;
  if not exists (select 1 from public.people_documents d join public.people p on p.id = d.person_id where p.national_id = txt and d.kind = 'bankbook' and d.drive_file_id = 'regressionDriveDocument00001')
    then fails := fails || ' [26f doc link]'; end if;
  if (select recruiting from public.events where id = nid) then fails := fails || ' [26g roster import opened recruiting]'; end if;
  if not exists (select 1 from public.audit_log where actor = 'regression-admin' and action = 'ai_import' and row_id = nid) then fails := fails || ' [26h not audited]'; end if;
  if public.admin_ai_import(atok, base, null, true)->>'error' is distinct from 'duplicate_source' then fails := fails || ' [26i duplicate import]'; end if;
  -- 加到既有活動：既有人只補空白、不重複建薪資單、不改姓名
  r := public.admin_ai_import(atok, jsonb_build_object('v', 1, 'people', jsonb_build_array(jsonb_build_object('national_id', txt, 'name', '匯入丙改', 'phone', '0912345678',
    'bank_account', '999', 'days', jsonb_build_array(jsonb_build_object('date', v_today + 30, 'amount', 1)) ))), nid, true);
  if (r->>'new_people')::int <> 0 or (r->>'payslips')::int <> 0 or (r->>'filled')::int <> 1 then fails := fails || ' [26j existing event counts ' || r::text || ']'; end if;
  if not exists (select 1 from public.people where national_id = txt and name = '匯入丙' and phone = '0912345678' and bank_account = '123456789012') then fails := fails || ' [26k overwrote person]'; end if;
  if not exists (select 1 from public.data_issues where event_id = nid and code = 'name_mismatch') then fails := fails || ' [26l name mismatch issue]'; end if;
  if (select count(*) from public.payslips where event_id = nid) <> 1 then fails := fails || ' [26m second payslip]'; end if;
  -- 只有活動與班別（沒有人員）：開放報名
  r := public.admin_ai_import(atok, jsonb_build_object('v', 1, 'event', jsonb_build_object('name', '回歸 AI 新活動', 'start_date', v_today + 40),
    'shifts', jsonb_build_array(jsonb_build_object('work_date', v_today + 40, 'start_time', '09:00', 'end_time', '17:00', 'headcount', 3),
                                jsonb_build_object('work_date', v_today + 50, 'start_time', '09:00', 'end_time', '17:00', 'headcount', 3))), null, true);
  if (r->>'shifts')::int <> 1 or not (select recruiting from public.events where id = (r->>'event')::uuid) then fails := fails || ' [26n event-only import ' || r::text || ']'; end if;

  -- 審查補強：型別錯誤、負實發、重複班別、全部人員有錯但班別可匯入
  if public.admin_ai_import(atok, '{"v":1,"people":{}}'::jsonb)->>'error' is distinct from 'bad_payload' then fails := fails || ' [26o bad payload type]'; end if;
  r := public.admin_ai_import(atok, jsonb_build_object('v', 1, 'people', jsonb_build_array(jsonb_build_object('national_id', txt, 'name', '匯入丙', 'labor_ins', 20,
    'days', jsonb_build_array(jsonb_build_object('date', v_today + 30, 'amount', 10))))), nid);
  if r#>>'{people,0,status}' <> 'error' then fails := fails || ' [26p negative net allowed]'; end if;
  r := public.admin_ai_import(atok, jsonb_build_object('v', 1, 'people', jsonb_build_array(jsonb_build_object('national_id', txt, 'name', '匯入丙', 'gross', 100, 'net', -1))), nid);
  if r#>>'{people,0,status}' <> 'error' then fails := fails || ' [26p2 negative sheet net allowed]'; end if;
  r := public.admin_ai_import(atok, jsonb_build_object('v', 1, 'shifts', base->'shifts'), nid, true);
  if (r->>'shifts')::int <> 0 then fails := fails || ' [26q duplicate shift added]'; end if;
  r := public.admin_ai_import(atok, jsonb_build_object('v', 1, 'event', jsonb_build_object('name', '回歸 AI 只有班別', 'start_date', v_today + 45),
    'shifts', jsonb_build_array(jsonb_build_object('work_date', v_today + 45, 'start_time', '09:00', 'end_time', '17:00', 'headcount', 1)),
    'people', jsonb_build_array(jsonb_build_object('national_id', 'bad', 'name', 'x'))), null, true);
  if not coalesce((r->>'ok')::boolean, false) or (r->>'shifts')::int <> 1 then fails := fails || ' [26r shifts dropped when all people invalid ' || r::text || ']'; end if;

  -- 27. 巡檢第一輪修正：同日兩場出勤警示、發布前標出看不到的人、LINE 補資料提醒（一天一次）、人員參加紀錄
  declare px uuid; e27 uuid; e28 uuid; dd date := v_today - 3;
  begin
    insert into public.people(national_id, name, profile_source, line_user_id) values ('Z999990077', '測試丁', 'test', 'Uregress27') returning id into px;
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate, recruiting) values (emp, '回歸27甲', dd, dd, 200, false) returning id into e27;
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate, recruiting) values (emp, '回歸27乙', dd, dd, 200, false) returning id into e28;
    insert into public.attendance(person_id, event_id, work_date, clock_in, clock_out, source) values
      (px, e27, dd, (dd + time '09:00') at time zone 'Asia/Taipei', (dd + time '13:00') at time zone 'Asia/Taipei', 'manual'),
      (px, e28, dd, (dd + time '14:00') at time zone 'Asia/Taipei', (dd + time '18:00') at time zone 'Asia/Taipei', 'manual');
    perform public.admin_generate_payslips(atok, e27);
    if not exists (select 1 from public.data_issues where event_id = e27 and person_id = px and code = 'same_day_other_event') then fails := fails || ' [27a same-day warning]'; end if;
    r := public.admin_event(atok, e27);
    if r#>>'{payslips,0,missing}' is null or (r#>>'{payslips,0,has_line}')::boolean is not true then fails := fails || ' [27b missing info]'; end if;
    r := public.admin_remind_incomplete(atok, e27);
    if (r->>'queued')::int <> 1 or (r->>'incomplete')::int <> 1 then fails := fails || ' [27c remind]'; end if;
    if (public.admin_remind_incomplete(atok, e27)->>'queued')::int <> 0 then fails := fails || ' [27d remind dedupe]'; end if;
    perform public.admin_generate_payslips(atok, e28);
    if (public.admin_remind_incomplete(atok, e28)->>'queued')::int <> 1 then fails := fails || ' [27d2 other event not queued]'; end if;
    if public.admin_remind_incomplete('bad-token', e27)->>'error' is distinct from 'session' then fails := fails || ' [27e no session]'; end if;
    if jsonb_array_length(public.admin_person(atok, px)#>'{person,history}') <> 2 then fails := fails || ' [27f history]'; end if;
  end;

  -- 28. 巡檢第二輪：缺資料名單帶電話、匯出種類 missing_docs、登入頁聯絡窗口
  declare e29 uuid;
  begin
    select event_id into e29 from public.payslips where person_id = (select id from public.people where national_id = 'Z999990077') limit 1;
    update public.people set phone = '0911000077' where national_id = 'Z999990077';
    if not exists (select 1 from jsonb_array_elements(public.admin_event(atok, e29)->'payslips') x where x->>'phone' = '0911000077') then fails := fails || ' [28a phone]'; end if;
    r := public.admin_roster(atok, jsonb_build_object('event_id', e29, 'statuses', jsonb_build_array('attended')));
    if (r->>'truncated')::boolean is not false or (r->>'total')::int <> jsonb_array_length(r->'rows') then fails := fails || ' [28j roster total ' || r::text || ']'; end if;
    if (public.admin_log_export(atok, 'missing_docs', 1, '{}'::jsonb)->>'ok')::boolean is not true then fails := fails || ' [28b missing_docs kind]'; end if;
    if public.admin_log_export(atok, 'whatever', 1, '{}'::jsonb)->>'error' is distinct from 'bad_kind' then fails := fails || ' [28c bad kind]'; end if;
    -- 分兩句：同一個運算式看不到函式內剛寫入的設定
    r := public.admin_update_employer(atok, jsonb_build_object('contact', '  LINE @回歸  '));
    if (r->>'ok')::boolean is not true or public.payroll_contact() is distinct from 'LINE @回歸' then fails := fails || ' [28d contact set]'; end if;
    if public.admin_overview(atok)#>>'{employer,contact}' is distinct from 'LINE @回歸' then fails := fails || ' [28e overview contact]'; end if;
    r := public.admin_update_employer(atok, jsonb_build_object('contact', repeat('x', 201), 'legal_name', '不該存進去'));
    if r->>'error' is distinct from 'contact_too_long' or public.payroll_contact() is distinct from 'LINE @回歸' or exists (select 1 from public.employers where legal_name = '不該存進去') then fails := fails || ' [28f contact too long]'; end if;
    if public.admin_update_employer('bad-token', jsonb_build_object('contact', 'x'))->>'error' is distinct from 'session' then fails := fails || ' [28g no session]'; end if;
    perform public.admin_update_employer(atok, jsonb_build_object('contact', ''));
    if public.payroll_contact() is not null then fails := fails || ' [28h contact cleared]'; end if;
    if not has_function_privilege('anon', 'public.payroll_contact()', 'execute') then fails := fails || ' [28i anon contact]'; end if;
  end;

  -- 29. AI 匯入預覽：同名（忽略空白、大小寫）且日期重疊的活動要列在 similar，日期不重疊不列
  declare e30 uuid; v jsonb;
  begin
    select id into e30 from public.events where source_key = 'g:regressionAiImportFile000001';
    v := jsonb_build_object('v', 1, 'event', jsonb_build_object('name', ' 回歸 ai 匯入 ', 'start_date', v_today + 31, 'end_date', v_today + 33), 'people', '[]'::jsonb);
    r := public.admin_ai_import(atok, v);
    if not exists (select 1 from jsonb_array_elements(r#>'{event,similar}') x where (x->>'id')::uuid = e30) then fails := fails || ' [29a similar missing ' || coalesce(r::text, '') || ']'; end if;
    r := public.admin_ai_import(atok, jsonb_set(v, '{event}', jsonb_build_object('name', '回歸 AI 匯入', 'start_date', v_today + 40)));
    if jsonb_array_length(r#>'{event,similar}') <> 0 then fails := fails || ' [29b non-overlap listed]'; end if;
    -- 寫入時伺服器也擋：沒帶 allow_similar 不能另建；帶了才建
    r := public.admin_ai_import(atok, v, null, true);
    if r->>'error' is distinct from 'similar_event' then fails := fails || ' [29c commit not blocked ' || coalesce(r::text, '') || ']'; end if;
    if (select count(*) from public.events where lower(regexp_replace(name, '\s', '', 'g')) = '回歸ai匯入') <> 1 then fails := fails || ' [29d blocked commit created event]'; end if;
    r := public.admin_ai_import(atok, v || '{"allow_similar": true}'::jsonb, null, true);
    if (r->>'ok')::boolean is not true then fails := fails || ' [29e allow_similar commit ' || coalesce(r::text, '') || ']'; end if;
    -- 既有活動沒有結束日：以開始日判斷重疊
    update public.events set end_date = null where id = e30;
    r := public.admin_ai_import(atok, jsonb_set(v, '{event}', jsonb_build_object('name', '回歸AI匯入', 'start_date', v_today + 30)));
    if not exists (select 1 from jsonb_array_elements(r#>'{event,similar}') x where (x->>'id')::uuid = e30) then fails := fails || ' [29f null end_date]'; end if;
  end;

  -- 30. 巡檢第三輪：活動總覽帶 recruiting（活動列表顯示「招募中」）
  if exists (select 1 from jsonb_array_elements(public.admin_overview(atok)->'events') x where not (x ? 'recruiting')) then fails := fails || ' [30a overview recruiting]'; end if;
  update public.events set recruiting = true where name = '回歸27甲';
  if not exists (select 1 from jsonb_array_elements(public.admin_overview(atok)->'events') x join public.events e on e.id = (x->>'id')::uuid where e.name = '回歸27甲' and x->'recruiting' = 'true'::jsonb) then fails := fails || ' [30b recruiting value]'; end if;

  -- 31. 人員清單：證件數只算三種證件（不含照片）、帶報名數（標「證件未齊」「未報名」）
  if exists (select 1 from jsonb_array_elements(public.admin_people(atok)->'people') x where not (x ? 'apps') or (x->>'docs')::int > 3) then fails := fails || ' [31a people docs/apps]'; end if;

  -- 32. 班次要落在活動日期內：超出就擋下並回活動日期
  declare e32 uuid; d32 date;
  begin
    select id, start_date into e32, d32 from public.events where name = '回歸27甲';
    r := public.admin_save_shifts(atok, e32, null, jsonb_build_object('work_date', d32 + 5, 'start', '10:00', 'end', '18:00', 'headcount', 1));
    if r->>'error' is distinct from 'outside_event' or (r->>'start_date')::date <> d32 then fails := fails || ' [32a outside shift ' || coalesce(r::text, '') || ']'; end if;
    r := public.admin_save_shifts(atok, e32, null, jsonb_build_object('work_date', d32, 'until_date', d32 + 1, 'start', '10:00', 'end', '18:00', 'headcount', 1));
    if r->>'error' is distinct from 'outside_event' then fails := fails || ' [32b range past end]'; end if;
    if (public.admin_save_shifts(atok, e32, null, jsonb_build_object('work_date', d32, 'start', '10:00', 'end', '18:00', 'headcount', 1))->>'ok')::boolean is not true then fails := fails || ' [32c inside shift]'; end if;
  end;

  -- 33. 打卡 QR 分享頁：要登入才能產生；連結只存雜湊；可取碼；重新產生舊的失效；停用後失效；封存不給；匿名不能直接讀表
  declare e33 uuid; s1 text; s2 text;
  begin
    select id into e33 from public.events where name = '回歸27甲';
    update public.events set end_date = current_date + 1 where id = e33;
    if public.admin_checkin_share('bad-token', e33, 'create')->>'error' is distinct from 'session' then fails := fails || ' [33a no session]'; end if;
    s1 := public.admin_checkin_share(atok, e33, 'create')->>'share';
    if s1 is null or exists (select 1 from public.checkin_shares where token_hash = s1) then fails := fails || ' [33b token stored raw]'; end if;
    r := public.payroll_share_checkin_code(s1);
    if (r->>'ok')::boolean is not true or (public.payroll_checkin_ticket(r->>'code')->>'ok')::boolean is not true then fails := fails || ' [33c code ' || coalesce(r::text, '') || ']'; end if;
    s2 := public.admin_checkin_share(atok, e33, 'create')->>'share';
    if public.payroll_share_checkin_code(s1)->>'error' is distinct from 'invalid' or (public.payroll_share_checkin_code(s2)->>'ok')::boolean is not true then fails := fails || ' [33d recreate]'; end if;
    if (public.admin_checkin_share(atok, e33, 'status')->>'active')::boolean is not true then fails := fails || ' [33e status]'; end if;
    perform public.admin_checkin_share(atok, e33, 'revoke');
    if public.payroll_share_checkin_code(s2)->>'error' is distinct from 'invalid' then fails := fails || ' [33f revoke]'; end if;
    s1 := public.admin_checkin_share(atok, e33, 'create')->>'share';
    -- 活動日期提前：舊連結跟著失效
    update public.events set start_date = current_date - 5, end_date = current_date - 5 where id = e33;
    if public.payroll_share_checkin_code(s1)->>'error' is distinct from 'expired' or (public.admin_checkin_share(atok, e33, 'status')->>'active')::boolean then fails := fails || ' [33k shortened dates]'; end if;
    update public.events set start_date = current_date, end_date = current_date + 1 where id = e33;
    -- 封存：連結停用，取消封存也不會復活
    perform public.admin_archive_event(atok, e33, true);
    if public.payroll_share_checkin_code(s1)->>'error' is distinct from 'invalid' or public.admin_checkin_share(atok, e33, 'create')->>'error' is distinct from 'archived' then fails := fails || ' [33g archived]'; end if;
    perform public.admin_archive_event(atok, e33, false);
    if public.payroll_share_checkin_code(s1)->>'error' is distinct from 'invalid' then fails := fails || ' [33l revived after unarchive]'; end if;
    update public.events set end_date = current_date - 5, start_date = current_date - 5 where id = e33;
    if public.admin_checkin_share(atok, e33, 'create')->>'error' is distinct from 'ended' then fails := fails || ' [33h ended]'; end if;
    if public.payroll_share_checkin_code('zz')->>'error' is distinct from 'invalid' then fails := fails || ' [33i bad format]'; end if;
    if has_table_privilege('anon', 'public.checkin_shares', 'select') then fails := fails || ' [33j anon table]'; end if;
    if has_function_privilege('anon', 'public.checkin_make_code(uuid,bigint)', 'execute') or has_function_privilege('authenticated', 'public.checkin_make_code(uuid,bigint)', 'execute') then fails := fails || ' [33m make_code exposed]'; end if;
  end;

  -- 34. 新人自行建檔：Email 驗證碼 → 建檔票 → 建檔（票只能用一次、身分證要一致、已存在不能建、次數上限）
  declare n34 text; n34b text; tk text; vid uuid; k int;
  begin
    select x into n34 from (select 'Y2' || lpad((floor(random() * 10000000))::int::text, 7, '0') b) q,
      lateral (select q.b || d::text x from generate_series(0, 9) d where public.valid_tw_id(q.b || d::text)) z limit 1;
    select x into n34b from (select 'Y2' || lpad((floor(random() * 10000000))::int::text, 7, '0') b) q,
      lateral (select q.b || d::text x from generate_series(0, 9) d where public.valid_tw_id(q.b || d::text) and q.b || d::text <> n34) z limit 1;
    update public.app_settings set value = null where key = 'mail_webapp_url';
    if public.payroll_signup_start(n34, 'reg34@example.com')->>'error' is distinct from 'mail_unavailable' then fails := fails || ' [34a mail unavailable]'; end if;
    update public.app_settings set value = 'https://example.invalid/exec' where key = 'mail_webapp_url';
    update public.app_settings set value = 'regression-mail-key' where key = 'mail_key';
    if public.payroll_signup_start('A12345', 'reg34@example.com')->>'error' is distinct from 'bad_national_id' or public.payroll_signup_start(n34, 'not-mail')->>'error' is distinct from 'bad_email' then fails := fails || ' [34b validation]'; end if;
    if (public.payroll_signup_start(n34, ' Reg34@Example.com ')->>'ok')::boolean is not true then fails := fails || ' [34c start]'; end if;
    select id into vid from public.signup_verifications where national_id = n34 order by created_at desc limit 1;
    update public.signup_verifications set code_hash = encode(extensions.digest(id::text || ':123456', 'sha256'), 'hex') where id = vid;
    r := public.payroll_signup_verify(n34, 'reg34@example.com', '000000');
    if r->>'error' is distinct from 'bad_code' or (r->>'left')::int <> 4 then fails := fails || ' [34d bad code ' || coalesce(r::text, '') || ']'; end if;
    tk := public.payroll_signup_verify(n34, 'reg34@example.com', '１２３４５６')->>'ticket';
    if tk is null then fails := fails || ' [34e verify]'; end if;
    if public.payroll_register(null, jsonb_build_object('signup_ticket', tk, 'national_id', n34b, 'name', '建檔測試', 'birth_date', '2000-01-01', 'consent', true))->>'error' is distinct from 'ticket_mismatch' then fails := fails || ' [34f mismatch]'; end if;
    r := public.payroll_register(null, jsonb_build_object('signup_ticket', tk, 'national_id', n34, 'name', '建檔測試', 'birth_date', '2000-01-01', 'consent', true, 'email', 'other@example.com',
      'phone', '0912345034', 'address', '台北市信義區測試里一鄰測試路1號', 'bank_code', '822', 'bank_account', '123456789034', 'bank_account_name', '建檔測試'));
    if (r->>'ok')::boolean is not true or (select email from public.people where national_id = n34) is distinct from 'reg34@example.com'
       or not exists (select 1 from public.data_issues i join public.people p on p.id = i.person_id where p.national_id = n34 and i.code = 'new_registration' and i.event_id is null) then fails := fails || ' [34g register ' || coalesce(r::text, '') || ']'; end if;
    if public.payroll_register(null, jsonb_build_object('signup_ticket', tk, 'national_id', n34b, 'name', '建檔測試', 'birth_date', '2000-01-01', 'consent', true))->>'error' is distinct from 'bad_ticket' then fails := fails || ' [34h ticket reuse]'; end if;
    if public.payroll_register(null, jsonb_build_object('national_id', n34b, 'name', '建檔測試', 'birth_date', '2000-01-01', 'consent', true))->>'error' is distinct from 'bad_ticket' then fails := fails || ' [34i no ticket]'; end if;
    if public.payroll_signup_start(n34, 'reg34@example.com')->>'error' is distinct from 'exists' then fails := fails || ' [34j exists]'; end if;
    perform public.payroll_signup_start(n34b, 'a34@example.com'); perform public.payroll_signup_start(n34b, 'b34@example.com'); perform public.payroll_signup_start(n34b, 'c34@example.com');
    if public.payroll_signup_start(n34b, 'd34@example.com')->>'error' is distinct from 'too_many' then fails := fails || ' [34k rate limit]'; end if;
    if has_table_privilege('anon', 'public.signup_verifications', 'select') then fails := fails || ' [34l anon table]'; end if;
    -- 每個 IP 一小時 10 次（含已存在的查詢）
    perform set_config('request.headers', '{"x-forwarded-for": "203.0.113.34, 10.0.0.1"}', true);
    for k in 1..10 loop perform public.payroll_signup_start(n34, 'reg34@example.com'); end loop;
    if public.payroll_signup_start(n34, 'reg34@example.com')->>'error' is distinct from 'too_many' then fails := fails || ' [34m ip limit]'; end if;
    perform set_config('request.headers', '', true);
    -- 佇列裡的寄信請求不能含密鑰本身（只帶 HMAC 簽章）
    if exists (select 1 from net.http_request_queue q where convert_from(q.body, 'UTF8') like '%regression-mail-key%') then fails := fails || ' [34n mail key in pg_net queue]'; end if;
    if not exists (select 1 from net.http_request_queue q where convert_from(q.body, 'UTF8') like '%"sig"%') then fails := fails || ' [34o no signed request queued]'; end if;
  end;

  -- 35. 巡檢 22:07：沒綁 LINE 的人不排通知；加保名冊沒指定活動時不含已封存活動（指定活動時照列）
  declare e35 uuid; p35 uuid; s35 uuid;
  begin
    select id into e35 from public.events where name = '回歸27乙';
    insert into public.people(national_id, name, profile_source) values ('Z999990035', '測試戊', 'test') returning id into p35;
    insert into public.payslips(person_id, event_id, gross, net, deductions, status) values (p35, e35, 100, 100, 0, 'draft') returning id into s35;
    update public.payslips set status = 'published' where id = s35;
    if exists (select 1 from public.notifications where ref_id = s35) then fails := fails || ' [35a unlinked notified]'; end if;
    insert into public.attendance(person_id, event_id, work_date, source) values (p35, e35, (select start_date from public.events where id = e35), 'manual');
    update public.events set archived_at = now() where id = e35;
    r := public.admin_roster(atok, jsonb_build_object('statuses', jsonb_build_array('attended'), 'q', '回歸27乙'));
    if jsonb_array_length(r->'rows') <> 0 then fails := fails || ' [35b archived in roster]'; end if;
    r := public.admin_roster(atok, jsonb_build_object('event_id', e35, 'statuses', jsonb_build_array('attended')));
    if jsonb_array_length(r->'rows') = 0 then fails := fails || ' [35c explicit archived event]'; end if;
    update public.events set archived_at = null where id = e35;
  end;

  -- 36. 寄信設定：要登入；網址只收 Apps Script /exec；密鑰只寫不讀
  if public.admin_mail_settings('bad-token', null)->>'error' is distinct from 'session' then fails := fails || ' [36a no session]'; end if;
  if public.admin_mail_settings(atok, jsonb_build_object('url', 'https://evil.example.com/exec'))->>'error' is distinct from 'bad_url' then fails := fails || ' [36b bad url]'; end if;
  if public.admin_mail_settings(atok, jsonb_build_object('key', 'short'))->>'error' is distinct from 'bad_key' then fails := fails || ' [36c bad key]'; end if;
  r := public.admin_mail_settings(atok, jsonb_build_object('url', 'https://script.google.com/macros/s/AKfycbRegressionTest000000000/exec', 'key', repeat('ab', 32)));
  if (r->>'key_set')::boolean is not true or r ? 'key' or r::text like '%abababab%' then fails := fails || ' [36d key echoed or unset]'; end if;
  -- 一個欄位錯就整份不寫入
  perform public.admin_mail_settings(atok, jsonb_build_object('url', 'https://script.google.com/macros/s/AKfycbOtherRegression0000000000/exec', 'key', 'bad'));
  if public.setting('mail_webapp_url') <> 'https://script.google.com/macros/s/AKfycbRegressionTest000000000/exec' then fails := fails || ' [36e partial update]'; end if;
  if has_function_privilege('anon', 'public.setting(text)', 'execute') then fails := fails || ' [36f setting exposed]'; end if;

  -- 37. 現金發薪：改發放方式、已發放只對已發布的現金單、已發放不能改回轉帳、匯款清單不含現金、重算保留現金、總覽待發放數
  declare e37 uuid; p37 uuid; s37 uuid;
  begin
    insert into public.events(employer_id, name, start_date, end_date, pay_date) values (emp, '回歸37現金', v_today - 2, v_today - 2, v_today + 5) returning id into e37;
    insert into public.people(national_id, name, profile_source) values ('Z999990037', '測試庚', 'test') returning id into p37;
    insert into public.payslips(person_id, event_id, gross, net, deductions, status, pay_date, relation) values (p37, e37, 1000, 1000, 0, 'draft', v_today + 5, 'employment') returning id into s37;
    insert into public.data_issues(event_id, payslip_id, person_id, severity, code, detail) values (e37, s37, p37, 'warn', 'no_bank_account', '沒有匯款帳號');
    if public.admin_set_pay_method('bad-token', array[s37], 'cash')->>'error' is distinct from 'session' then fails := fails || ' [37a no session]'; end if;
    if public.admin_set_pay_method(atok, array[s37], 'bitcoin')->>'error' is distinct from 'bad_method' then fails := fails || ' [37b bad method]'; end if;
    perform public.admin_set_pay_method(atok, array[s37], 'cash');
    if (select pay_method from public.payslips where id = s37) <> 'cash' or exists (select 1 from public.data_issues where payslip_id = s37 and code = 'no_bank_account' and not resolved) then fails := fails || ' [37c set cash]'; end if;
    if (public.admin_mark_cash_paid(atok, array[s37], true)->>'updated')::int <> 0 then fails := fails || ' [37d draft marked paid]'; end if;
    update public.payslips set status = 'published' where id = s37;
    if (select (x->>'cash_pending')::int from jsonb_array_elements(public.admin_overview(atok)->'events') x where (x->>'id')::uuid = e37) <> 1 then fails := fails || ' [37e overview cash_pending]'; end if;
    r := public.admin_payout(atok, e37);
    if jsonb_array_length(r->'rows') <> 0 or jsonb_array_length(r->'cash_rows') <> 1 then fails := fails || ' [37f payout split ' || r::text || ']'; end if;
    -- 還沒上傳簽收單不能標記已發放
    if public.admin_mark_cash_paid(atok, array[s37], true)->>'error' is distinct from 'no_receipt' then fails := fails || ' [37k no receipt]'; end if;
    insert into public.payout_receipts(event_id, path, uploaded_by) values (e37, 'receipts/' || e37 || '/1700000000000.jpg', 'regression-admin');
    -- 分兩句：同一個運算式看不到函式內剛寫入的資料
    r := public.admin_mark_cash_paid(atok, array[s37], true);
    if (r->>'updated')::int <> 1 or (select cash_paid_by from public.payslips where id = s37) is null then fails := fails || ' [37g mark paid]'; end if;
    r := public.admin_set_pay_method(atok, array[s37], 'transfer');
    if (r->>'skipped_paid')::int <> 1 or (select pay_method from public.payslips where id = s37) <> 'cash' then fails := fails || ' [37h paid switched back]'; end if;
    -- 已發放的不重算（避免重複發放）
    update public.payslips set status = 'draft', generated = true where id = s37;
    if (public.payslip_regenerate(e37, p37)->>'result') is distinct from 'skipped' or (select cash_paid_at from public.payslips where id = s37) is null then fails := fails || ' [37l regen paid]'; end if;
    update public.payslips set status = 'published' where id = s37;
    if public.admin_mark_cash_paid(atok, array[s37], null)->>'error' is distinct from 'bad_value' then fails := fails || ' [37m null paid]'; end if;
    perform public.admin_mark_cash_paid(atok, array[s37], false);
    if (select cash_paid_at from public.payslips where id = s37) is not null then fails := fails || ' [37i undo paid]'; end if;
    -- 改回轉帳且沒帳號：缺帳戶問題重新打開
    perform public.admin_set_pay_method(atok, array[s37], 'transfer');
    if not exists (select 1 from public.data_issues where payslip_id = s37 and code = 'no_bank_account' and not resolved) then fails := fails || ' [37n reopen no account]'; end if;
    if public.admin_payout_receipts('bad-token', e37)->>'error' is distinct from 'session' or has_table_privilege('anon', 'public.payout_receipts', 'select') then fails := fails || ' [37j receipts access]'; end if;
  end;

  -- 38. 刪除／停用人員：有薪資或出勤不能刪；要輸入完整身分證；沒紀錄的可刪（報名一併刪）；停用後不能登入、名單預設不顯示；匿名不能呼叫刪除
  declare p38 uuid; e38 uuid; p38r uuid; n38r text;
  begin
    insert into public.people(national_id, name, profile_source, password_hash) values ('Z999990038', '測試辛', 'test', extensions.crypt('0890101', extensions.gen_salt('bf', 4))) returning id into p38;
    select id into e38 from public.events where name = '回歸27甲';
    insert into public.applications(event_id, person_id, status) values (e38, p38, 'active');
    if public.admin_delete_person('bad-token', p38, 'Z999990038')->>'error' is distinct from 'session' then fails := fails || ' [38a no session]'; end if;
    if public.admin_delete_person(atok, p38, 'Z999990039')->>'error' is distinct from 'confirm' then fails := fails || ' [38b confirm]'; end if;
    select s.person_id, p.national_id into p38r, n38r from public.payslips s join public.people p on p.id = s.person_id limit 1;
    if public.admin_delete_person(atok, p38r, n38r)->>'error' is distinct from 'has_records' then fails := fails || ' [38c has records]'; end if;
    -- 停用
    perform public.admin_set_person_disabled(atok, p38, true);
    if public.payroll_login('Z999990038', '0890101')->>'ok' = 'true' then fails := fails || ' [38d disabled login]'; end if;
    if exists (select 1 from jsonb_array_elements(public.admin_people(atok)->'people') x where (x->>'id')::uuid = p38) then fails := fails || ' [38e disabled in default list]'; end if;
    if not exists (select 1 from jsonb_array_elements(public.admin_people(atok, 'Z999990038')->'people') x where (x->>'id')::uuid = p38 and (x->>'disabled')::boolean) then fails := fails || ' [38f search disabled]'; end if;
    -- 停用後：既有 session 失效、停用前的 LINE 綁定碼失效
    perform public.admin_set_person_disabled(atok, p38, false);
    insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest('regress-s38', 'sha256'), 'hex'), p38, now() + interval '1 hour');
    insert into public.line_link_codes(code, person_id, expires_at) values ('938038', p38, now() + interval '10 minutes');
    update public.people set disabled_at = now() where id = p38;
    if public.payroll_session_person('regress-s38') is not null then fails := fails || ' [38j disabled session]'; end if;
    if (public.line_bind('938038', 'Uregress38')->>'ok')::boolean then fails := fails || ' [38k disabled line bind]'; end if;
    perform public.admin_set_person_disabled(atok, p38, false);
    if (public.payroll_login('Z999990038', '0890101')->>'ok')::boolean is not true then fails := fails || ' [38g enabled login]'; end if;
    -- 刪除（證件紀錄、登入、綁定碼要一併刪掉；回傳的檔案路徑交給 docs 函式刪）
    insert into public.people_documents(person_id, kind, path) values (p38, 'id_front', p38 || '/id_front-1700000000000.jpg');
    insert into public.line_link_codes(code, person_id, expires_at) values ('938039', p38, now() + interval '10 minutes');
    r := public.admin_delete_person(atok, p38, ' z999990038 ');
    if not (r->'paths') ? (p38 || '/id_front-1700000000000.jpg') then fails := fails || ' [38m paths returned]'; end if;
    if (r->>'ok')::boolean is not true or exists (select 1 from public.people where id = p38) or exists (select 1 from public.applications where person_id = p38) then fails := fails || ' [38h delete ' || coalesce(r::text, '') || ']'; end if;
    if has_function_privilege('anon', 'public.admin_delete_person(text,uuid,text)', 'execute') or has_function_privilege('authenticated', 'public.admin_delete_person(text,uuid,text)', 'execute')
       or not has_function_privilege('service_role', 'public.admin_delete_person(text,uuid,text)', 'execute') then fails := fails || ' [38i delete privileges]'; end if;
    if exists (select 1 from public.sessions where person_id = p38) or exists (select 1 from public.line_link_codes where person_id = p38)
       or exists (select 1 from public.people_documents where person_id = p38) then fails := fails || ' [38l cascade]'; end if;
  end;

  -- 39. 報名方式三種模式：自選＋專屬連結（整組報名）、方案制（只能選方案、方案名額、整組錄取）、名單制（不選班次、管理員排入／移出）、報名前須綁 LINE、錄取同時排 LINE 與 Email 通知
  declare e39 uuid; h1 uuid; h2 uuid; h3 uuid; q1 uuid; q2 uuid; ta text := encode(extensions.gen_random_bytes(16), 'hex'); tb text := encode(extensions.gen_random_bytes(16), 'hex');
    pa uuid; pb uuid; c39 text; aa uuid; ab uuid; dd date := (now() at time zone 'Asia/Taipei')::date + 20; v_mode0 text := public.setting('recruit_mode'); v_line0 text := public.setting('recruit_require_line');
  begin
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate, recruiting, signup_code) values (emp, '回歸39', dd, dd, 200, true, 'regress-join-39') returning id into e39;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e39, dd, '08:00', '09:00', '進場', 1) returning id into h1;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e39, dd, '10:00', '15:00', 'PT', 3) returning id into h2;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e39, dd, '16:00', '18:00', '撤場', 5) returning id into h3;
    insert into public.people(national_id, name, birth_date, profile_source, email) values ('Z999990391', '測試三九甲', '2000-01-01', 'test', 'regress39@example.com') returning id into pa;
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990392', '測試三九乙', '2000-01-01', 'test') returning id into pb;
    insert into public.people_documents(person_id, kind, path) select x.p, k, x.p || '/' || k || '-x.jpg' from (values (pa), (pb)) x(p) cross join unnest(array['id_front','id_back','bankbook']) k;
    insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(ta, 'sha256'), 'hex'), pa, now() + interval '1 hour'), (encode(extensions.digest(tb, 'sha256'), 'hex'), pb, now() + interval '1 hour');
    -- 設定：未登入不能讀寫、模式值檢查
    if public.admin_recruit_settings('bad-token', null)->>'error' is distinct from 'session' then fails := fails || ' [39a settings session]'; end if;
    if public.admin_recruit_settings(atok, '{"mode":"x"}')->>'error' is distinct from 'bad_mode' then fails := fails || ' [39b bad mode]'; end if;
    perform public.admin_recruit_settings(atok, '{"mode":"pick","require_line":"false"}');
    -- 方案／連結：重疊班次不能同組；同一組班次沿用同一條連結；別場活動的班次不收
    if public.admin_save_plan(atok, e39, jsonb_build_object('shift_ids', jsonb_build_array(h1, s1)))->>'error' is distinct from 'bad_shift' then fails := fails || ' [39c cross-event plan]'; end if;
    r := public.admin_save_plan(atok, e39, jsonb_build_object('shift_ids', jsonb_build_array(h1, h3), 'name', '進撤', 'headcount', '1'));
    q1 := (r->>'id')::uuid; c39 := r->>'code';
    if public.admin_save_plan(atok, e39, jsonb_build_object('shift_ids', jsonb_build_array(h3, h1)))->>'code' is distinct from c39 then fails := fails || ' [39d same set new link]'; end if;
    q2 := (public.admin_save_plan(atok, e39, jsonb_build_object('shift_ids', jsonb_build_array(h3)))->>'id')::uuid;
    if (select name from public.recruit_plans where id = q2) <> '撤場' then fails := fails || ' [39e auto name]'; end if;
    -- 自選模式：主連結看得到全部班次；專屬連結只看得到那一組，而且要整組報
    if jsonb_array_length(public.payroll_event_public('regress-join-39')->'shifts') <> 3 or public.payroll_event_public('regress-join-39')->>'mode' <> 'pick' then fails := fails || ' [39f pick main]'; end if;
    if jsonb_array_length(public.payroll_event_public(c39)->'shifts') <> 2 or public.payroll_event_public(c39)->>'mode' <> 'plan' then fails := fails || ' [39g plan link view]'; end if;
    if pg_temp.tapply(ta, c39, jsonb_build_object('plan_id', q2))->>'error' is distinct from 'bad_plan' then fails := fails || ' [39h other plan via link]'; end if;
    r := pg_temp.tapply(ta, c39, jsonb_build_object('plan_id', q1, 'shift_ids', jsonb_build_array(h1)));
    select id into aa from public.applications where event_id = e39 and person_id = pa;
    if (r->>'ok')::boolean is not true or (select count(*) from public.application_shifts where application_id = aa) <> 2 or (select plan_id from public.applications where id = aa) <> q1 then fails := fails || ' [39i bundle apply ' || r::text || ']'; end if;
    -- 方案制：主連結只列方案；沒選方案不收；自選班次的參數被忽略
    perform public.admin_recruit_settings(atok, '{"mode":"plans"}');
    if public.payroll_event_public('regress-join-39')->>'mode' <> 'plans' or jsonb_array_length(public.payroll_event_public('regress-join-39')->'plans') <> 2 then fails := fails || ' [39j plans view]'; end if;
    if pg_temp.tapply(tb, 'regress-join-39', jsonb_build_object('shift_ids', jsonb_build_array(h2)))->>'error' is distinct from 'no_plan' then fails := fails || ' [39k plans needs plan]'; end if;
    perform pg_temp.tapply(tb, 'regress-join-39', jsonb_build_object('plan_id', q1));
    select id into ab from public.applications where event_id = e39 and person_id = pb;
    -- 整組錄取：甲錄取（兩班都錄取）；乙因方案名額 1 人已滿，整組都不錄取
    r := public.admin_decide_plan(atok, array[aa], 'accepted');
    if (select count(*) from public.application_shifts where application_id = aa and status = 'accepted') <> 2 then fails := fails || ' [39l bundle accept ' || r::text || ']'; end if;
    r := public.admin_decide_plan(atok, array[ab], 'accepted');
    if jsonb_array_length(r->'full') <> 1 or exists (select 1 from public.application_shifts where application_id = ab and status = 'accepted') then fails := fails || ' [39m plan quota ' || r::text || ']'; end if;
    if pg_temp.tapply(tb, 'regress-join-39', jsonb_build_object('plan_id', q2))->>'ok' <> 'true' then fails := fails || ' [39n switch plan]'; end if;
    if (select count(*) from public.application_shifts where application_id = ab) <> 1 then fails := fails || ' [39o switch keeps old shifts]'; end if;
    -- 已錄取的人不能改報別的方案；已滿的方案不能新報
    if pg_temp.tapply(ta, 'regress-join-39', jsonb_build_object('plan_id', q2))->>'error' is distinct from 'has_accepted' then fails := fails || ' [39p accepted switch]'; end if;
    -- 錄取通知：有 Email 的排 Email；沒綁 LINE 的不排 LINE
    if not exists (select 1 from public.notifications where person_id = pa and event_id = e39 and kind = 'accepted' and channel = 'mail' and status = 'pending')
       or exists (select 1 from public.notifications where person_id = pa and event_id = e39 and channel = 'line') then fails := fails || ' [39q accept channels]'; end if;
    update public.notifications set send_after = now() where person_id = pa and event_id = e39 and status = 'pending';
    if exists (select 1 from jsonb_array_elements(public.notify_batch(50)) x join public.notifications n on n.id = (x->>'id')::uuid where n.channel = 'mail') then fails := fails || ' [39r line batch took mail]'; end if;
    -- 方案報名的人不能逐班錄取（只能整組）；已錄取的方案報名不能經自選主連結改報
    r := public.admin_decide(atok, jsonb_build_array(jsonb_build_object('app', ab, 'shift', h3)), 'accepted');
    if jsonb_array_length(r->'plan') <> 1 or exists (select 1 from public.application_shifts where application_id = ab and status = 'accepted') then fails := fails || ' [39r2 per-shift plan accept ' || r::text || ']'; end if;
    perform public.admin_recruit_settings(atok, '{"mode":"pick"}');
    if pg_temp.tapply(ta, 'regress-join-39', jsonb_build_object('shift_ids', jsonb_build_array(h1, h2, h3)))->>'error' is distinct from 'has_accepted' then fails := fails || ' [39r3 accepted plan via pick]'; end if;
    perform public.admin_recruit_settings(atok, '{"mode":"plans"}');
    -- Email：簽章請求不含密鑰，送出後標「送出中」；Apps Script 回 ok 才算寄出
    update public.app_settings set value = 'https://example.invalid/exec' where key = 'mail_webapp_url';
    update public.app_settings set value = 'regression-mail-key' where key = 'mail_key';
    perform public.mail_flush();
    if (select status from public.notifications where person_id = pa and event_id = e39 and channel = 'mail' order by created_at desc limit 1) <> 'sending' then fails := fails || ' [39r4 mail sending]'; end if;
    if exists (select 1 from net.http_request_queue q where convert_from(q.body, 'UTF8') like '%regression-mail-key%') then fails := fails || ' [39r5 key in queue]'; end if;
    -- 刪掉方案裡的班次：方案自動停用、連結失效；手動停用也失效
    perform public.admin_save_plan(atok, e39, jsonb_build_object('id', q2, 'disabled', true));
    if public.payroll_event_public((select code from public.recruit_plans where id = q2))->>'error' is distinct from 'bad_join' then fails := fails || ' [39s disabled link]'; end if;
    declare h4 uuid; q4 uuid; begin
      insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e39, dd, '19:00', '20:00', '加班', 1) returning id into h4;
      q4 := (public.admin_save_plan(atok, e39, jsonb_build_object('shift_ids', jsonb_build_array(h4)))->>'id')::uuid;
      delete from public.shifts where id = h4;
      if (select disabled_at from public.recruit_plans where id = q4) is null then fails := fails || ' [39s2 deleted shift plan active]'; end if;
    end;
    -- 名單制：報名不選班次；管理員排入（直接錄取）、名額滿擋下、移出
    perform public.admin_recruit_settings(atok, '{"mode":"pool"}');
    if public.payroll_event_public('regress-join-39')->>'mode' <> 'pool' or jsonb_array_length(public.payroll_event_public('regress-join-39')->'shifts') <> 0 then fails := fails || ' [39t pool view]'; end if;
    if public.payroll_event_public(c39)->>'mode' <> 'pool' then fails := fails || ' [39u plan link in pool]'; end if;
    delete from public.application_shifts where application_id = ab;
    if (pg_temp.tapply(tb, 'regress-join-39', '{}'::jsonb)->>'ok')::boolean is not true or exists (select 1 from public.application_shifts where application_id = ab) then fails := fails || ' [39v pool apply]'; end if;
    r := public.admin_assign(atok, h2, array[ab], true);
    if (select status from public.application_shifts where application_id = ab and shift_id = h2) is distinct from 'accepted' then fails := fails || ' [39w assign ' || r::text || ']'; end if;
    r := public.admin_assign(atok, h1, array[ab], true);
    if jsonb_array_length(r->'full') <> 1 or exists (select 1 from public.application_shifts where application_id = ab and shift_id = h1) then fails := fails || ' [39x assign full ' || r::text || ']'; end if;
    perform public.admin_assign(atok, h2, array[ab], false);
    if exists (select 1 from public.application_shifts where application_id = ab and shift_id = h2) then fails := fails || ' [39y unassign]'; end if;
    if public.admin_assign('bad-token', h2, array[ab], true)->>'error' is distinct from 'session' then fails := fails || ' [39z assign session]'; end if;
    -- 報名前須綁 LINE
    update public.app_settings set value = null where key = 'line_basic_id';
    if public.admin_recruit_settings(atok, '{"require_line":"true"}')->>'error' is distinct from 'line_not_ready' then fails := fails || ' [39z2 line not ready]'; end if;
    update public.app_settings set value = '@regress' where key = 'line_basic_id';
    perform public.admin_recruit_settings(atok, '{"require_line":"true"}');
    if pg_temp.tapply(tb, 'regress-join-39', '{}'::jsonb)->>'error' is distinct from 'need_line' then fails := fails || ' [39za need line]'; end if;
    -- 權限：內部函式匿名不能呼叫、方案表匿名不能讀
    if has_function_privilege('anon', 'public.mail_flush()', 'execute') or has_function_privilege('anon', 'public.join_target(text)', 'execute')
       or has_table_privilege('anon', 'public.recruit_plans', 'select') then fails := fails || ' [39zb privileges]'; end if;
    update public.app_settings set value = coalesce(v_mode0, 'pick') where key = 'recruit_mode';
    update public.app_settings set value = coalesce(v_line0, 'false') where key = 'recruit_require_line';
  end;

  -- 40. 報名時同意勞動契約與保密條款：沒同意保密條款或契約不收；契約內容要和當下一致；錄取的班次一樣就直接生效、只錄取部分要重新確認；取消報名清掉
  declare e40 uuid; k1 uuid; k2 uuid; p40 uuid; t40 text := encode(extensions.gen_random_bytes(16), 'hex'); a40 uuid; h text; dd date := (now() at time zone 'Asia/Taipei')::date + 25; v_mode0 text := public.setting('recruit_mode'); v_line0 text := public.setting('recruit_require_line');
  begin
    perform public.admin_recruit_settings(atok, '{"mode":"pick","require_line":"false"}');
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate, recruiting, signup_code) values (emp, '回歸40', dd, dd, 200, true, 'regress-join-40') returning id into e40;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e40, dd, '09:00', '12:00', '進場', 2) returning id into k1;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e40, dd, '13:00', '17:00', '撤場', 2) returning id into k2;
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990400', '測試四十', '2000-01-01', 'test') returning id into p40;
    update public.people set bank_code = '822', bank_account = '123456789012' where id = p40;
    insert into public.people_documents(person_id, kind, path) select p40, k, p40 || '/' || k || '-x.jpg' from unnest(array['id_front','id_back','bankbook']) k;
    insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(t40, 'sha256'), 'hex'), p40, now() + interval '1 hour');
    if public.payroll_contract_preview('bad', 'regress-join-40', '{}')->>'error' is distinct from 'session' then fails := fails || ' [40a preview session]'; end if;
    r := public.payroll_contract_preview(t40, 'regress-join-40', jsonb_build_object('shift_ids', jsonb_build_array(k1, k2)));
    h := r->>'hash';
    if h is null or r->>'text' not like '%測試四十%' or r->>'nda_text' not like '%保密%' then fails := fails || ' [40b preview]'; end if;
    if public.payroll_apply(t40, 'regress-join-40', jsonb_build_object('shift_ids', jsonb_build_array(k1, k2), 'contract_hash', h))->>'error' is distinct from 'need_nda' then fails := fails || ' [40c need nda]'; end if;
    if public.payroll_apply(t40, 'regress-join-40', jsonb_build_object('shift_ids', jsonb_build_array(k1, k2), 'nda', true))->>'error' is distinct from 'need_contract' then fails := fails || ' [40d need contract]'; end if;
    if public.payroll_apply(t40, 'regress-join-40', jsonb_build_object('shift_ids', jsonb_build_array(k1), 'nda', true, 'contract_hash', h))->>'error' is distinct from 'contract_changed' then fails := fails || ' [40e other shifts hash]'; end if;
    r := public.payroll_apply(t40, 'regress-join-40', jsonb_build_object('shift_ids', jsonb_build_array(k1, k2), 'nda', true, 'contract_hash', h));
    select id into a40 from public.applications where event_id = e40 and person_id = p40;
    if (r->>'ok')::boolean is not true or (select apply_contract_hash from public.applications where id = a40) is distinct from h or (select nda_accepted_at from public.applications where id = a40) is null then fails := fails || ' [40f apply ' || r::text || ']'; end if;
    -- 只錄取一班：契約不同，不會自動生效
    perform public.admin_decide(atok, jsonb_build_array(jsonb_build_object('app', a40, 'shift', k1)), 'accepted');
    if (select contract_accepted_at from public.applications where id = a40) is not null then fails := fails || ' [40g partial auto accepted]'; end if;
    -- 兩班都錄取：和報名時一樣，直接生效
    perform public.admin_decide(atok, jsonb_build_array(jsonb_build_object('app', a40, 'shift', k2)), 'accepted');
    if (select contract_accepted_at from public.applications where id = a40) is distinct from (select apply_contract_at from public.applications where id = a40)
       or not exists (select 1 from public.contract_history where application_id = a40 and superseded_at is null and text_hash = h) then fails := fails || ' [40h full auto accept]'; end if;
    -- 之後地點改了：契約失效，要本人重新確認（不會被報名時的同意自動補回）
    update public.events set location = '新地點' where id = e40;
    if (select contract_accepted_at from public.applications where id = a40) is not null then fails := fails || ' [40i material change kept]'; end if;
    if has_function_privilege('anon', 'public.payroll_contract_text_for(uuid,uuid,uuid[])', 'execute') then fails := fails || ' [40j text_for anon]'; end if;
    -- 取消報名清掉同意；名單制報名沒有契約可同意，也會清掉之前的同意
    perform public.admin_decide(atok, jsonb_build_array(jsonb_build_object('app', a40, 'shift', k1), jsonb_build_object('app', a40, 'shift', k2)), 'rejected');
    perform public.payroll_withdraw(t40, 'regress-join-40');
    if (select apply_contract_hash from public.applications where id = a40) is not null then fails := fails || ' [40l withdraw kept consent]'; end if;
    perform pg_temp.tapply(t40, 'regress-join-40', jsonb_build_object('shift_ids', jsonb_build_array(k1, k2)));
    if (select apply_contract_hash from public.applications where id = a40) is null then fails := fails || ' [40m reapply consent]'; end if;
    perform public.admin_recruit_settings(atok, '{"mode":"pool"}');
    perform pg_temp.tapply(t40, 'regress-join-40', '{}'::jsonb);
    if (select apply_contract_hash from public.applications where id = a40) is not null then fails := fails || ' [40n pool kept consent]'; end if;
    update public.app_settings set value = coalesce(v_mode0, 'pick') where key = 'recruit_mode';
    update public.app_settings set value = coalesce(v_line0, 'false') where key = 'recruit_require_line';
  end;

  -- 41. 必要項目開關：Email 必填可關；LINE 必綁時沒綁不能在「我的資料」儲存；設定值檢查
  declare p41 uuid; t41 text := encode(extensions.gen_random_bytes(16), 'hex'); b41 jsonb := '{"phone":"0912345041","address":"台北市信義區信義里1鄰信義路1號","bank_code":"822","bank_account":"123456789041","bank_account_name":"測試四一"}';
  begin
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990411', '測試四一', '2000-01-01', 'test') returning id into p41;
    insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(t41, 'sha256'), 'hex'), p41, now() + interval '1 hour');
    perform public.admin_recruit_settings(atok, '{"require_line":"false","require_email":"true"}');
    if public.payroll_update_profile(t41, b41)->>'error' is distinct from 'no_email' then fails := fails || ' [41a email required]'; end if;
    perform public.admin_recruit_settings(atok, '{"require_email":"false"}');
    if (public.payroll_update_profile(t41, b41)->>'ok')::boolean is not true then fails := fails || ' [41b email optional]'; end if;
    if public.admin_recruit_settings(atok, '{"require_email":"x"}')->>'error' is distinct from 'bad_value' then fails := fails || ' [41c bad value]'; end if;
    update public.app_settings set value = '@regress' where key = 'line_basic_id';
    perform public.admin_recruit_settings(atok, '{"require_line":"true"}');
    if public.payroll_update_profile(t41, b41)->>'error' is distinct from 'need_line' then fails := fails || ' [41d need line]'; end if;
    if (public.payroll_profile(t41)->'profile'->>'require_line')::boolean is not true then fails := fails || ' [41e profile flag]'; end if;
    update public.people set line_user_id = 'Uregress41' where id = p41;
    if (public.payroll_update_profile(t41, b41 || '{"email":"r41@example.com"}')->>'ok')::boolean is not true then fails := fails || ' [41f linked save]'; end if;
    -- 設定值有錯時整筆不寫入
    perform public.admin_recruit_settings(atok, '{"mode":"pick"}');
    perform public.admin_recruit_settings(atok, '{"mode":"pool","require_email":"x"}');
    if public.recruit_mode() <> 'pick' then fails := fails || ' [41g partial settings]'; end if;
    perform public.admin_recruit_settings(atok, '{"require_line":"false","require_email":"true"}');
  end;

  -- 42. 剛簽到不到 30 分鐘就簽退要先確認；同時超過表定下班時只跳一次超時提醒（含剛簽到的說明），確認後記成 overtime
  declare e42 uuid; s42 uuid; p42 uuid; a42 uuid; t42 text := encode(extensions.gen_random_bytes(16), 'hex'); d42 date := (now() at time zone 'Asia/Taipei')::date;
  begin
    insert into public.events(employer_id, name, start_date, end_date) values (emp, '回歸42', d42 - 1, d42 + 1) returning id into e42;
    insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (e42, d42, '00:00', '23:59', 2) returning id into s42;
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990420', '測試四二', '2000-01-01', 'test') returning id into p42;
    insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(t42, 'sha256'), 'hex'), p42, now() + interval '1 hour');
    insert into public.applications(event_id, person_id, status) values (e42, p42, 'active') returning id into a42;
    insert into public.application_shifts(application_id, shift_id, status) values (a42, s42, 'accepted');
    insert into public.checkin_tickets(ticket_hash, event_id, expires_at) values (encode(extensions.digest('regress-t42', 'sha256'), 'hex'), e42, now() + interval '10 minutes');
    insert into public.attendance(person_id, event_id, work_date, clock_in, source, sched_in, sched_out) values (p42, e42, d42, now() - interval '5 minutes', 'qr', now() - interval '2 hours', now() + interval '3 hours');
    r := public.payroll_clock(t42, 'regress-t42', 'out');
    if r->'notice'->>'kind' is distinct from 'quick_out' or exists (select 1 from public.attendance where person_id = p42 and clock_out is not null) then fails := fails || ' [42a quick out ' || r::text || ']'; end if;
    -- 剛簽到但已超過表定下班：只跳超時提醒，文字含剛簽到說明；確認後記 overtime
    update public.attendance set sched_out = now() - interval '2 minutes' where person_id = p42;
    r := public.payroll_clock(t42, 'regress-t42', 'out');
    if r->'notice'->>'kind' is distinct from 'overtime' or r->'notice'->>'text' not like '%才簽到%' then fails := fails || ' [42b overtime first ' || r::text || ']'; end if;
    r := public.payroll_clock(t42, 'regress-t42', 'out', true);
    if (r->>'ok')::boolean is not true or (select out_notice from public.attendance where person_id = p42) is distinct from 'overtime' then fails := fails || ' [42c ack recorded ' || r::text || ']'; end if;
  end;

  -- 43. 遲到寬限：全站 5 分鐘時遲到 3 分鐘不跳提醒、工資從表定起算；這場改 0 分鐘後要確認；設定值檢查
  declare e43 uuid; s43 uuid; p43 uuid; a43 uuid; t43 text := encode(extensions.gen_random_bytes(16), 'hex'); att43 public.attendance; d43 date := (now() at time zone 'Asia/Taipei')::date;
  begin
    if public.admin_recruit_settings(atok, '{"late_grace":"61"}')->>'error' is distinct from 'bad_grace' then fails := fails || ' [43a bad grace]'; end if;
    perform public.admin_recruit_settings(atok, '{"late_grace":"5"}');
    insert into public.events(employer_id, name, start_date, end_date) values (emp, '回歸43', d43 - 1, d43 + 1) returning id into e43;
    insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (e43, ((now() at time zone 'Asia/Taipei') - interval '3 minutes')::date, ((now() at time zone 'Asia/Taipei') - interval '3 minutes')::time(0), ((now() at time zone 'Asia/Taipei') + interval '3 hours')::time(0), 2) returning id into s43;
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990430', '測試四三', '2000-01-01', 'test') returning id into p43;
    insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(t43, 'sha256'), 'hex'), p43, now() + interval '1 hour');
    insert into public.applications(event_id, person_id, status) values (e43, p43, 'active') returning id into a43;
    insert into public.application_shifts(application_id, shift_id, status) values (a43, s43, 'accepted');
    insert into public.checkin_tickets(ticket_hash, event_id, expires_at) values (encode(extensions.digest('regress-t43', 'sha256'), 'hex'), e43, now() + interval '10 minutes');
    r := public.payroll_clock(t43, 'regress-t43', 'in');
    if (r->>'ok')::boolean is not true then fails := fails || ' [43b in within grace ' || r::text || ']'; end if;
    select * into att43 from public.attendance where person_id = p43;
    if att43.grace_minutes <> 5 or public.att_pay_in(att43) <> att43.sched_in then fails := fails || ' [43c pay from sched]'; end if;
    perform public.admin_update_event(atok, e43, '{"late_grace_minutes":"0"}');
    delete from public.attendance where person_id = p43;
    r := public.payroll_clock(t43, 'regress-t43', 'in');
    if r->'notice'->>'kind' is distinct from 'late' then fails := fails || ' [43d late without grace ' || r::text || ']'; end if;
    -- 補登：跨夜下班算隔天、滿 4 小時帶休息、不滿不帶；時間格式錯整筆不建立
    update public.events set default_break_minutes = 30 where id = e43;
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990431', '測試四三乙', '2000-01-01', 'test');
    r := public.admin_add_attendance_times(atok, e43, 'Z999990431', d43, '22:00', '06:00');
    if (r->>'ok')::boolean is not true or (select clock_out - clock_in from public.attendance where id = (r->>'id')::uuid) <> interval '8 hours' or (r->>'break_minutes')::int <> 30 then fails := fails || ' [43e overnight ' || r::text || ']'; end if;
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990432', '測試四三丙', '2000-01-01', 'test');
    r := public.admin_add_attendance_times(atok, e43, 'Z999990432', d43, '10:00', '13:00');
    if (r->>'break_minutes')::int <> 0 then fails := fails || ' [43f short no break]'; end if;
    if public.admin_add_attendance_times(atok, e43, 'Z999990432', d43 + 1, '9:00', '') ->>'error' is distinct from 'bad_value'
       or exists (select 1 from public.attendance a join public.people p on p.id = a.person_id where p.national_id = 'Z999990432' and a.work_date = d43 + 1) then fails := fails || ' [43g bad time]'; end if;
    perform public.admin_recruit_settings(atok, '{"late_grace":"0"}');
  end;

  -- 44. 人員權限：新增帳號預設督導；督導看得到活動但看不到薪資單與金額、不能進人員／發薪／帳號管理；可看班表；管理員不能把自己降級；內部函式匿名不能呼叫
  declare sid44 uuid; stok44 text := encode(extensions.gen_random_bytes(16), 'hex'); ev44 uuid;
  begin
    insert into public.admins(username, password_hash) values ('regress-sup44', 'x') returning id into sid44;
    insert into public.admin_sessions(token_hash, admin_id, expires_at) values (encode(extensions.digest(stok44, 'sha256'), 'hex'), sid44, now() + interval '1 hour');
    select event_id into ev44 from public.payslips limit 1;
    if (select r.name from public.admins a join public.admin_roles r on r.id = a.role_id where a.id = sid44) <> '督導' then fails := fails || ' [44a default role]'; end if;
    r := public.admin_event(stok44, ev44);
    if (r->>'ok')::boolean is not true or jsonb_array_length(r->'payslips') <> 0 then fails := fails || ' [44b sup event]'; end if;
    if public.admin_people(stok44)->>'error' is distinct from 'session' or public.admin_payout(stok44, ev44)->>'error' is distinct from 'session'
       or public.admin_list_admins(stok44)->>'error' is distinct from 'session' or public.admin_generate_payslips(stok44, ev44)->>'error' is distinct from 'session' then fails := fails || ' [44c sup denied]'; end if;
    if (public.admin_calendar(stok44, current_date, current_date + 7)->>'ok')::boolean is not true then fails := fails || ' [44d sup calendar]'; end if;
    if exists (select 1 from jsonb_array_elements(public.admin_overview(stok44)->'events') x where x ? 'net_sum') then fails := fails || ' [44e net leak]'; end if;
    if public.admin_set_admin_role(atok, 'regression-admin', (select id from public.admin_roles where name = '督導'))->>'error' is distinct from 'self' then fails := fails || ' [44f self demote]'; end if;
    if public.admin_save_role(atok, jsonb_build_object('id', (select id from public.admin_roles where is_full limit 1), 'perms', '[]'::jsonb))->>'error' is distinct from 'builtin' then fails := fails || ' [44g builtin]'; end if;
    if public.admin_save_role(atok, '{"name":"x44","perms":["nope"]}')->>'error' is distinct from 'bad_perms' then fails := fails || ' [44h bad perm]'; end if;
    if has_function_privilege('anon', 'public.admin_event_core(text,uuid)', 'execute') or has_function_privilege('anon', 'public.admin_actor(text,text)', 'execute') then fails := fails || ' [44i core anon]'; end if;
  end;

  -- 45：修改出勤依新時間重算提早／遲到／超時與核准；QR 頁名單逐段列班次並含昨天開始的跨夜班
  declare e45 uuid; p45 uuid; h1 uuid; h2 uuid; hn uuid; ho uuid; ap45 uuid; att45 uuid; d45 date := (now() at time zone 'Asia/Taipei')::date; ro jsonb;
  begin
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate) values (emp, '回歸45', d45 - 1, d45, 200) returning id into e45;
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990451', '測試四五', '2000-01-01', 'test') returning id into p45;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e45, d45, '01:00', '02:00', 'A', 1) returning id into h1;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e45, d45, '23:00', '23:30', 'B', 1) returning id into h2;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e45, d45 - 1, '23:59', '23:58', 'N', 1) returning id into hn;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e45, d45 - 1, '08:00', '12:00', 'O', 1) returning id into ho;
    insert into public.applications(event_id, person_id, status) values (e45, p45, 'active') returning id into ap45;
    insert into public.application_shifts(application_id, shift_id, status) values (ap45, h1, 'accepted'), (ap45, h2, 'accepted');
    ro := public.checkin_roster(e45);
    if ro->0->>'sched' is distinct from '01:00–02:00、23:00–23:30' then fails := fails || ' [45a segments]'; end if;
    delete from public.application_shifts where application_id = ap45;
    insert into public.application_shifts(application_id, shift_id, status) values (ap45, ho, 'accepted');
    if jsonb_array_length(public.checkin_roster(e45)) <> 0 then fails := fails || ' [45b yesterday day shift]'; end if;
    insert into public.application_shifts(application_id, shift_id, status) values (ap45, hn, 'accepted');
    ro := public.checkin_roster(e45);
    if jsonb_array_length(ro) <> 1 or ro->0->>'sched' is distinct from '23:59–23:58' then fails := fails || ' [45c overnight]'; end if;
    insert into public.attendance(person_id, event_id, work_date, clock_in, clock_out, source, sched_in, sched_out, in_notice, in_notice_minutes, grace_minutes, early_approved_at, ot_approved_at, out_notice, out_notice_minutes)
    values (p45, e45, d45, (d45 + time '09:30') at time zone 'Asia/Taipei', (d45 + time '19:00') at time zone 'Asia/Taipei', 'qr', (d45 + time '10:00') at time zone 'Asia/Taipei', (d45 + time '18:00') at time zone 'Asia/Taipei', 'early', 30, 5, now(), now(), 'overtime', 60) returning id into att45;
    perform public.admin_set_attendance(atok, att45, jsonb_build_object('clock_in', d45 || ' 10:20', 'clock_out', d45 || ' 17:00'));
    if (select in_notice || in_notice_minutes || coalesce(out_notice,'-') || (early_approved_at is null)::text || (ot_approved_at is null)::text from public.attendance where id = att45) is distinct from 'late20-truetrue' then fails := fails || ' [45d recompute]'; end if;
    perform public.admin_set_attendance(atok, att45, jsonb_build_object('clock_in', d45 || ' 10:04', 'clock_out', d45 || ' 18:30'));
    if (select coalesce(in_notice,'-') || out_notice || out_notice_minutes from public.attendance where id = att45) is distinct from '-overtime30' then fails := fails || ' [45e grace/overtime]'; end if;
    update public.attendance set ot_approved_at = now() where id = att45;
    perform public.admin_set_attendance(atok, att45, jsonb_build_object('clock_in', d45 || ' 09:00', 'clock_out', d45 || ' 18:30'));
    if (select in_notice || in_notice_minutes || (ot_approved_at is not null)::text || (early_approved_at is null)::text from public.attendance where id = att45) is distinct from 'early60truetrue' then fails := fails || ' [45f keep unchanged approval]'; end if;
  end;

  -- 46：督導（活動權限）看不到時薪、投保薪資、電話、完整身分證；不能改薪資欄位、看契約、記名冊匯出；只有今日權限只能看今天的活動
  declare e46 uuid; e46o uuid; p46 uuid; h46 uuid; ap46 uuid; stok46 text := encode(extensions.gen_random_bytes(16), 'hex'); d46 date := (now() at time zone 'Asia/Taipei')::date; t46 text; perms46 text[];
  begin
    insert into public.admins(username, password_hash, role_id) values ('regression-sup46', 'x', (select id from public.admin_roles where name = '督導'));
    insert into public.admin_sessions(token_hash, admin_id, expires_at) select encode(extensions.digest(stok46, 'sha256'), 'hex'), id, now() + interval '1 hour' from public.admins where username = 'regression-sup46';
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate, insured_salary, recruiting, signup_code) values (emp, '回歸46', d46, d46, 233, 27470, true, 'regress-46') returning id into e46;
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate) values (emp, '回歸46舊', d46 - 30, d46 - 30, 200) returning id into e46o;
    insert into public.people(national_id, name, birth_date, profile_source, phone, email) values ('Z999990461', '測試四六', '2000-01-01', 'test', '0912345678', 'r46@example.com') returning id into p46;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount, rate) values (e46, d46, '10:00', '12:00', 'A', 2, 250) returning id into h46;
    insert into public.applications(event_id, person_id, status) values (e46, p46, 'active') returning id into ap46;
    insert into public.application_shifts(application_id, shift_id, status) values (ap46, h46, 'accepted');
    insert into public.event_staff(event_id, person_id) values (e46, p46) on conflict do nothing;
    insert into public.attendance(person_id, event_id, work_date, clock_in, source) values (p46, e46, d46, now() - interval '1 hour', 'qr');
    foreach t46 in array array[public.admin_recruit(stok46, e46)::text, public.admin_attendance(stok46, e46)::text, public.admin_event_staff(stok46, e46)::text, public.admin_event(stok46, e46)::text, public.admin_calendar(stok46, d46, d46)::text] loop
      if t46 like '%0912345678%' or t46 like '%Z999990461%' or t46 like '%27470%' or t46 like '%"rate"%' or t46 like '%default_hourly_rate%' or t46 like '%r46@example.com%' then fails := fails || ' [46a leak]'; end if;
      if t46 like '%"ok": false%' then fails := fails || ' [46a denied]'; end if;
    end loop;
    if public.admin_recruit(atok, e46)::text not like '%Z999990461%' or public.admin_recruit(atok, e46)::text not like '%"rate": 250%' then fails := fails || ' [46b admin view]'; end if;
    perform public.admin_update_event(stok46, e46, jsonb_build_object('default_hourly_rate', 999, 'insured_salary', 1, 'name', '回歸46改'));
    if (select default_hourly_rate::int || '|' || insured_salary::int || '|' || name from public.events where id = e46) <> '233|27470|回歸46改' then fails := fails || ' [46c pay fields]'; end if;
    perform public.admin_save_shifts(stok46, e46, h46, jsonb_build_object('work_date', d46, 'start', '10:00', 'end', '13:00', 'headcount', 2, 'rate', 999));
    if (select rate::int || '|' || end_time from public.shifts where id = h46) <> '250|13:00:00' then fails := fails || ' [46d shift rate]'; end if;
    if public.admin_contract(stok46, ap46)->>'error' is distinct from 'session' then fails := fails || ' [46e contract]'; end if;
    if public.admin_log_export(stok46, 'insurance_roster', 1, '{}')->>'error' is distinct from 'session' or (public.admin_log_export(stok46, 'accepted_list', 1, '{}')->>'ok')::boolean is not true then fails := fails || ' [46f export]'; end if;
    if (public.admin_overview(stok46)->'employer') ? 'tax_id' then fails := fails || ' [46g employer]'; end if;
    select perms into perms46 from public.admin_roles where name = '督導';
    update public.admin_roles set perms = array['today'] where name = '督導';
    if public.admin_attendance(stok46, e46o)->>'error' is distinct from 'not_today' or public.admin_event_staff(stok46, e46o)->>'error' is distinct from 'not_today'
       or public.admin_checkin_roster(stok46, e46o)->>'error' is distinct from 'not_today' then fails := fails || ' [46h today scope]'; end if;
    if (public.admin_attendance(stok46, e46)->>'ok')::boolean is not true then fails := fails || ' [46i today ok]'; end if;
    -- 還原督導權限，後面幾組（54、57、58）要用原本的督導
    update public.admin_roles set perms = perms46 where name = '督導';
    if has_function_privilege('anon', 'public.admin_recruit_core(text,uuid)', 'execute') or has_function_privilege('anon', 'public.admin_redact(text,jsonb)', 'execute')
       or not has_function_privilege('anon', 'public.admin_recruit(text,uuid)', 'execute') then fails := fails || ' [46j grants]'; end if;
    delete from public.attendance where event_id = e46;
    if (public.admin_add_attendance_times(atok, e46, p46::text, d46, '10:00', '')->>'ok')::boolean is not true then fails := fails || ' [46k add by id]'; end if;
  end;

  -- 47：Email 通知開關：只開錄取時不寄提醒；打開後提醒、未簽退複製 Email 版；寄送依優先順序；關閉後未寄的標為不寄
  declare e47 uuid; p47 uuid; h47 uuid; ap47 uuid; at47 uuid; d47 date := (now() at time zone 'Asia/Taipei')::date;
    v_url0 text := public.setting('mail_webapp_url'); v_key0 text := public.setting('mail_key'); v_on0 text := public.setting('mail_notify'); v_kinds0 text := public.setting('mail_notify_kinds');
  begin
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate) values (emp, '回歸47', d47, d47 + 1, 200) returning id into e47;
    insert into public.people(national_id, name, birth_date, profile_source, email) values ('Z999990471', '測試四七', '2000-01-01', 'test', 'r47@example.com') returning id into p47;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e47, d47 + 1, '10:00', '12:00', 'A', 5) returning id into h47;
    insert into public.applications(event_id, person_id, status) values (e47, p47, 'active') returning id into ap47;
    if public.admin_mail_notify('bad', null)->>'error' is distinct from 'session' then fails := fails || ' [47a session]'; end if;
    if public.admin_mail_notify(atok, '{"enabled":true,"kinds":["x"]}')->>'error' is distinct from 'bad_kinds' then fails := fails || ' [47b bad kind]'; end if;
    perform public.admin_mail_notify(atok, '{"enabled":true,"kinds":["accepted"]}');
    insert into public.application_shifts(application_id, shift_id, status) values (ap47, h47, 'accepted');
    if not exists (select 1 from public.notifications where person_id = p47 and kind = 'accepted' and channel = 'mail') then fails := fails || ' [47c accept mail]'; end if;
    perform public.notify_enqueue_reminders();
    if exists (select 1 from public.notifications where person_id = p47 and kind = 'reminder' and channel = 'mail') then fails := fails || ' [47d reminder off]'; end if;
    delete from public.notifications where person_id = p47 and kind = 'reminder';
    perform public.admin_mail_notify(atok, '{"enabled":true,"kinds":["accepted","reminder","checkout","payslip","docs"]}');
    perform public.notify_enqueue_reminders();
    if (select count(*) from public.notifications where person_id = p47 and kind = 'reminder' and channel = 'mail' and body like '%回歸47%') <> 1 then fails := fails || ' [47e reminder mail]'; end if;
    insert into public.attendance(person_id, event_id, work_date, clock_in, source) values (p47, e47, d47, now() - interval '11 hours', 'qr') returning id into at47;
    perform public.notify_enqueue_checkout();
    if (select count(*) from public.notifications where ref_id = at47 and kind = 'checkout' and channel = 'mail') <> 1 then fails := fails || ' [47f checkout mail]'; end if;
    update public.app_settings set value = 'https://example.invalid/exec' where key = 'mail_webapp_url';
    update public.app_settings set value = 'regression-mail-key' where key = 'mail_key';
    update public.notifications set send_after = now() where person_id = p47 and channel = 'mail';
    perform public.mail_flush();
    if exists (select 1 from public.notifications where person_id = p47 and channel = 'mail' and status <> 'sending') then fails := fails || ' [47g sending]'; end if;
    if not exists (select 1 from public.notifications where person_id = p47 and channel = 'mail' and kind = 'checkout' and body like '測試四七 你好%簽退%') then fails := fails || ' [47h checkout text]'; end if;
    insert into public.notifications(person_id, event_id, kind, channel, dedupe_key) values (p47, e47, 'docs', 'mail', 'mail:docs:test47');
    perform public.admin_mail_notify(atok, '{"enabled":false,"kinds":["accepted"]}');
    if (select status || error from public.notifications where dedupe_key = 'mail:docs:test47') <> 'skippeddisabled' then fails := fails || ' [47i disable]'; end if;
    if has_function_privilege('anon', 'public.mail_mirror(text)', 'execute') or has_function_privilege('anon', 'public.mail_kind_on(text)', 'execute') then fails := fails || ' [47j grants]'; end if;
    update public.app_settings set value = v_url0 where key = 'mail_webapp_url';
    update public.app_settings set value = v_key0 where key = 'mail_key';
    update public.app_settings set value = v_on0 where key = 'mail_notify';
    update public.app_settings set value = v_kinds0 where key = 'mail_notify_kinds';
  end;

  -- 48：權限第二輪：今日權限不能看昨天已結束的活動（跨夜班除外）；人員權限看不到薪資金額；匯入要人員＋活動薪資權限；概覽與更新回應不帶發薪日；排程函式不給 anon
  declare ey48 uuid; eo48 uuid; p48 uuid; rid48 uuid; stok48 text := encode(extensions.gen_random_bytes(16), 'hex'); d48 date := (now() at time zone 'Asia/Taipei')::date; r48 jsonb;
  begin
    insert into public.admin_roles(name, perms) values ('回歸48', array['today']) returning id into rid48;
    insert into public.admins(username, password_hash, role_id) values ('regression-r48', 'x', rid48);
    insert into public.admin_sessions(token_hash, admin_id, expires_at) select encode(extensions.digest(stok48, 'sha256'), 'hex'), id, now() + interval '1 hour' from public.admins where username = 'regression-r48';
    insert into public.events(employer_id, name, start_date, end_date) values (emp, '回歸48昨', d48 - 1, d48 - 1) returning id into ey48;
    insert into public.events(employer_id, name, start_date, end_date) values (emp, '回歸48夜', d48 - 1, d48 - 1) returning id into eo48;
    insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (eo48, d48 - 1, '23:59', '23:58', 1);
    if public.admin_attendance(stok48, ey48)->>'error' is distinct from 'not_today' then fails := fails || ' [48a yesterday]'; end if;
    if (public.admin_attendance(stok48, eo48)->>'ok')::boolean is not true then fails := fails || ' [48b overnight]'; end if;
    update public.admin_roles set perms = array['people'] where id = rid48;
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990481', '測試四八', '2000-01-01', 'test') returning id into p48;
    insert into public.payslips(person_id, event_id, status, gross, net) values (p48, ey48, 'draft', 1000, 900);
    r48 := public.admin_person(stok48, p48);
    if r48::text like '%"net"%' or r48::text like '%"gross"%' or r48::text not like '%Z999990481%' then fails := fails || ' [48c person pay]'; end if;
    update public.admin_roles set perms = array['import', 'people'] where id = rid48;
    if public.admin_ai_import(stok48, '{}'::jsonb, null, false)->>'error' is distinct from 'need_perm' then fails := fails || ' [48d import]'; end if;
    update public.admin_roles set perms = array['events'] where id = rid48;
    if exists (select 1 from jsonb_array_elements(public.admin_overview(stok48)->'events') x where x ? 'pay_date') then fails := fails || ' [48e overview pay_date]'; end if;
    if (public.admin_update_event(stok48, ey48, '{"name":"回歸48改"}')->>'pay_date') is not null then fails := fails || ' [48f update pay_date]'; end if;
    if public.rbac_redact('{"a":[{"has_email":true,"missing":["x"],"name":"n"}]}', true, false, true)::text <> '{"a": [{"name": "n"}]}' then fails := fails || ' [48g redact]'; end if;
    if has_function_privilege('anon', 'public.admin_person_core(text,uuid)', 'execute') or not has_function_privilege('anon', 'public.admin_person(text,uuid)', 'execute')
       or has_function_privilege('anon', 'public.notify_tick()', 'execute') or has_function_privilege('anon', 'public.notify_enqueue_reminders()', 'execute') then fails := fails || ' [48h grants]'; end if;
  end;

  -- 49：LINE 登入綁定：一次性 state（雜湊、10 分鐘、用過即失效、每人最多 5 個）、綁定會把同一個 LINE 從別人身上移過來、設定先檢查再寫入、權限
  declare p49 uuid; p49b uuid; t49 text := encode(extensions.gen_random_bytes(16), 'hex'); h49 text := encode(extensions.digest('state49', 'sha256'), 'hex'); r49 jsonb; i49 int;
    u49 text := 'U' || repeat('a', 32); v_m49 text := public.setting('line_bind_method'); v_b49 text := public.setting('line_basic_id');
  begin
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990491', '測試四九', '2000-01-01', 'test') returning id into p49;
    insert into public.people(national_id, name, birth_date, profile_source, line_user_id) values ('Z999990492', '測試四九乙', '2000-01-01', 'test', u49) returning id into p49b;
    insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(t49, 'sha256'), 'hex'), p49, now() + interval '1 hour');
    if public.line_login_start('bad', h49, repeat('v', 50), repeat('n', 20), '{}')->>'error' is distinct from 'session' then fails := fails || ' [49a session]'; end if;
    if public.line_login_start(t49, 'nothex', repeat('v', 50), repeat('n', 20), '{}')->>'error' is distinct from 'bad_request' then fails := fails || ' [49b bad]'; end if;
    if (public.line_login_start(t49, h49, repeat('v', 50), repeat('n', 20), '{"to":"docs"}')->>'ok')::boolean is not true then fails := fails || ' [49c start]'; end if;
    r49 := public.line_login_take(h49);
    if r49 ? 'person_id' or r49->>'verifier' <> repeat('v', 50) or r49->'return_to'->>'to' <> 'docs' then fails := fails || ' [49d take]'; end if;
    if public.line_login_take(h49)->>'error' is distinct from 'expired' then fails := fails || ' [49e one-time]'; end if;
    for i49 in 1..5 loop perform public.line_login_start(t49, encode(extensions.digest('s' || i49, 'sha256'), 'hex'), repeat('v', 50), repeat('n', 20), '{}'); end loop;
    if public.line_login_start(t49, encode(extensions.digest('s6', 'sha256'), 'hex'), repeat('v', 50), repeat('n', 20), '{}')->>'error' is distinct from 'too_many' then fails := fails || ' [49f limit]'; end if;
    insert into public.line_login_states(state_hash, person_id, code_verifier, nonce, expires_at) values (encode(extensions.digest('old', 'sha256'), 'hex'), p49, repeat('v', 50), repeat('n', 20), now() - interval '1 minute');
    if public.line_login_take(encode(extensions.digest('old', 'sha256'), 'hex'))->>'error' is distinct from 'expired' then fails := fails || ' [49g expired]'; end if;
    if public.line_bind_person(p49, 'bad')->>'error' is distinct from 'bad_user' then fails := fails || ' [49h bad user]'; end if;
    r49 := public.line_bind_person(p49, u49);
    if (r49->>'ok')::boolean is not true or (select line_user_id from public.people where id = p49) <> u49 or (select line_user_id from public.people where id = p49b) is not null then fails := fails || ' [49i bind moves]'; end if;
    r49 := public.admin_line_settings(atok, '{"bind_method":"x","basic_id":"@zzz999"}');
    if r49->>'error' is distinct from 'bad_method' or public.setting('line_basic_id') = '@zzz999' then fails := fails || ' [49j validate first]'; end if;
    perform public.admin_line_settings(atok, '{"bind_method":"login"}');
    if public.payroll_line_status(t49)->>'method' <> 'login' then fails := fails || ' [49k method]'; end if;
    if has_function_privilege('anon', 'public.line_login_take(text)', 'execute') or has_function_privilege('anon', 'public.line_bind_person(uuid,text)', 'execute') or has_table_privilege('anon', 'public.line_login_states', 'select') then fails := fails || ' [49l grants]'; end if;
    update public.app_settings set value = v_m49 where key = 'line_bind_method';
    update public.app_settings set value = v_b49 where key = 'line_basic_id';
  end;

  -- 50：LINE 登入回呼不直接綁定：驗證後記下 LINE 身分與完成碼，只有發起綁定的同一個工讀生登入才能完成（防登入 CSRF）
  declare p50 uuid; q50 uuid; t50 text := encode(extensions.gen_random_bytes(16), 'hex'); tq50 text := encode(extensions.gen_random_bytes(16), 'hex'); h50 text := encode(extensions.digest('state50', 'sha256'), 'hex');
    f50 text := repeat('F', 43); fh50 text := encode(extensions.digest(repeat('F', 43), 'sha256'), 'hex'); u50 text := 'U' || repeat('b', 32); r50 jsonb;
  begin
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990501', '測試五十', '2000-01-01', 'test') returning id into p50;
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990502', '測試五十乙', '2000-01-01', 'test') returning id into q50;
    insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(t50, 'sha256'), 'hex'), p50, now() + interval '1 hour'), (encode(extensions.digest(tq50, 'sha256'), 'hex'), q50, now() + interval '1 hour');
    perform public.line_login_start(t50, h50, repeat('v', 50), repeat('n', 20), '{}');
    if public.line_login_take(h50) ? 'person_id' then fails := fails || ' [50a no person in take]'; end if;
    if public.line_login_take(h50)->>'error' is distinct from 'expired' then fails := fails || ' [50b take once]'; end if;
    if (public.line_login_verified(h50, u50, fh50)->>'ok')::boolean is not true then fails := fails || ' [50c verified]'; end if;
    if public.line_login_verified(h50, u50, fh50)->>'error' is distinct from 'expired' then fails := fails || ' [50d verified once]'; end if;
    if public.payroll_line_login_finish(tq50, f50)->>'error' is distinct from 'mismatch' then fails := fails || ' [50e mismatch]'; end if;
    if (select line_user_id from public.people where id = q50) is not null then fails := fails || ' [50f other bound]'; end if;
    if public.payroll_line_login_finish('bad', f50)->>'error' is distinct from 'session' then fails := fails || ' [50g session]'; end if;
    r50 := public.payroll_line_login_finish(t50, f50);
    if (r50->>'ok')::boolean is not true or (select line_user_id from public.people where id = p50) <> u50 then fails := fails || ' [50h finish]'; end if;
    if public.payroll_line_login_finish(t50, f50)->>'error' is distinct from 'expired' then fails := fails || ' [50i finish once]'; end if;
    if has_function_privilege('anon', 'public.line_login_verified(text,text,text)', 'execute') or not has_function_privilege('anon', 'public.payroll_line_login_finish(text,text)', 'execute') then fails := fails || ' [50j grants]'; end if;
  end;

  -- 51：活動人員資料下載附薪資欄：有活動薪資權限才有（未作廢薪資單的實發合計），只有人員權限的看不到
  declare stok51 text := encode(extensions.gen_random_bytes(16), 'hex'); r51 jsonb;
  begin
    insert into public.payslips(person_id, event_id, gross, net, deductions, status) values (p3, ev, 50, 50, 0, 'draft'), (p3, ev, 999, 999, 0, 'void'), (p3, ev, null, null, 0, 'draft');
    r51 := public.admin_event_people_export(atok, ev);
    if (r51->>'pay')::boolean is not true or (select (x->>'net')::numeric from jsonb_array_elements(r51->'rows') x where (x->>'person_id')::uuid = p3) is distinct from 150 then fails := fails || ' [51a full net sum]'; end if;
    if (select detail->>'with_pay' from public.audit_log where action = 'export_event_people' and actor = 'regression-admin' and row_id = ev order by id desc limit 1) is distinct from 'true' then fails := fails || ' [51c audit with_pay]'; end if;
    insert into public.admin_roles(name, perms) values ('回歸51人員', array['people']);
    insert into public.admins(username, password_hash, role_id) values ('regression-ppl51', 'x', (select id from public.admin_roles where name = '回歸51人員'));
    insert into public.admin_sessions(token_hash, admin_id, expires_at) select encode(extensions.digest(stok51, 'sha256'), 'hex'), id, now() + interval '1 hour' from public.admins where username = 'regression-ppl51';
    r51 := public.admin_event_people_export(stok51, ev);
    if (r51->>'ok')::boolean is not true or (r51->>'pay')::boolean or exists (select 1 from jsonb_array_elements(r51->'rows') x where x->>'net' is not null) then fails := fails || ' [51b people-only no net]'; end if;
    if (select detail->>'with_pay' from public.audit_log where action = 'export_event_people' and actor = 'regression-ppl51' order by id desc limit 1) is distinct from 'false' then fails := fails || ' [51d audit no pay]'; end if;
  end;

  -- 52：戶名比對容許造字說明括號、全形符號、空白與附加英文拼音；其他差異（別人、備註、字不同）仍算非本人
  if not (public.payee_is_self('測芃甲', '測芃(芝-之+凡)甲') and public.payee_is_self('測妤', '測妤（女＋予）') and public.payee_is_self('測試勲', '測試勲(動+杰−木)')
     and public.payee_is_self('測試丙', '測試丙 TEST CE SHI BING') and public.payee_is_self('黄試', '(昔-日+田+八)黄試') and public.payee_is_self('王小美', ' 王小美 ')) then fails := fails || ' [52a tolerant]'; end if;
  if public.payee_is_self('王小明', '李大華（母親）') or public.payee_is_self('王小明', '王小明(已提前撥款)') or public.payee_is_self('測啓試', '測啟試')
     or public.payee_is_self('測小試', 'CE XIAO SHI') or public.payee_is_self('', '') or public.payee_is_self('王小明', '王小明(媽媽+爸爸)王大')
     or public.payee_is_self('王小明', '王小明(媽媽+爸爸)') or public.payee_is_self('王小明', '王小明（媽媽＋爸爸）') or public.payee_is_self('王小明', '王小明A')
     or public.payee_is_self('王小明', '王小明-') or public.payee_is_self('王小明', '王小明 MOM') or public.payee_is_self('王小明', '王小明 MOM DAD AUNT UNCLE BOB') then fails := fails || ' [52b strict]'; end if;
  if has_function_privilege('anon', 'public.payee_is_self(text,text)', 'execute') or has_function_privilege('authenticated', 'public.payee_is_self(text,text)', 'execute') then fails := fails || ' [52c grants]'; end if;

  -- 53：今日現場保留昨天／今天的班次到下班後 6 小時（含跨夜班）；清單判斷與今日權限的存取判斷一致
  declare n53 timestamp := now() at time zone 'Asia/Taipei'; ov53 jsonb; stok53 text := encode(extensions.gen_random_bytes(16), 'hex');
    c53 record; e53 uuid; s53 timestamp; w53 boolean;
  begin
    insert into public.admin_roles(name, perms) values ('回歸53今日', array['today']);
    insert into public.admins(username, password_hash, role_id) values ('regression-today53', 'x', (select id from public.admin_roles where name = '回歸53今日'));
    insert into public.admin_sessions(token_hash, admin_id, expires_at) select encode(extensions.digest(stok53, 'sha256'), 'hex'), id, now() + interval '1 hour' from public.admins where username = 'regression-today53';
    -- 每班 1 小時；依現在時間往回推下班時間，跨過午夜就是跨夜班。活動日期設在前天，排除「今天在活動期間」的判斷
    for c53 in select * from (values ('下班7小時', interval '-7 hours', false), ('下班6小時1分', interval '-6 hours -1 minute', false), ('下班剛好6小時', interval '-6 hours', true),
        ('下班5小時', interval '-5 hours', true), ('上班中', interval '1 hour', true)) v(label, ends, expect) loop
      s53 := n53 + c53.ends - interval '1 hour';
      insert into public.events(employer_id, name, start_date, end_date) select id, '回歸53' || c53.label, n53::date - 2, n53::date - 2 from public.employers order by created_at limit 1 returning id into e53;
      insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (e53, s53::date, s53::time, (s53 + interval '1 hour')::time, 1);
      ov53 := public.admin_overview(atok);
      w53 := (select (x->>'shift_window')::boolean from jsonb_array_elements(ov53->'events') x where x->>'id' = e53::text);
      if w53 is distinct from c53.expect then fails := fails || ' [53 ' || c53.label || ']'; end if;
      if w53 is distinct from public.admin_event_scope_ok(stok53, e53) then fails := fails || ' [53 list vs access ' || c53.label || ']'; end if;
    end loop;
  end;

  -- 54：活動發薪方式：現金活動不需要匯款帳戶與存摺封面；新薪資單預設現金；沒有活動薪資權限不能改發薪方式
  declare e54 uuid; p54 uuid; r54 jsonb; c54 jsonb; stok54 text := encode(extensions.gen_random_bytes(16), 'hex');
  begin
    r54 := public.admin_create_event(atok, jsonb_build_object('name', '回歸54現金', 'start_date', v_today + 40, 'pay_method', 'cash'));
    e54 := (r54->>'id')::uuid;
    if (select pay_method from public.events where id = e54) <> 'cash' then fails := fails || ' [54a create cash]'; end if;
    if public.admin_create_event(atok, jsonb_build_object('name', '回歸54錯', 'start_date', v_today + 40, 'pay_method', 'cheque'))->>'error' is distinct from 'bad_pay_method' then fails := fails || ' [54b bad method]'; end if;
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990541', '測試五四', '2000-01-01', 'test') returning id into p54;
    insert into public.people_documents(person_id, kind, path) values (p54, 'id_front', p54 || '/id_front-1.jpg'), (p54, 'id_back', p54 || '/id_back-1.jpg');
    if public.person_missing_docs(p54, false) <> '[]'::jsonb or public.person_missing_docs(p54, true) <> '["bankbook"]'::jsonb then fails := fails || ' [54c missing docs]'; end if;
    insert into public.payslips(person_id, event_id, gross, net, deductions, status) values (p54, e54, 100, 100, 0, 'published');
    if (select pay_method from public.payslips where person_id = p54 and event_id = e54) <> 'cash' then fails := fails || ' [54d slip cash]'; end if;
    if public.person_needs_bank(p54) or public.person_incomplete(p54) is not null then fails := fails || ' [54e cash only complete]'; end if;
    c54 := public.payroll_clean_profile(jsonb_build_object('phone', '0912345678', 'address', '台北市中正區某某里1鄰測試路1號', 'email', 'a@b.co'), '測試五四', true);
    if c54 ? 'error' or c54->>'bank_account' is not null then fails := fails || ' [54f optional bank]'; end if;
    if public.payroll_clean_profile(jsonb_build_object('phone', '0912345678', 'address', '台北市中正區某某里1鄰測試路1號', 'email', 'a@b.co', 'bank_code', '822'), '測試五四', true)->>'error' is distinct from 'bad_bank_account'
       or public.payroll_clean_profile(jsonb_build_object('phone', '0912345678', 'address', '台北市中正區某某里1鄰測試路1號', 'email', 'a@b.co'), '測試五四')->>'error' is distinct from 'bad_bank_code' then fails := fails || ' [54g bank still checked]'; end if;
    update public.payslips set pay_method = 'transfer' where person_id = p54 and event_id = e54;
    if not public.person_needs_bank(p54) or (public.person_incomplete(p54)->>'bank')::boolean is not true then fails := fails || ' [54h transfer needs bank]'; end if;
    insert into public.admins(username, password_hash, role_id) values ('regression-sup54', 'x', (select id from public.admin_roles where name = '督導'));
    insert into public.admin_sessions(token_hash, admin_id, expires_at) select encode(extensions.digest(stok54, 'sha256'), 'hex'), id, now() + interval '1 hour' from public.admins where username = 'regression-sup54';
    perform public.admin_update_event(stok54, e54, jsonb_build_object('pay_method', 'transfer'));
    if (select pay_method from public.events where id = e54) <> 'cash' then fails := fails || ' [54i sup cannot change]'; end if;
    perform public.admin_update_event(atok, e54, jsonb_build_object('pay_method', 'transfer'));
    if (select pay_method from public.events where id = e54) <> 'transfer' then fails := fails || ' [54j admin change]'; end if;
    if has_function_privilege('anon', 'public.person_needs_bank(uuid)', 'execute') or has_function_privilege('anon', 'public.payroll_clean_profile(jsonb,text,boolean)', 'execute')
       or has_function_privilege('anon', 'public.person_missing_docs(uuid)', 'execute') or has_function_privilege('anon', 'public.person_missing_docs(uuid,boolean)', 'execute') then fails := fails || ' [54k grants]'; end if;
    -- 只參加現金活動、沒有匯款帳戶的人：報名轉帳活動要先填帳戶；報名現金活動不用
    declare t54 text := encode(extensions.gen_random_bytes(16), 'hex'); et54 uuid; ec54 uuid; d54 date := v_today + 41;
    begin
      insert into public.people_documents(person_id, kind, path) values (p54, 'bankbook', p54 || '/bankbook-1.jpg');
      insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(t54, 'sha256'), 'hex'), p54, now() + interval '1 hour');
      insert into public.events(employer_id, name, start_date, end_date, recruiting, signup_code, pay_method) values (emp, '回歸54轉帳', d54, d54, true, 'regress-join-54t', 'transfer') returning id into et54;
      insert into public.events(employer_id, name, start_date, end_date, recruiting, signup_code, pay_method) values (emp, '回歸54現金報名', d54, d54, true, 'regress-join-54c', 'cash') returning id into ec54;
      if public.payroll_apply(t54, 'regress-join-54t', '{"nda": true}'::jsonb)->>'error' is distinct from 'missing_bank' then fails := fails || ' [54l transfer needs bank]'; end if;
      if public.payroll_apply(t54, 'regress-join-54c', '{"nda": true}'::jsonb)->>'error' = 'missing_bank' then fails := fails || ' [54m cash no bank]'; end if;
    end;
    -- 現金活動重算薪資單：沒有匯款帳戶不留「沒有匯款帳號」警告
    insert into public.attendance(person_id, event_id, work_date, clock_in, clock_out, source) values (p54, e54, v_today + 40, (v_today + 40) + time '10:00', (v_today + 40) + time '14:00', 'manual');
    update public.events set pay_method = 'cash', default_hourly_rate = 200 where id = e54;
    update public.payslips set status = 'void' where person_id = p54 and event_id = e54;
    perform public.payslip_regenerate(e54, p54);
    if exists (select 1 from public.data_issues where person_id = p54 and event_id = e54 and code = 'no_bank_account' and not resolved) then fails := fails || ' [54n cash no bank warning]'; end if;
  end;

  -- 55. 跨行匯款手續費：依出勤產生的薪資單，非華南銀行轉帳扣 30 元；華南、現金不扣；改銀行或發放方式會同步；人工匯入與已發布的不因改銀行而變
  declare p55 uuid; e55 uuid; s55 uuid; m55 uuid; g55 jsonb; d55 date := v_today + 45;
    fee55 numeric; ded55 numeric; net55 numeric; gross55 numeric;
  begin
    insert into public.people(national_id, name, profile_source, bank_code, bank_account, bank_account_name) values ('Z999990055', '測試五五', 'test', '822', '123456789055', '測試五五') returning id into p55;
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate, recruiting, pay_method) values (emp, '回歸55', d55, d55, 200, false, 'transfer') returning id into e55;
    insert into public.attendance(person_id, event_id, work_date, clock_in, clock_out, source) values (p55, e55, d55, (d55 + time '10:00') at time zone 'Asia/Taipei', (d55 + time '14:00') at time zone 'Asia/Taipei', 'manual');
    g55 := public.payslip_regenerate(e55, p55); s55 := (g55->>'id')::uuid;
    select coalesce(sum(amount) filter (where code = 'transfer_fee'), 0), sum(amount) filter (where kind = 'deduction') into fee55, ded55 from public.payslip_items where payslip_id = s55;
    select gross, deductions, net into gross55, ded55, net55 from public.payslips where id = s55;
    if fee55 <> 30 or ded55 is distinct from (select sum(amount) from public.payslip_items where payslip_id = s55 and kind = 'deduction') or net55 <> gross55 - ded55 then fails := fails || ' [55a fee on other bank]'; end if;
    if (g55->>'net')::numeric is distinct from net55 then fails := fails || ' [55b regenerate net]'; end if;
    update public.people set bank_code = '008' where id = p55;
    if exists (select 1 from public.payslip_items where payslip_id = s55 and code = 'transfer_fee') or (select net from public.payslips where id = s55) <> net55 + 30 then fails := fails || ' [55c huanan no fee]'; end if;
    update public.people set bank_code = '822' where id = p55;
    if (select net from public.payslips where id = s55) <> net55 or (select count(*) from public.payslip_items where payslip_id = s55 and code = 'transfer_fee') <> 1 then fails := fails || ' [55d fee back]'; end if;
    perform public.admin_set_pay_method(atok, array[s55], 'cash');
    if exists (select 1 from public.payslip_items where payslip_id = s55 and code = 'transfer_fee') or (select net from public.payslips where id = s55) <> net55 + 30 then fails := fails || ' [55e cash no fee]'; end if;
    perform public.admin_set_pay_method(atok, array[s55], 'transfer');
    if (select net from public.payslips where id = s55) <> net55 then fails := fails || ' [55f transfer fee back]'; end if;
    update public.payslips set status = 'published' where id = s55;
    update public.people set bank_code = '008' where id = p55;
    if (select net from public.payslips where id = s55) <> net55 then fails := fails || ' [55g published frozen on bank change]'; end if;
    update public.people set bank_code = '822' where id = p55;
    perform public.admin_set_pay_method(atok, array[s55], 'cash');
    if (select net from public.payslips where id = s55) <> net55 + 30 then fails := fails || ' [55h published method change]'; end if;
    insert into public.payslips(person_id, event_id, gross, deductions, net, status, generated) values (p55, e55, 1000, 0, 1000, 'draft', false) returning id into m55;
    update public.people set bank_code = '700' where id = p55;
    if (select net from public.payslips where id = m55) <> 1000 or exists (select 1 from public.payslip_items where payslip_id = m55) then fails := fails || ' [55i manual untouched]'; end if;
    if public.transfer_fee('008', 'transfer') <> 0 or public.transfer_fee('822', 'cash') <> 0 or public.transfer_fee(null, 'transfer') <> 0 or public.transfer_fee('822', 'transfer') <> 30 then fails := fails || ' [55j fee rule]'; end if;
    if exists (select 1 from (values ('anon'), ('authenticated')) r(u), (values ('public.transfer_fee(text,text)'), ('public.transfer_fee_amount()'), ('public.payslip_sync_transfer_fee(uuid,boolean)'),
         ('public.trg_payslip_fee_method()'), ('public.trg_people_fee_bank()')) f(fn) where has_function_privilege(r.u, f.fn, 'execute')) then fails := fails || ' [55k grants]'; end if;
    -- 沒有銀行代碼時先不扣，補上非華南代碼後草稿補扣
    declare q55 uuid; t55 uuid;
    begin
      insert into public.people(national_id, name, profile_source) values ('Z999990056', '測試五六', 'test') returning id into q55;
      insert into public.attendance(person_id, event_id, work_date, clock_in, clock_out, source) values (q55, e55, d55, (d55 + time '10:00') at time zone 'Asia/Taipei', (d55 + time '14:00') at time zone 'Asia/Taipei', 'manual');
      t55 := (public.payslip_regenerate(e55, q55)->>'id')::uuid;
      select net into net55 from public.payslips where id = t55;
      if exists (select 1 from public.payslip_items where payslip_id = t55 and code = 'transfer_fee') then fails := fails || ' [55l no bank no fee]'; end if;
      update public.people set bank_code = '812' where id = q55;
      if (select net from public.payslips where id = t55) <> net55 - 30 or (select count(*) from public.payslip_items where payslip_id = t55 and code = 'transfer_fee') <> 1
         or (select deductions from public.payslips where id = t55) is distinct from (select sum(amount) from public.payslip_items where payslip_id = t55 and kind = 'deduction') then fails := fails || ' [55m fee after bank filled]'; end if;
    end;
  end;

  -- 56. 勞動契約第五條：轉帳活動寫明非免收銀行扣跨行手續費 30 元、現金活動寫現金簽收；加條款前已確認的契約（v3）仍有效；新版確認後活動改發放方式要重新確認
  declare p56 uuid; q56 uuid; e56 uuid; sh56 uuid; a56 uuid; b56 uuid; d56 date := v_today + 50; t56 text;
  begin
    insert into public.people(national_id, name, profile_source) values ('Z999990066', '測試五六六', 'test') returning id into p56;
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate, recruiting, pay_method) values (emp, '回歸56', d56, d56, 200, false, 'transfer') returning id into e56;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e56, d56, '10:00', '14:00', 'PT', 2) returning id into sh56;
    t56 := public.payroll_contract_text_for(e56, p56, array[sh56]);
    if position('跨行匯款手續費新臺幣 30 元由乙方負擔' in t56) = 0 or position('免收手續費之銀行' in t56) = 0 or position('全額匯入' in t56) > 0 then fails := fails || ' [56a transfer clause]'; end if;
    if position('手續費' in public.payroll_contract_text_for_v3(e56, p56, array[sh56])) > 0 then fails := fails || ' [56b v3 unchanged]'; end if;
    -- 加條款前已確認（舊模板）的契約，重新檢查後仍有效
    insert into public.applications(event_id, person_id, status) values (e56, p56, 'active') returning id into a56;
    insert into public.application_shifts(application_id, shift_id, status) values (a56, sh56, 'accepted');
    t56 := public.payroll_contract_text_v3(a56);
    update public.applications set contract_accepted_at = now(), contract_text = t56 where id = a56;
    insert into public.contract_history(application_id, text, text_hash, accepted_at) values (a56, t56, md5(t56), now());
    perform public.contract_recheck_app(a56);
    if (select contract_accepted_at from public.applications where id = a56) is null then fails := fails || ' [56c v3 still valid]'; end if;
    -- 新版確認後，活動改成現金：要重新確認
    insert into public.people(national_id, name, profile_source) values ('Z999990067', '測試五六七', 'test') returning id into q56;
    insert into public.applications(event_id, person_id, status) values (e56, q56, 'active') returning id into b56;
    insert into public.application_shifts(application_id, shift_id, status) values (b56, sh56, 'accepted');
    t56 := public.payroll_contract_text(b56);
    update public.applications set contract_accepted_at = now(), contract_text = t56 where id = b56;
    insert into public.contract_history(application_id, text, text_hash, accepted_at) values (b56, t56, md5(t56), now());
    perform public.contract_recheck_app(b56);
    if (select contract_accepted_at from public.applications where id = b56) is null then fails := fails || ' [56d new version valid]'; end if;
    update public.events set pay_method = 'cash' where id = e56;
    if (select contract_accepted_at from public.applications where id = b56) is not null then fails := fails || ' [56e method change reconfirm]'; end if;
    t56 := public.payroll_contract_text(b56);
    if position('以現金當面發給乙方並由乙方簽收' in t56) = 0 or position('手續費' in t56) > 0 then fails := fails || ' [56f cash clause]'; end if;
    -- 舊版（v3）確認後活動改發放方式：也要重新確認
    declare c56 uuid; e56b uuid; sh56b uuid;
    begin
      insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate, recruiting, pay_method) values (emp, '回歸56乙', d56, d56, 200, false, 'transfer') returning id into e56b;
      insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e56b, d56, '10:00', '14:00', 'PT', 2) returning id into sh56b;
      insert into public.applications(event_id, person_id, status) values (e56b, p56, 'active') returning id into c56;
      insert into public.application_shifts(application_id, shift_id, status) values (c56, sh56b, 'accepted');
      t56 := public.payroll_contract_text_v3(c56);
      update public.applications set contract_accepted_at = now(), contract_text = t56 where id = c56;
      insert into public.contract_history(application_id, text, text_hash, accepted_at) values (c56, t56, md5(t56), now());
      update public.events set pay_method = 'cash' where id = e56b;
      if (select contract_accepted_at from public.applications where id = c56) is not null then fails := fails || ' [56h v3 method change reconfirm]'; end if;
    end;
    if exists (select 1 from (values ('anon'), ('authenticated')) r(u), (values ('public.payroll_contract_text_v3(uuid)'), ('public.payroll_contract_text_for_v3(uuid,uuid,uuid[])')) f(fn)
               where has_function_privilege(r.u, f.fn, 'execute')) then fails := fails || ' [56g grants]'; end if;
  end;

  -- 57. 後台勾選免收手續費的銀行：名單外扣 30 元；改名單後依出勤產生的草稿立即重算、已發布的不動；需要設定權限；契約不寫死銀行名稱
  declare p57 uuid; e57 uuid; s57 uuid; d57 date := v_today + 55; n57 numeric; r57 jsonb; stok57 text := encode(extensions.gen_random_bytes(16), 'hex');
  begin
    if (public.payroll_fee_info()->>'fee')::numeric <> 30 or not (public.payroll_fee_info()->'free') ? '008' then fails := fails || ' [57a default huanan]'; end if;
    insert into public.people(national_id, name, profile_source, bank_code, bank_account) values ('Z999990057', '測試五七', 'test', '700', '123456789057') returning id into p57;
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate, recruiting, pay_method) values (emp, '回歸57', d57, d57, 200, false, 'transfer') returning id into e57;
    insert into public.attendance(person_id, event_id, work_date, clock_in, clock_out, source) values (p57, e57, d57, (d57 + time '10:00') at time zone 'Asia/Taipei', (d57 + time '14:00') at time zone 'Asia/Taipei', 'manual');
    s57 := (public.payslip_regenerate(e57, p57)->>'id')::uuid;
    select net into n57 from public.payslips where id = s57;
    if not exists (select 1 from public.payslip_items where payslip_id = s57 and code = 'transfer_fee') then fails := fails || ' [57b post office fee]'; end if;
    r57 := public.admin_fee_settings(atok, jsonb_build_object('free', jsonb_build_array('008', '700', '700')));
    if (r57->>'ok')::boolean is not true or r57->'free' <> '["008", "700"]'::jsonb then fails := fails || ' [57c save ' || r57::text || ']'; end if;
    if exists (select 1 from public.payslip_items where payslip_id = s57 and code = 'transfer_fee') or (select net from public.payslips where id = s57) <> n57 + 30 then fails := fails || ' [57d draft resynced]'; end if;
    update public.payslips set status = 'published' where id = s57;
    perform public.admin_fee_settings(atok, jsonb_build_object('free', jsonb_build_array('008')));
    if (select net from public.payslips where id = s57) <> n57 + 30 then fails := fails || ' [57e published untouched]'; end if;
    if public.admin_fee_settings(atok, jsonb_build_object('free', jsonb_build_array('8')))->>'error' is distinct from 'bad_codes'
       or public.admin_fee_settings(atok, jsonb_build_object('free', '008'))->>'error' is distinct from 'bad_codes'
       or public.admin_fee_settings(atok, jsonb_build_object('free', jsonb_build_array(8)))->>'error' is distinct from 'bad_codes' then fails := fails || ' [57f validation]'; end if;
    if public.admin_fee_settings(atok, '["free"]'::jsonb)->>'error' is distinct from 'bad_codes' or public.admin_fee_settings(atok, '"free"'::jsonb)->>'error' is distinct from 'bad_codes' then fails := fails || ' [57f2 non-object patch]'; end if;
    if public.payroll_fee_info()->'free' <> '["008"]'::jsonb then fails := fails || ' [57g bad input not saved]'; end if;
    -- 銀行表以外的代碼也可以加入免收名單
    update public.people set bank_code = '999' where id = p57;
    perform public.admin_fee_settings(atok, jsonb_build_object('free', jsonb_build_array('008', '999')));
    if public.transfer_fee('999', 'transfer') <> 0 or public.transfer_fee('700', 'transfer') <> 30 then fails := fails || ' [57l custom code]'; end if;
    perform public.admin_fee_settings(atok, jsonb_build_object('free', jsonb_build_array('008')));
    insert into public.admins(username, password_hash, role_id) values ('regression-sup57', 'x', (select id from public.admin_roles where name = '督導'));
    insert into public.admin_sessions(token_hash, admin_id, expires_at) select encode(extensions.digest(stok57, 'sha256'), 'hex'), id, now() + interval '1 hour' from public.admins where username = 'regression-sup57';
    if public.admin_fee_settings(stok57, jsonb_build_object('free', jsonb_build_array('700')))->>'error' is distinct from 'session' or public.payroll_fee_info()->'free' <> '["008"]'::jsonb then fails := fails || ' [57h needs settings perm]'; end if;
    if public.admin_fee_settings('bad-token', null)->>'error' is distinct from 'session' then fails := fails || ' [57i no session]'; end if;
    if not has_function_privilege('anon', 'public.payroll_fee_info()', 'execute') or has_function_privilege('anon', 'public.fee_free_banks()', 'execute') then fails := fails || ' [57j grants]'; end if;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e57, d57, '10:00', '14:00', 'PT', 1);
    if coalesce(position('華南' in public.payroll_contract_text_for(e57, p57, array(select id from public.shifts where event_id = e57))), 1) > 0 then fails := fails || ' [57k contract no bank name]'; end if;
  end;

  -- 59. 薪資單發布後才核准加班：標示金額已不同；改回草稿重算後消失、金額含加班；人工薪資單不標示
  declare p59 uuid; e59 uuid; a59 uuid; s59 uuid; d59 date := v_today + 60; st59 boolean;
  begin
    insert into public.people(national_id, name, profile_source, bank_code, bank_account) values ('Z999990159', '測試五九', 'test', '008', '123456789159') returning id into p59;
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate, recruiting) values (emp, '回歸59', d59, d59, 200, false) returning id into e59;
    insert into public.attendance(person_id, event_id, work_date, clock_in, clock_out, sched_in, sched_out, break_minutes, out_notice, source) values (p59, e59, d59,
      (d59 + time '09:00') at time zone 'Asia/Taipei', (d59 + time '16:30') at time zone 'Asia/Taipei', (d59 + time '09:00') at time zone 'Asia/Taipei', (d59 + time '16:00') at time zone 'Asia/Taipei', 30, 'overtime', 'qr') returning id into a59;
    s59 := (public.payslip_regenerate(e59, p59)->>'id')::uuid;
    update public.payslips set status = 'published' where id = s59;
    if (public.admin_event(atok, e59)#>>'{payslips,0,stale}')::boolean is not false then fails := fails || ' [59a not stale]'; end if;
    perform public.admin_approve_attendance(atok, a59, 'overtime', true);
    if (public.admin_event(atok, e59)#>>'{payslips,0,stale}')::boolean is not true then fails := fails || ' [59b stale after approve]'; end if;
    update public.payslips set status = 'draft' where id = s59;
    s59 := (public.payslip_regenerate(e59, p59)->>'id')::uuid;
    update public.payslips set status = 'published' where id = s59;
    if (select gross from public.payslips where id = s59) <> 1500 or (public.admin_event(atok, e59)#>>'{payslips,0,stale}')::boolean is not false then fails := fails || ' [59c recomputed]'; end if;
    update public.payslips set generated = false, gross = 1 where id = s59;
    if (public.admin_event(atok, e59)#>>'{payslips,0,stale}')::boolean is not false then fails := fails || ' [59d imported not flagged]'; end if;
  end;

  -- 58. 崗位（建在班次上）：批量新增（多名稱×多班次、重複略過）、排人（只限錄取、時段在班次內、同人不重疊、人數上限、整筆不存）、負責人只能選該班次錄取的人、
  --     集合資訊在活動設定、班次改時間崗位跟著改、發送（只通知有變動、LINE／Email／自行聯絡、移出也通知、再發只更新同一則）、修改刪除、提醒／匯出／工讀生端、權限
  declare e58 uuid; d1 date := v_today + 1; d2 date := v_today + 2; pa58 uuid; pb58 uuid; pc58 uuid; s1 uuid; s2 uuid; s3 uuid; ap uuid;
    r58 jsonb; ent1 uuid; cas1 uuid; ent2 uuid; late uuid; t58 text; n58 int;
  begin
    update public.app_settings set value = 'true' where key = 'line_enabled';
    insert into public.people(national_id, name, profile_source, line_user_id) values ('Z999990058', '測試五八甲', 'test', 'Uregress58') returning id into pa58;
    insert into public.people(national_id, name, profile_source, email, phone) values ('Z999990059', '測試五八乙', 'test', 'regress58@example.com', '0911000058') returning id into pb58;
    insert into public.people(national_id, name, profile_source) values ('Z999990060', '測試五八丙', 'test') returning id into pc58;
    insert into public.events(employer_id, name, start_date, end_date, recruiting) values (emp, '回歸58', d1, d2, false) returning id into e58;
    insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (e58, d1, '10:00', '18:00', 5) returning id into s1;
    insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (e58, d2, '10:00', '14:00', 5) returning id into s2;
    insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (e58, d1, '18:00', '20:00', 5) returning id into s3;
    insert into public.applications(event_id, person_id, status) values (e58, pa58, 'active') returning id into ap;
    insert into public.application_shifts(application_id, shift_id, status) values (ap, s1, 'accepted'), (ap, s2, 'accepted');
    insert into public.applications(event_id, person_id, status) values (e58, pb58, 'active') returning id into ap;
    insert into public.application_shifts(application_id, shift_id, status) values (ap, s1, 'accepted');
    insert into public.applications(event_id, person_id, status) values (e58, pc58, 'active') returning id into ap;
    insert into public.application_shifts(application_id, shift_id, status) values (ap, s1, 'applied');
    -- 批量新增：時段跟著班次
    r58 := public.admin_posts_create(atok, e58, jsonb_build_object('names', jsonb_build_array('入口', ' 收銀 ', '入口'), 'shift_ids', jsonb_build_array(s1, s2), 'headcount', 2, 'note', '穿黑色上衣'));
    if (r58->>'created')::int <> 4 or exists (select 1 from public.event_posts where event_id = e58 and (start_time, end_time) <> (select start_time, end_time from public.shifts where id = shift_id))
       then fails := fails || ' [58a create ' || r58::text || ']'; end if;
    if (public.admin_posts_create(atok, e58, jsonb_build_object('names', jsonb_build_array('入口'), 'shift_ids', jsonb_build_array(s1)))->>'created')::int <> 0 then fails := fails || ' [58b duplicate skipped]'; end if;
    if public.admin_posts_create(atok, e58, jsonb_build_object('names', jsonb_build_array('X'), 'shift_ids', jsonb_build_array(gen_random_uuid())))->>'error' is distinct from 'bad_shift'
       or public.admin_posts_create(atok, e58, jsonb_build_object('names', jsonb_build_array('X'), 'shift_ids', jsonb_build_array('not-a-uuid')))->>'error' is distinct from 'bad_shift'
       or public.admin_posts_create(atok, e58, jsonb_build_object('names', jsonb_build_array(repeat('長', 41)), 'shift_ids', jsonb_build_array(s1)))->>'error' is distinct from 'bad_name'
       or public.admin_posts_create(atok, e58, jsonb_build_object('names', jsonb_build_array('X'), 'shift_ids', jsonb_build_array(s1), 'headcount', 0))->>'error' is distinct from 'bad_headcount'
       then fails := fails || ' [58c validation]'; end if;
    select id into ent1 from public.event_posts where shift_id = s1 and name = '入口';
    select id into cas1 from public.event_posts where shift_id = s1 and name = '收銀';
    select id into ent2 from public.event_posts where shift_id = s2 and name = '入口';
    -- 排人
    if (public.admin_post_assign(atok, ent1, array[pa58, pb58])->>'added')::int <> 2 then fails := fails || ' [58d assign]'; end if;
    if public.admin_post_assign(atok, ent1, array[pa58, pb58, pc58])->>'error' is distinct from 'over' then fails := fails || ' [58e headcount]'; end if;
    if public.admin_post_assign(atok, cas1, array[pc58])->>'error' is distinct from 'not_accepted' then fails := fails || ' [58f not accepted]'; end if;
    r58 := public.admin_post_assign(atok, cas1, array[pa58]);
    if r58->>'error' is distinct from 'conflict' or not (r58#>'{conflict,overlap}') ? '測試五八甲' then fails := fails || ' [58g overlap ' || r58::text || ']'; end if;
    perform public.admin_posts_create(atok, e58, jsonb_build_object('names', jsonb_build_array('後勤'), 'shift_ids', jsonb_build_array(s3)));
    select id into late from public.event_posts where shift_id = s3 and name = '後勤';
    r58 := public.admin_post_assign(atok, late, array[pa58]);
    if r58->>'error' is distinct from 'conflict' or not (r58#>'{conflict,outside}') ? '測試五八甲' then fails := fails || ' [58h outside shift]'; end if;
    if exists (select 1 from public.post_assignments where post_id in (cas1, late)) then fails := fails || ' [58i nothing saved on error]'; end if;
    -- 錄取的是另一個同時段的班次也不行：一定要是崗位所在的班次
    declare s4 uuid; pe58 uuid;
    begin
      insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e58, d1, '10:00', '18:00', '別組', 5) returning id into s4;
      insert into public.people(national_id, name, profile_source) values ('Z999990062', '測試五八戊', 'test') returning id into pe58;
      insert into public.applications(event_id, person_id, status) values (e58, pe58, 'active') returning id into ap;
      insert into public.application_shifts(application_id, shift_id, status) values (ap, s4, 'accepted');
      r58 := public.admin_post_assign(atok, ent1, array[pa58, pe58]);
      if r58->>'error' is distinct from 'conflict' or not (r58#>'{conflict,outside}') ? '測試五八戊' then fails := fails || ' [58an other shift same time ' || r58::text || ']'; end if;
      delete from public.application_shifts where application_id = ap; delete from public.applications where id = ap; delete from public.shifts where id = s4;
    end;
    perform public.admin_post_assign(atok, ent2, array[pa58]);
    -- 負責人只能選該班次錄取的人；集合資訊在活動設定
    if public.admin_post_update(atok, ent1, jsonb_build_object('name', '入口', 'shift_id', s1, 'headcount', 2, 'note', '穿黑色上衣', 'leader_person_id', pc58))->>'error' is distinct from 'bad_leader'
       then fails := fails || ' [58ai bad leader]'; end if;
    if (public.admin_post_update(atok, ent1, jsonb_build_object('name', '入口', 'shift_id', s1, 'headcount', 2, 'note', '穿黑色上衣', 'leader_person_id', pb58))->>'ok')::boolean is not true
       then fails := fails || ' [58aj leader]'; end if;
    if public.admin_save_event_info(atok, e58, jsonb_build_object('meet_time', '25:00'))->>'error' is distinct from 'bad_meet_time' then fails := fails || ' [58ak bad meet time]'; end if;
    perform public.admin_save_event_info(atok, e58, jsonb_build_object('meet_time', '09:40', 'meet_place', '正門'));
    if (public.admin_recruit(atok, e58)#>>'{event,meet_place}') is distinct from '正門' then fails := fails || ' [58al meet in event]'; end if;
    -- 發送
    r58 := public.admin_posts_send(atok, e58, true);
    if (r58->>'people')::int <> 2 or (r58->>'line')::int <> 1 or (r58->>'line')::int + (r58->>'mail')::int + jsonb_array_length(r58->'manual') <> 2 then fails := fails || ' [58j dry ' || r58::text || ']'; end if;
    if exists (select 1 from public.notifications where event_id = e58 and kind = 'post') then fails := fails || ' [58k dry sends nothing]'; end if;
    perform public.admin_posts_send(atok, e58, false);
    select body into t58 from public.notifications where event_id = e58 and person_id = pa58 and kind = 'post' and channel = 'line' and status = 'pending';
    if t58 is null or position('入口' in t58) = 0 or position('集合' in t58) > 0 or position('負責人：測試五八乙' in t58) = 0 or position(to_char(d2, 'MM/DD') in t58) = 0 then fails := fails || ' [58l line body]'; end if;
    if (public.admin_posts_send(atok, e58, true)->>'people')::int <> 0 or jsonb_array_length(public.admin_posts(atok, e58)->'changes') <> 0 then fails := fails || ' [58m nothing left]'; end if;
    -- 移出也通知；再發只更新同一則
    perform public.admin_post_assign(atok, ent2, array[]::uuid[]);
    if (public.admin_posts_send(atok, e58, false)->>'people')::int <> 1 then fails := fails || ' [58n removed notified]'; end if;
    select count(*) into n58 from public.notifications where event_id = e58 and person_id = pa58 and kind = 'post' and status = 'pending';
    select body into t58 from public.notifications where event_id = e58 and person_id = pa58 and kind = 'post' and status = 'pending';
    if n58 <> 1 or position('崗位已取消' in t58) = 0 then fails := fails || ' [58o one pending updated]'; end if;
    if exists (select 1 from public.post_notice_state where event_id = e58 and person_id = pa58 and work_date = d2) then fails := fails || ' [58p state cleared]'; end if;
    -- 修改、刪除；改到不涵蓋的班次會擋；班次改時間崗位跟著改
    if (public.admin_post_update(atok, ent1, jsonb_build_object('name', '入口A', 'shift_id', s1, 'headcount', 3))->>'ok')::boolean is not true then fails := fails || ' [58q update]'; end if;
    r58 := public.admin_post_update(atok, ent1, jsonb_build_object('name', '入口A', 'shift_id', s3, 'headcount', 3));
    if r58->>'error' is distinct from 'conflict' or (select shift_id from public.event_posts where id = ent1) <> s1 then fails := fails || ' [58r update conflict rolled back]'; end if;
    if jsonb_array_length(public.admin_posts(atok, e58)->'changes') <> 2 then fails := fails || ' [58s edit marks changes]'; end if;
    update public.shifts set start_time = '09:30' where id = s1;
    if (select start_time from public.event_posts where id = ent1) <> '09:30' then fails := fails || ' [58ah shift time sync]'; end if;
    update public.shifts set start_time = '10:00' where id = s1;
    perform public.admin_post_update(atok, cas1, jsonb_build_object('delete', true));
    if exists (select 1 from public.event_posts where id = cas1) then fails := fails || ' [58t delete]'; end if;
    -- 已通知的崗位：工讀生端、前一天提醒；匯出看目前的崗位
    perform public.admin_posts_send(atok, e58, false);
    t58 := encode(extensions.gen_random_bytes(16), 'hex');
    insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(t58, 'sha256'), 'hex'), pa58, now() + interval '1 hour');
    if position('入口A' in coalesce((select x #>> '{posts,0,text}' from jsonb_array_elements(public.payroll_my_events(t58)->'events') x where x->>'event' = '回歸58'), '')) = 0 then fails := fails || ' [58u worker sees]'; end if;
    perform public.notify_enqueue_reminders();
    if position('入口A' in coalesce((select body from public.notifications where event_id = e58 and person_id = pa58 and kind = 'reminder' and channel = 'line'), '')) = 0 then fails := fails || ' [58v reminder]'; end if;
    if position('入口A' in coalesce((select x->>'posts' from jsonb_array_elements(public.admin_event_people_export(atok, e58)->'rows') x where (x->>'person_id')::uuid = pa58), '')) = 0 then fails := fails || ' [58w export]'; end if;
    if public.admin_update_event(atok, e58, jsonb_build_object('start_date', d2, 'end_date', d2))->>'error' is distinct from 'outside_dates' then fails := fails || ' [58x dates]'; end if;
    -- 舊資料：沒有班次的崗位不能排人
    insert into public.event_posts(event_id, work_date, name, start_time, end_time) values (e58, d1, '舊崗位', '12:00', '13:00') returning id into late;
    if public.admin_post_assign(atok, late, array[pa58])->>'error' is distinct from 'no_shift' then fails := fails || ' [58am legacy no shift]'; end if;
    -- 權限
    if public.admin_posts('bad-token', e58)->>'error' is distinct from 'session' or public.admin_posts_create('bad-token', e58, '{}'::jsonb)->>'error' is distinct from 'session'
       or public.admin_post_assign('bad-token', ent1, array[]::uuid[])->>'error' is distinct from 'session' or public.admin_posts_send('bad-token', e58, true)->>'error' is distinct from 'session'
       or public.admin_post_update('bad-token', ent1, '{}'::jsonb)->>'error' is distinct from 'session' then fails := fails || ' [58y session]'; end if;
    if exists (select 1 from (values ('anon'), ('authenticated')) r(u), (values ('public.post_lines(uuid,uuid,date)'), ('public.post_changes(uuid)'), ('public.post_person_cover(uuid,uuid,date)'),
         ('public.post_conflicts(uuid)'), ('public.admin_posts_core(text,uuid)'), ('public.post_clean(jsonb)'), ('public.post_span(date,time,time)'), ('public.trg_shift_posts_sync()')) f(fn) where has_function_privilege(r.u, f.fn, 'execute'))
       or has_table_privilege('anon', 'public.event_posts', 'select') or has_table_privilege('anon', 'public.post_assignments', 'select') or has_table_privilege('anon', 'public.post_notice_state', 'select')
       then fails := fails || ' [58z grants]'; end if;
    -- 審查補測：沒有人員權限看不到電話但看得到通知方式；沒有活動權限不能用；自行聯絡的人也記為已處理；沒送達的列出來；原本就需重排的人不擋修改
    declare stok text := encode(extensions.gen_random_bytes(16), 'hex'); ttok text := encode(extensions.gen_random_bytes(16), 'hex'); pd58 uuid; rid uuid;
    begin
      insert into public.admins(username, password_hash, role_id) values ('regression-sup58', 'x', (select id from public.admin_roles where name = '督導'));
      insert into public.admin_sessions(token_hash, admin_id, expires_at) select encode(extensions.digest(stok, 'sha256'), 'hex'), id, now() + interval '1 hour' from public.admins where username = 'regression-sup58';
      insert into public.admin_roles(name, perms) values ('回歸58只看今日', array['today']) returning id into rid;
      insert into public.admins(username, password_hash, role_id) values ('regression-today58', 'x', rid);
      insert into public.admin_sessions(token_hash, admin_id, expires_at) select encode(extensions.digest(ttok, 'sha256'), 'hex'), id, now() + interval '1 hour' from public.admins where username = 'regression-today58';
      if public.admin_posts(ttok, e58)->>'error' is distinct from 'session' or public.admin_posts_send(ttok, e58, true)->>'error' is distinct from 'session'
         or public.admin_post_assign(ttok, ent1, array[]::uuid[])->>'error' is distinct from 'session' then fails := fails || ' [58aa no events perm]'; end if;
      insert into public.people(national_id, name, profile_source, phone) values ('Z999990061', '測試五八丁', 'test', '0911000061') returning id into pd58;
      insert into public.applications(event_id, person_id, status) values (e58, pd58, 'active') returning id into ap;
      insert into public.application_shifts(application_id, shift_id, status) values (ap, s2, 'accepted');
      perform public.admin_post_assign(atok, ent2, array[pd58]);
      r58 := public.admin_posts_send(stok, e58, true);
      if exists (select 1 from jsonb_array_elements(r58->'manual') x where x ? 'phone') or not exists (select 1 from jsonb_array_elements(r58->'manual') x where x->>'name' = '測試五八丁')
         then fails := fails || ' [58ab sup no phone ' || r58::text || ']'; end if;
      if exists (select 1 from jsonb_array_elements(public.admin_posts(stok, e58)->'people') x where x ? 'phone' or not x ? 'notify_via')
         or (select x->>'notify_via' from jsonb_array_elements(public.admin_posts(atok, e58)->'people') x where (x->>'person_id')::uuid = pd58) <> 'manual'
         then fails := fails || ' [58ac contact without phone]'; end if;
      if not exists (select 1 from jsonb_array_elements(public.admin_posts_send(atok, e58, true)->'manual') x where x->>'phone' = '0911000061') then fails := fails || ' [58ad admin sees phone]'; end if;
      perform public.admin_posts_send(atok, e58, false);
      if not exists (select 1 from public.post_notice_state where event_id = e58 and person_id = pd58 and work_date = d2) then fails := fails || ' [58ae manual handled]'; end if;
      update public.notifications set status = 'skipped', error = 'not_linked' where event_id = e58 and person_id = pa58 and kind = 'post';
      if not exists (select 1 from jsonb_array_elements(public.admin_posts(atok, e58)->'undelivered') x where x->>'name' = '測試五八甲') then fails := fails || ' [58af undelivered]'; end if;
      -- 乙的班次取消後，乙在入口A變成需重排；只改備註仍可存
      update public.application_shifts set status = 'rejected' where shift_id = s1 and application_id = (select id from public.applications where event_id = e58 and person_id = pb58);
      if (public.admin_post_update(atok, ent1, jsonb_build_object('name', '入口A', 'shift_id', s1, 'headcount', 3, 'note', '改備註'))->>'ok')::boolean is not true
         then fails := fails || ' [58ag stale does not block]'; end if;
    end;
  end;

  -- 60. 錄取通知和上一則比：改班表時寫出哪裡改了（舊→新）、只有契約要重新確認時照實說、班表和契約都沒變就不重發；Email 版同樣
  declare e60 uuid; p60 uuid; sa60 uuid; sb60 uuid; ap60 uuid; d60 date := v_today + 60; t60 text; n60 uuid;
  begin
    create function pg_temp.line60(p uuid) returns text language plpgsql as $f$
      declare r jsonb; x jsonb;
      begin
        update public.notifications set send_after = now() where person_id = p and status = 'pending' and channel = 'line';
        r := public.notify_batch(50);
        select y.v into x from jsonb_array_elements(r) y(v) join public.notifications n on n.id = (y.v->>'id')::uuid where n.person_id = p;
        if x is null then return null; end if;
        perform public.notify_mark(jsonb_build_array(jsonb_build_object('id', x->>'id', 'claim', x->>'claim', 'status', 'sent')));
        -- 整段測試是同一個交易，now() 不會變；記下實際時間，才分得出哪一則是最新送出的
        update public.notifications set sent_at = clock_timestamp() where id = (x->>'id')::uuid;
        return x->>'text';
      end $f$;
    create function pg_temp.sign60(a uuid) returns void language plpgsql as $f$
      declare t text := public.payroll_contract_text(a);
      begin
        update public.applications set contract_accepted_at = now(), contract_text = t where id = a;
        insert into public.contract_history(application_id, text, text_hash, accepted_at) values (a, t, md5(t), now());
      end $f$;
    -- 比對函式本身
    if public.notify_shift_diff('沒有班表的內容', '12/12（六）03:00–11:00') is not null then fails := fails || ' [60a no old schedule]'; end if;
    if public.notify_shift_diff('你已錄取：' || E'\n' || '12/12（六）03:00–11:00　早班' || E'\n\n' || '網址', '12/12（六）03:00–11:00　早班') is distinct from '' then fails := fails || ' [60b unchanged]'; end if;
    if public.notify_shift_diff('・12/12（六）02:30–11:00 → 03:00–11:00　早班' || E'\n\n' || '目前班表：' || E'\n' || '12/12（六）03:00–11:00　早班', '12/12（六）03:00–11:00　早班') is distinct from ''
       then fails := fails || ' [60c change lines not schedule]'; end if;
    if public.notify_shift_diff('12/12（六）02:30–11:00　早班' || E'\n' || '12/13（日）10:00–14:00　PT', '12/12（六）03:00–11:00　早班' || E'\n' || '12/14（一）10:00–14:00　PT')
       is distinct from '・12/12（六）02:30–11:00 → 03:00–11:00　早班' || E'\n' || '・新增 12/14（一）10:00–14:00　PT' || E'\n' || '・取消 12/13（日）10:00–14:00　PT'
       then fails := fails || ' [60d diff ' || coalesce(public.notify_shift_diff('12/12（六）02:30–11:00　早班' || E'\n' || '12/13（日）10:00–14:00　PT', '12/12（六）03:00–11:00　早班' || E'\n' || '12/14（一）10:00–14:00　PT'), 'null') || ']'; end if;
    -- 同樣的班少一個也算變動；同日同職務挑開始時間最接近的；沒有職務
    if public.notify_shift_diff('12/12（六）09:00–13:00　A' || E'\n' || '12/12（六）09:00–13:00　A', '12/12（六）09:00–13:00　A') is distinct from '・取消 12/12（六）09:00–13:00　A' then fails := fails || ' [60n duplicate lines]'; end if;
    if public.notify_shift_diff('12/12（六）09:00–13:00　A' || E'\n' || '12/12（六）14:00–18:00　A', '12/12（六）15:00–19:00　A')
       is distinct from '・12/12（六）14:00–18:00 → 15:00–19:00　A' || E'\n' || '・取消 12/12（六）09:00–13:00　A' then fails := fails || ' [60o nearest shift]'; end if;
    if public.notify_shift_diff('12/12（六）22:00–06:00', '12/12（六）23:00–06:00') is distinct from '・12/12（六）22:00–06:00 → 23:00–06:00' then fails := fails || ' [60p no role overnight]'; end if;
    if has_function_privilege('anon', 'public.notify_shift_diff(text, text)', 'execute') or has_function_privilege('authenticated', 'public.notify_shift_diff(text, text)', 'execute') then fails := fails || ' [60e grants]'; end if;
    -- 實際流程（LINE＋Email）
    -- 訊息最後附網址：測試環境沒設就整則是空的，先補一個
    update public.app_settings set value = 'https://example.com/' where key = 'site_url' and coalesce(btrim(value), '') = '';
    insert into public.app_settings(key, value) select 'site_url', 'https://example.com/' where not exists (select 1 from public.app_settings where key = 'site_url');
    update public.app_settings set value = 'https://example.invalid/exec' where key = 'mail_webapp_url';
    update public.app_settings set value = 'regression-mail-key' where key = 'mail_key';
    perform public.admin_mail_notify(atok, '{"enabled":true,"kinds":["accepted"]}');
    update public.notifications set send_after = now() + interval '1 year' where status = 'pending';
    insert into public.events(employer_id, name, start_date, end_date, default_hourly_rate) values (emp, '回歸60', d60, d60 + 1, 200) returning id into e60;
    insert into public.people(national_id, name, birth_date, profile_source, line_user_id, email) values ('Z999990601', '測試六十', '2000-01-01', 'test', 'Uregress60', 'r60@example.com') returning id into p60;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e60, d60, '02:30', '11:00', '早班', 2) returning id into sa60;
    insert into public.shifts(event_id, work_date, start_time, end_time, role, headcount) values (e60, d60 + 1, '10:00', '14:00', 'PT', 2) returning id into sb60;
    insert into public.applications(event_id, person_id, status) values (e60, p60, 'active') returning id into ap60;
    insert into public.application_shifts(application_id, shift_id, status) values (ap60, sa60, 'accepted');
    perform pg_temp.sign60(ap60);
    t60 := pg_temp.line60(p60);
    if t60 is null or t60 not like '%你已錄取「回歸60」%02:30–11:00　早班%勞動契約已確認%' then fails := fails || ' [60f first notice ' || coalesce(t60, 'null') || ']'; end if;
    update public.notifications set send_after = now() where person_id = p60 and channel = 'mail' and status = 'pending';
    perform public.mail_flush();
    update public.notifications set status = 'sent', sent_at = clock_timestamp() where person_id = p60 and channel = 'mail' and status = 'sending';
    -- 改開始時間：契約失效，通知寫出 舊→新，不再寫「你已錄取」
    r := public.admin_save_shifts(atok, e60, sa60, jsonb_build_object('work_date', d60, 'start', '03:00', 'end', '11:00', 'role', '早班', 'headcount', 2));
    if (r->>'ok')::boolean is not true or (select contract_accepted_at from public.applications where id = ap60) is not null then fails := fails || ' [60g recheck ' || r::text || ']'; end if;
    t60 := pg_temp.line60(p60);
    if t60 is null or t60 like '%你已錄取%' or t60 not like '%「回歸60」的班表有更新%・%02:30–11:00 → 03:00–11:00　早班%目前班表：%03:00–11:00　早班%請登入重新確認勞動契約%'
       then fails := fails || ' [60h change notice ' || coalesce(t60, 'null') || ']'; end if;
    update public.notifications set send_after = now() where person_id = p60 and channel = 'mail' and status = 'pending';
    perform public.mail_flush();
    if not exists (select 1 from public.notifications where person_id = p60 and channel = 'mail' and status = 'sending'
                   and body like '%班表有更新%02:30–11:00 → 03:00–11:00　早班%請登入重新確認勞動契約%' and body not like '%你已錄取%')
       or not exists (select 1 from net.http_request_queue q where convert_from(q.body, 'UTF8') like '%班表有更新：回歸60%') then fails := fails || ' [60i mail change notice]'; end if;
    update public.notifications set status = 'sent', sent_at = clock_timestamp() where person_id = p60 and channel = 'mail' and status = 'sending';
    -- 重新確認後又排到一則：班表、契約都沒變，不重發（LINE、Email 都一樣）
    perform pg_temp.sign60(ap60);
    insert into public.notifications(person_id, event_id, kind) values (p60, e60, 'accepted') returning id into n60;
    t60 := pg_temp.line60(p60);
    if t60 is not null or (select status || ':' || error from public.notifications where id = n60) <> 'skipped:unchanged' then fails := fails || ' [60j unchanged skipped ' || coalesce(t60, '') || ']'; end if;
    insert into public.notifications(person_id, event_id, kind, channel) values (p60, e60, 'accepted', 'mail') returning id into n60;
    perform public.mail_flush();
    if (select status || ':' || error from public.notifications where id = n60) <> 'skipped:unchanged' then fails := fails || ' [60j2 mail unchanged ' || (select status || ':' || coalesce(error, '') from public.notifications where id = n60) || ']'; end if;
    -- 只改時薪：班表沒變但契約要重新確認
    update public.events set default_hourly_rate = 210 where id = e60;
    t60 := pg_temp.line60(p60);
    if (select contract_accepted_at from public.applications where id = ap60) is not null or t60 is null or t60 like '%你已錄取%'
       or t60 not like '%勞動契約內容有更新，班表沒變%03:00–11:00　早班%請登入重新確認勞動契約%' then fails := fails || ' [60k terms only ' || coalesce(t60, 'null') || ']'; end if;
    -- 多錄取一班、再取消：寫「新增」「取消」
    insert into public.application_shifts(application_id, shift_id, status) values (ap60, sb60, 'accepted');
    t60 := pg_temp.line60(p60);
    if t60 is null or t60 not like '%・新增 %10:00–14:00　PT%目前班表：%03:00–11:00　早班%10:00–14:00　PT%' then fails := fails || ' [60l added ' || coalesce(t60, 'null') || ']'; end if;
    update public.application_shifts set status = 'rejected' where application_id = ap60 and shift_id = sb60;
    insert into public.notifications(person_id, event_id, kind) values (p60, e60, 'accepted');
    t60 := pg_temp.line60(p60);
    if t60 is null or t60 not like '%・取消 %10:00–14:00　PT%' or t60 like '%・新增%' then fails := fails || ' [60m removed ' || coalesce(t60, 'null') || ']'; end if;
    -- 活動名稱裡有換行、後面接像班表的字：訊息裡清成空白，下一則不會多出假的「取消」
    update public.events set name = '回歸60' || E'\n' || '12/31（四）09:00–18:00　假' where id = e60;
    insert into public.notifications(person_id, event_id, kind) values (p60, e60, 'accepted');
    t60 := pg_temp.line60(p60);
    if t60 is null or t60 like '%' || E'\n' || '12/31（四）%' then fails := fails || ' [60q newline in name ' || coalesce(t60, 'null') || ']'; end if;
    insert into public.notifications(person_id, event_id, kind) values (p60, e60, 'accepted');
    t60 := pg_temp.line60(p60);
    if t60 is null or t60 like '%・%' or t60 not like '%班表沒變%' then fails := fails || ' [60r fake line counted ' || coalesce(t60, 'null') || ']'; end if;
  end;

  -- 61. 後台保持登入：登入後 5 分鐘內可延長到 30 天、之後每次打開再延長；沒勾選的舊登入不能事後延長；登出後失效
  declare k1 text := encode(extensions.gen_random_bytes(16), 'hex'); k2 text := encode(extensions.gen_random_bytes(16), 'hex'); aid uuid; x timestamptz; n int;
  begin
    select id into aid from public.admins where username = 'regression-admin';
    insert into public.admin_sessions(token_hash, admin_id, expires_at) values (encode(extensions.digest(k1, 'sha256'), 'hex'), aid, now() + interval '8 hours');
    insert into public.admin_sessions(token_hash, admin_id, expires_at, created_at) values (encode(extensions.digest(k2, 'sha256'), 'hex'), aid, now() + interval '8 hours', now() - interval '10 minutes');
    r := public.admin_remember(k1);
    select expires_at into x from public.admin_sessions where token_hash = encode(extensions.digest(k1, 'sha256'), 'hex');
    if not coalesce((r->>'ok')::boolean, false) or x < now() + interval '29 days' then fails := fails || ' [61a remember ' || r || ']'; end if;
    -- 已是保持登入：過了 5 分鐘仍可再延長
    update public.admin_sessions set created_at = now() - interval '20 days', expires_at = now() + interval '10 days' where token_hash = encode(extensions.digest(k1, 'sha256'), 'hex');
    r := public.admin_remember(k1);
    select expires_at into x from public.admin_sessions where token_hash = encode(extensions.digest(k1, 'sha256'), 'hex');
    if not coalesce((r->>'ok')::boolean, false) or x < now() + interval '29 days' then fails := fails || ' [61b slide ' || r || ']'; end if;
    r := public.admin_remember(k2);
    select expires_at into x from public.admin_sessions where token_hash = encode(extensions.digest(k2, 'sha256'), 'hex');
    if r->>'error' is distinct from 'not_allowed' or x > now() + interval '9 hours' then fails := fails || ' [61c late remember ' || r || ']'; end if;
    r := public.admin_remember('not-a-token');
    if r->>'error' is distinct from 'session' then fails := fails || ' [61d bad token ' || r || ']'; end if;
    r := public.admin_logout(k1);
    if public.admin_actor(k1, 'any') is not null or public.admin_remember(k1)->>'error' is distinct from 'session' then fails := fails || ' [61e logout]'; end if;
    -- 過期的保持登入不能再延長
    update public.admin_sessions set expires_at = now() - interval '1 minute', remember = true where token_hash = encode(extensions.digest(k2, 'sha256'), 'hex');
    if public.admin_remember(k2)->>'error' is distinct from 'session' then fails := fails || ' [61f expired]'; end if;
    if has_function_privilege('anon', 'public.admin_remember(text)', 'execute') is not true then fails := fails || ' [61g grant]'; end if;
    -- 用 admin_login 建的登入預設不是保持登入；第一次改成保持登入記一筆稽核，之後延長不再記
    update public.admins set password_hash = extensions.crypt('remember-pw1', extensions.gen_salt('bf', 4)) where id = aid;
    r := public.admin_login('regression-admin', 'remember-pw1'); k1 := r->>'token';
    if k1 is null or (select remember from public.admin_sessions where token_hash = encode(extensions.digest(k1, 'sha256'), 'hex')) is distinct from false
      or (select expires_at from public.admin_sessions where token_hash = encode(extensions.digest(k1, 'sha256'), 'hex')) > now() + interval '8 hours 1 minute' then fails := fails || ' [61h login default ' || r || ']'; end if;
    select count(*) into n from public.audit_log where actor = 'regression-admin' and action = 'admin_remember';
    r := public.admin_remember(k1); r := public.admin_remember(k1);
    if (select count(*) from public.audit_log where actor = 'regression-admin' and action = 'admin_remember') <> n + 1 then fails := fails || ' [61i audit]'; end if;
    -- 改密碼時，其他裝置上的保持登入一併失效
    k2 := encode(extensions.gen_random_bytes(16), 'hex');
    insert into public.admin_sessions(token_hash, admin_id, expires_at, remember) values (encode(extensions.digest(k2, 'sha256'), 'hex'), aid, now() + interval '30 days', true);
    r := public.admin_change_password(k1, 'remember-pw1', 'remember-pw2');
    if not coalesce((r->>'ok')::boolean, false) or public.admin_actor(k2, 'any') is not null then fails := fails || ' [61j password change keeps remembered session ' || r || ']'; end if;
  end;

  -- 62. 早退緩衝：每場活動 0–60 分鐘，預設 0；緩衝內簽退工資算到表定下班，更早照實際；值在簽退當下存進出勤，之後改設定不影響；補登與後台第一次填下班用當下設定
  declare e62 uuid; s62 uuid; p62 uuid; a62 uuid; t62 text := encode(extensions.gen_random_bytes(16), 'hex'); att62 public.attendance; d62 date := (now() at time zone 'Asia/Taipei')::date; id62 uuid;
  begin
    insert into public.events(employer_id, name, start_date, end_date) values (emp, '回歸62', d62 - 1, d62 + 1) returning id into e62;
    if (public.admin_update_event(atok, e62, '{"early_grace_minutes":"61"}'))->>'error' is distinct from 'bad_value' then fails := fails || ' [62a bad value]'; end if;
    if public.event_early_grace(e62) <> 0 or (public.admin_attendance_core(atok, e62))->'settings'->>'early_grace_minutes' is distinct from '0' then fails := fails || ' [62b default 0]'; end if;
    r := public.admin_update_event(atok, e62, '{"early_grace_minutes":"10"}');
    if (r->>'ok')::boolean is not true or public.event_early_grace(e62) <> 10 or (public.admin_attendance_core(atok, e62))->'settings'->>'early_grace_minutes' is distinct from '10' then fails := fails || ' [62c save ' || r::text || ']'; end if;
    -- 計薪規則（直接算）
    att62.sched_in := now() - interval '4 hours'; att62.sched_out := now(); att62.clock_in := att62.sched_in; att62.grace_minutes := 0;
    att62.early_grace_minutes := 10; att62.clock_out := att62.sched_out - interval '5 minutes';
    if public.att_pay_out(att62) <> att62.sched_out then fails := fails || ' [62d within buffer pays to sched]'; end if;
    att62.clock_out := att62.sched_out - interval '10 minutes';
    if public.att_pay_out(att62) <> att62.sched_out then fails := fails || ' [62e edge of buffer]'; end if;
    att62.clock_out := att62.sched_out - interval '11 minutes';
    if public.att_pay_out(att62) <> att62.clock_out then fails := fails || ' [62f before buffer pays actual]'; end if;
    att62.early_grace_minutes := 0; att62.clock_out := att62.sched_out - interval '1 minute';
    if public.att_pay_out(att62) <> att62.clock_out then fails := fails || ' [62g zero buffer unchanged]'; end if;
    att62.early_grace_minutes := 10; att62.clock_out := att62.sched_out + interval '30 minutes';
    if public.att_pay_out(att62) <> att62.sched_out then fails := fails || ' [62h overtime unchanged]'; end if;
    -- 緩衝時段內才簽到：不補到表定下班
    att62.clock_in := att62.sched_out - interval '8 minutes'; att62.clock_out := att62.sched_out - interval '3 minutes';
    if public.att_pay_out(att62) <> att62.clock_out then fails := fails || ' [62o late arrival in buffer not extended]'; end if;
    att62.clock_in := att62.sched_in;
    -- 掃碼簽退：緩衝內提早簽退，不跳提醒、存下當下的緩衝值
    insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (e62, d62, '00:00', '23:59', 2) returning id into s62;
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990620', '測試六二', '2000-01-01', 'test') returning id into p62;
    insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(t62, 'sha256'), 'hex'), p62, now() + interval '1 hour');
    insert into public.applications(event_id, person_id, status) values (e62, p62, 'active') returning id into a62;
    insert into public.application_shifts(application_id, shift_id, status) values (a62, s62, 'accepted');
    insert into public.checkin_tickets(ticket_hash, event_id, expires_at) values (encode(extensions.digest('regress-t62', 'sha256'), 'hex'), e62, now() + interval '10 minutes');
    insert into public.attendance(person_id, event_id, work_date, clock_in, source, sched_in, sched_out) values (p62, e62, d62, now() - interval '2 hours', 'qr', now() - interval '2 hours', now() + interval '5 minutes') returning id into id62;
    r := public.payroll_clock(t62, 'regress-t62', 'out');
    select * into att62 from public.attendance where id = id62;
    if (r->>'ok')::boolean is not true or att62.out_notice is not null or att62.early_grace_minutes <> 10 or public.att_pay_out(att62) <> att62.sched_out then fails := fails || ' [62i clock out within buffer ' || r::text || ']'; end if;
    -- 之後改活動設定，已簽退的紀錄不受影響
    perform public.admin_update_event(atok, e62, '{"early_grace_minutes":""}');
    select * into att62 from public.attendance where id = id62;
    if public.event_early_grace(e62) <> 0 or att62.early_grace_minutes <> 10 or public.att_pay_out(att62) <> att62.sched_out then fails := fails || ' [62j snapshot kept]'; end if;
    -- 後台改已簽退紀錄的下班時間：保留簽退當下的值
    r := public.admin_set_attendance(atok, id62, jsonb_build_object('clock_in', to_char(att62.clock_in at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'clock_out', to_char((att62.sched_out - interval '8 minutes') at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'break_minutes', 0));
    if (r->>'ok')::boolean is not true or (select early_grace_minutes from public.attendance where id = id62) <> 10 then fails := fails || ' [62k admin edit keeps snapshot ' || r::text || ']'; end if;
    -- 沒簽退、由後台第一次填下班：用當下的活動設定
    perform public.admin_update_event(atok, e62, '{"early_grace_minutes":"7"}');
    update public.attendance set clock_out = null, early_grace_minutes = 0 where id = id62;
    select * into att62 from public.attendance where id = id62;
    r := public.admin_set_attendance(atok, id62, jsonb_build_object('clock_in', to_char(att62.clock_in at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'clock_out', to_char((att62.sched_out - interval '3 minutes') at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'break_minutes', 0));
    if (r->>'ok')::boolean is not true or (select early_grace_minutes from public.attendance where id = id62) <> 7 then fails := fails || ' [62l admin first clock out uses event ' || r::text || ']'; end if;
    -- 補登：用當下的活動設定
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990621', '測試六二乙', '2000-01-01', 'test');
    r := public.admin_add_attendance_times(atok, e62, 'Z999990621', d62, '10:00', '13:00');
    if (r->>'ok')::boolean is not true or (select early_grace_minutes from public.attendance where id = (r->>'id')::uuid) <> 7 then fails := fails || ' [62m manual add ' || r::text || ']'; end if;
    -- 輸入邊界：0、60 可以；負數、小數不行
    -- （設定與讀取分開寫：同一個敘述裡讀不到剛改的值）
    r := public.admin_update_event(atok, e62, '{"early_grace_minutes":"60"}');
    if r->>'ok' is distinct from 'true' or public.event_early_grace(e62) <> 60 then fails := fails || ' [62p 60]'; end if;
    if (public.admin_update_event(atok, e62, '{"early_grace_minutes":"-1"}'))->>'error' is distinct from 'bad_value'
       or (public.admin_update_event(atok, e62, '{"early_grace_minutes":"5.5"}'))->>'error' is distinct from 'bad_value' then fails := fails || ' [62p reject]'; end if;
    r := public.admin_update_event(atok, e62, '{"early_grace_minutes":"0"}');
    if r->>'ok' is distinct from 'true' or public.event_early_grace(e62) <> 0 then fails := fails || ' [62p 0]'; end if;
    -- 緩衝讓計薪跨過 4 小時：掃碼簽退帶休息，與 att_minutes 一致
    perform public.admin_update_event(atok, e62, '{"early_grace_minutes":"10"}');
    update public.events set default_break_minutes = 30 where id = e62;
    insert into public.attendance(person_id, event_id, work_date, clock_in, source, sched_in, sched_out) values (p62, e62, d62 + 1, now() - interval '235 minutes', 'qr', now() - interval '235 minutes', now() + interval '5 minutes') returning id into id62;
    update public.attendance set clock_out = clock_in + interval '1 minute' where person_id = p62 and work_date = d62;
    r := public.payroll_clock(t62, 'regress-t62', 'out');
    select * into att62 from public.attendance where id = id62;
    if (r->>'ok')::boolean is not true or att62.break_minutes <> 30 or public.att_minutes(att62) <> 210 then fails := fails || ' [62q break threshold ' || r::text || ' ' || att62.break_minutes || ' ' || public.att_minutes(att62) || ']'; end if;
    if has_function_privilege('anon', 'public.event_early_grace(uuid)', 'execute') or has_function_privilege('authenticated', 'public.event_early_grace(uuid)', 'execute') then fails := fails || ' [62n helper exposed]'; end if;
  end;

  -- 63. 加班門檻：每場活動 0–60 分鐘，預設 0；超過表定下班不到門檻不提示、不標記，工資照樣算到表定下班；後台不顯示門檻內未核准的舊標記。
  --     契約第三條不再寫休息時間；依上一版模板（v4）確認或報名同意的契約仍有效
  declare e63 uuid; s63 uuid; p63 uuid; a63 uuid; t63 text := encode(extensions.gen_random_bytes(16), 'hex'); d63 date := (now() at time zone 'Asia/Taipei')::date; id63 uuid; r63 jsonb; att63 public.attendance;
    txt4 text; txtn text;
  begin
    insert into public.events(employer_id, name, start_date, end_date, default_break_minutes) values (emp, '回歸63', d63 - 1, d63 + 1, 30) returning id into e63;
    if (public.admin_update_event(atok, e63, '{"ot_grace_minutes":"61"}'))->>'error' is distinct from 'bad_value' then fails := fails || ' [63a bad value]'; end if;
    if public.event_ot_grace(e63) <> 0 or (public.admin_attendance_core(atok, e63))->'settings'->>'ot_grace_minutes' is distinct from '0' then fails := fails || ' [63a default 0]'; end if;
    insert into public.shifts(event_id, work_date, start_time, end_time, headcount) values (e63, d63, '00:00', '23:59', 2) returning id into s63;
    insert into public.people(national_id, name, birth_date, profile_source) values ('Z999990630', '測試六三', '2000-01-01', 'test') returning id into p63;
    insert into public.sessions(token_hash, person_id, expires_at) values (encode(extensions.digest(t63, 'sha256'), 'hex'), p63, now() + interval '1 hour');
    insert into public.applications(event_id, person_id, status) values (e63, p63, 'active') returning id into a63;
    insert into public.application_shifts(application_id, shift_id, status) values (a63, s63, 'accepted');
    insert into public.checkin_tickets(ticket_hash, event_id, expires_at) values (encode(extensions.digest('regress-t63', 'sha256'), 'hex'), e63, now() + interval '10 minutes');
    -- 門檻 0：超過 2 分鐘照舊要確認並標記
    insert into public.attendance(person_id, event_id, work_date, clock_in, source, sched_in, sched_out) values (p63, e63, d63, now() - interval '2 hours', 'qr', now() - interval '2 hours', now() - interval '2 minutes') returning id into id63;
    r63 := public.payroll_clock(t63, 'regress-t63', 'out');
    if r63->>'error' is distinct from 'need_ack' or r63->'notice'->>'kind' is distinct from 'overtime' then fails := fails || ' [63b zero threshold unchanged ' || r63::text || ']'; end if;
    -- 門檻 15：超過 5 分鐘直接簽退，不標記，工資算到表定下班
    r63 := public.admin_update_event(atok, e63, '{"ot_grace_minutes":"15"}');
    if r63->>'ok' is distinct from 'true' or public.event_ot_grace(e63) <> 15 then fails := fails || ' [63c save ' || r63::text || ']'; end if;
    update public.attendance set sched_out = now() - interval '5 minutes' where id = id63;
    r63 := public.payroll_clock(t63, 'regress-t63', 'out');
    select * into att63 from public.attendance where id = id63;
    if (r63->>'ok')::boolean is not true or att63.clock_out is null or att63.out_notice is not null or public.att_pay_out(att63) <> att63.sched_out then fails := fails || ' [63d within threshold ' || r63::text || ']'; end if;
    -- 簽到不到 30 分鐘、在門檻內簽退：仍要確認是不是重複掃碼
    update public.attendance set clock_out = null, clock_in = now() - interval '10 minutes', sched_out = now() - interval '5 minutes', out_notice = null where id = id63;
    r63 := public.payroll_clock(t63, 'regress-t63', 'out');
    if r63->>'error' is distinct from 'need_ack' or r63->'notice'->>'kind' is distinct from 'quick_out' then fails := fails || ' [63d2 quick out within threshold ' || r63::text || ']'; end if;
    -- 已過表定下班：提示寫結算到表定下班，不是「現在」
    if coalesce(r63->'notice'->>'text', '') not like '%結算到表定下班時間%' then fails := fails || ' [63d3 quick out text ' || coalesce(r63->'notice'->>'text', '') || ']'; end if;
    -- 超過門檻（20 分鐘）照舊要確認並標記
    delete from public.attendance where id = id63;
    insert into public.attendance(person_id, event_id, work_date, clock_in, source, sched_in, sched_out) values (p63, e63, d63, now() - interval '2 hours', 'qr', now() - interval '2 hours', now() - interval '20 minutes') returning id into id63;
    r63 := public.payroll_clock(t63, 'regress-t63', 'out');
    if r63->>'error' is distinct from 'need_ack' or r63->'notice'->>'kind' is distinct from 'overtime' then fails := fails || ' [63e over threshold ' || r63::text || ']'; end if;
    r63 := public.payroll_clock(t63, 'regress-t63', 'out', true);
    select * into att63 from public.attendance where id = id63;
    if att63.out_notice is distinct from 'overtime' or att63.out_notice_minutes < 19 or public.att_pay_out(att63) <> att63.sched_out then fails := fails || ' [63e flagged ' || r63::text || ']'; end if;
    -- 後台修改下班時間：門檻內不標記、超過門檻標記（剛好 15 分不標、16 分標）
    update public.attendance set sched_out = date_trunc('minute', sched_out) where id = id63;
    select * into att63 from public.attendance where id = id63;
    r63 := public.admin_set_attendance(atok, id63, jsonb_build_object('clock_in', to_char(att63.clock_in at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'clock_out', to_char((att63.sched_out + interval '15 minutes') at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'break_minutes', 0));
    if (r63->>'ok')::boolean is not true or (select out_notice from public.attendance where id = id63) is not null then fails := fails || ' [63f admin within ' || r63::text || ']'; end if;
    r63 := public.admin_set_attendance(atok, id63, jsonb_build_object('clock_in', to_char(att63.clock_in at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'clock_out', to_char((att63.sched_out + interval '16 minutes') at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'break_minutes', 0));
    if (r63->>'ok')::boolean is not true or (select out_notice from public.attendance where id = id63) is distinct from 'overtime' then fails := fails || ' [63f admin over ' || r63::text || ']'; end if;
    -- 後台列表：門檻內未核准的舊標記不顯示；已核准的、超過門檻的照樣顯示
    update public.attendance set out_notice = 'overtime', out_notice_minutes = 3, out_notice_text = 'x', ot_approved_at = null where id = id63;
    r63 := (public.admin_attendance_core(atok, e63))->'rows'->0;
    if r63->>'out_notice' is not null or r63->>'out_notice_text' is not null then fails := fails || ' [63g old small notice shown ' || r63::text || ']'; end if;
    update public.attendance set ot_approved_at = now(), ot_approved_by = 'regress' where id = id63;
    if (public.admin_attendance_core(atok, e63))->'rows'->0->>'out_notice' is distinct from 'overtime' then fails := fails || ' [63g approved hidden]'; end if;
    update public.attendance set ot_approved_at = null, ot_approved_by = null, out_notice_minutes = 20 where id = id63;
    if (public.admin_attendance_core(atok, e63))->'rows'->0->>'out_notice' is distinct from 'overtime' then fails := fails || ' [63g over threshold hidden]'; end if;
    -- 已核准 20 分的超時，後台改短到 10 分（門檻 15 內）：保留核准，照實際下班計薪
    update public.attendance set clock_out = sched_out + interval '20 minutes', out_notice_minutes = 20, ot_approved_at = now(), ot_approved_by = 'regress' where id = id63;
    select * into att63 from public.attendance where id = id63;
    r63 := public.admin_set_attendance(atok, id63, jsonb_build_object('clock_in', to_char(att63.clock_in at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'clock_out', to_char((att63.sched_out + interval '10 minutes') at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'break_minutes', 0));
    select * into att63 from public.attendance where id = id63;
    if (r63->>'ok')::boolean is not true or att63.ot_approved_at is null or att63.out_notice is distinct from 'overtime' or att63.clock_out <> att63.sched_out + interval '10 minutes'
       or public.att_pay_out(att63) is distinct from att63.clock_out then fails := fails || ' [63n approved shortened lost ' || r63::text || ']'; end if;
    -- 再改成 12 分（仍在門檻內、比上次長）：核准照樣保留
    r63 := public.admin_set_attendance(atok, id63, jsonb_build_object('clock_in', to_char(att63.clock_in at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'clock_out', to_char((att63.sched_out + interval '12 minutes') at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'break_minutes', 0));
    select * into att63 from public.attendance where id = id63;
    if att63.ot_approved_at is null or public.att_pay_out(att63) is distinct from att63.clock_out then fails := fails || ' [63n2 lengthen within threshold lost approval]'; end if;
    -- 改到表定下班：沒有超時，核准清掉
    r63 := public.admin_set_attendance(atok, id63, jsonb_build_object('clock_in', to_char(att63.clock_in at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'clock_out', to_char(att63.sched_out at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'break_minutes', 0));
    select * into att63 from public.attendance where id = id63;
    if att63.ot_approved_at is not null or att63.out_notice is not null then fails := fails || ' [63n3 at sched_out keeps approval]'; end if;
    -- 未核准的同樣改到 10 分：不標記、算到表定下班
    update public.attendance set ot_approved_at = null, ot_approved_by = null, clock_out = sched_out + interval '20 minutes', out_notice_minutes = 20 where id = id63;
    r63 := public.admin_set_attendance(atok, id63, jsonb_build_object('clock_in', to_char(att63.clock_in at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'clock_out', to_char((att63.sched_out + interval '10 minutes') at time zone 'Asia/Taipei', 'YYYY-MM-DD"T"HH24:MI'), 'break_minutes', 0));
    select * into att63 from public.attendance where id = id63;
    if (r63->>'ok')::boolean is not true or att63.out_notice is not null or public.att_pay_out(att63) is distinct from att63.sched_out then fails := fails || ' [63n unapproved within]'; end if;
    -- 契約：新版沒有休息那一句，上一版有；改休息分鐘不改契約內容
    txtn := public.payroll_contract_text(a63); txt4 := public.payroll_contract_text_v4(a63);
    if txtn is null or txtn like '%安排休息%' or txt4 not like '%安排休息%' or replace(txt4, '　每日連續工作逾 4 小時，於現場安排休息 30 分鐘，休息時間不計入工時。' || E'\n', '') <> txtn then fails := fails || ' [63h template]'; end if;
    update public.events set default_break_minutes = 45 where id = e63;
    if public.payroll_contract_text(a63) <> txtn then fails := fails || ' [63h break changes contract]'; end if;
    update public.events set default_break_minutes = 30 where id = e63;
    -- 依上一版確認的契約，重新檢查後仍有效
    update public.applications set contract_accepted_at = now(), contract_text = txt4 where id = a63;
    insert into public.contract_history(application_id, text, text_hash, accepted_at) values (a63, txt4, md5(txt4), now());
    perform public.contract_recheck_app(a63);
    if (select contract_accepted_at from public.applications where id = a63) is null then fails := fails || ' [63i v4 accepted voided]'; end if;
    -- 改休息分鐘不觸發重查：更舊版本（內容對不上任何模板的）確認的契約也不會因此失效
    update public.contract_history set text_hash = md5('older-template') where application_id = a63 and superseded_at is null;
    update public.events set default_break_minutes = 60 where id = e63;
    if (select contract_accepted_at from public.applications where id = a63) is null then fails := fails || ' [63p break change rechecks]'; end if;
    update public.events set default_break_minutes = 30 where id = e63;
    update public.contract_history set text_hash = md5(txt4) where application_id = a63 and superseded_at is null;
    -- 之後改休息分鐘數：依上一版（寫 30 分鐘）確認的契約仍有效，內容不變
    update public.events set default_break_minutes = 45 where id = e63;
    perform public.contract_recheck_app(a63);
    if (select contract_accepted_at from public.applications where id = a63) is null or (select contract_text from public.applications where id = a63) <> txt4 then fails := fails || ' [63m v4 voided by break change]'; end if;
    -- 真的改了契約內容（地點）：上一版確認的契約失效
    update public.events set location = '回歸63新地點' where id = e63;
    perform public.contract_recheck_app(a63);
    if (select contract_accepted_at from public.applications where id = a63) is not null then fails := fails || ' [63m material change kept]'; end if;
    update public.events set location = null, default_break_minutes = 30 where id = e63;
    -- 報名時同意的是上一版：自動生效，存當時同意的內容
    update public.contract_history set superseded_at = now() where application_id = a63;
    -- 報名後才改休息分鐘數，錄取內容不變：仍自動生效，存報名當時（30 分鐘）的內容
    update public.events set default_break_minutes = 50 where id = e63;
    update public.applications set contract_accepted_at = null, contract_text = null, apply_contract_hash = md5(txt4), apply_contract_at = now() where id = a63;
    perform public.contract_recheck_app(a63);
    if (select contract_accepted_at from public.applications where id = a63) is null or left((select contract_text from public.applications where id = a63), length(txt4)) is distinct from txt4 then fails := fails || ' [63j apply with v4]'; end if;
    update public.events set default_break_minutes = 30 where id = e63;
    -- 報名時同意的內容兩版都不符：不自動生效
    update public.contract_history set superseded_at = now() where application_id = a63;
    update public.applications set contract_accepted_at = null, contract_text = null, apply_contract_hash = md5('other') where id = a63;
    perform public.contract_recheck_app(a63);
    if (select contract_accepted_at from public.applications where id = a63) is not null then fails := fails || ' [63k mismatch accepted]'; end if;
    if has_function_privilege('anon', 'public.event_ot_grace(uuid)', 'execute') or has_function_privilege('authenticated', 'public.event_ot_grace(uuid)', 'execute')
       or has_function_privilege('anon', 'public.payroll_contract_text_v4(uuid)', 'execute') or has_function_privilege('anon', 'public.payroll_contract_text_for_v4(uuid, uuid, uuid[])', 'execute')
       or has_function_privilege('anon', 'public.contract_v4_match(text, text)', 'execute') or has_function_privilege('authenticated', 'public.contract_v4_match(text, text)', 'execute') then fails := fails || ' [63l helper exposed]'; end if;
  end;

  if fails = '' then raise exception 'PASS 全部 63 組測試通過'; else raise exception 'FAIL%', fails; end if;
end $$;
