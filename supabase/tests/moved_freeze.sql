-- 舊系統凍結（20261216_moved_freeze.sql）的測試。整段一個交易，最後一定以例外結束，全部回滾（包括凍結本身）。
-- 前提：已套用 20261216_moved_freeze.sql（只建函式），還沒真的凍結。結果訊息以 PASS 或 FAIL 開頭。
do $$
declare
  p1 uuid; sl uuid; r jsonb; tok text; n int; ok boolean; ev uuid; fails text := '';
begin
  if exists (select 1 from pg_trigger where tgname = 'system_moved') then raise exception 'FAIL 已經凍結，這份測試要在凍結前跑'; end if;
  insert into public.people(national_id, name, birth_date, password_hash, profile_source)
    values ('Z999990901', '凍結測試', '2000-01-01', extensions.crypt('0890101', extensions.gen_salt('bf', 4)), 'test') returning id into p1;
  insert into public.admins(username, password_hash, role_id)
    values ('freeze-test-admin', extensions.crypt('freeze-pw-1', extensions.gen_salt('bf', 4)), (select id from public.admin_roles where is_full order by created_at limit 1));
  select id into ev from public.events order by created_at limit 1;
  -- p1 沒有證件也沒有匯款帳戶（資料不齊），有一張已發布的薪資單
  insert into public.payslips(person_id, event_id, gross, net, deductions, status) values (p1, ev, 100, 100, 0, 'published') returning id into sl;

  n := public.system_move_freeze();
  if n < 30 then fails := fails || format(' [1 only %s tables frozen]', n); end if;
  if exists (select 1 from pg_class c join pg_namespace s on s.oid = c.relnamespace
             where s.nspname = 'public' and c.relkind = 'r' and c.relname not in ('sessions', 'admin_sessions', 'audit_log')
               and not exists (select 1 from pg_trigger g where g.tgrelid = c.oid and g.tgname = 'system_moved')) then fails := fails || ' [1b table not frozen]'; end if;
  if exists (select 1 from pg_trigger g join pg_class c on c.oid = g.tgrelid where g.tgname = 'system_moved' and c.relname in ('sessions', 'admin_sessions', 'audit_log')) then fails := fails || ' [1c login table frozen]'; end if;

  -- 2. 工讀生：輸錯密碼、登入、看薪資照常
  r := public.payroll_login('Z999990901', 'wrong00');
  if (r->>'ok')::boolean then fails := fails || ' [2a wrong pw ok]'; end if;
  if (select failed_logins from public.people where id = p1) <> 1 then fails := fails || ' [2b failed count not saved]'; end if;
  r := public.payroll_login('Z999990901', '0890101'); tok := r->>'token';
  if tok is null then fails := fails || ' [2c login failed ' || coalesce(r->>'error', '?') || ']'; end if;
  if (select failed_logins from public.people where id = p1) <> 0 then fails := fails || ' [2d failed count not reset]'; end if;
  r := public.payroll_my_payslips(tok);
  if r is null or (r ? 'error' and r->>'error' is not null) then fails := fails || ' [2e payslips ' || coalesce(r->>'error', 'null') || ']'; end if;
  if coalesce(jsonb_array_length(r->'payslips'), 0) = 0 then fails := fails || ' [2f incomplete person sees no payslips]'; end if;
  r := public.payroll_payslip(tok, sl);
  if not coalesce((r->>'ok')::boolean, false) then fails := fails || ' [2g payslip detail ' || coalesce(r->>'error', '?') || ']'; end if;

  -- 3. 改密碼被擋，密碼不變
  ok := false;
  begin perform public.payroll_change_password(tok, '0890101', '0730407'); exception when others then ok := sqlerrm = 'system_moved'; end;
  if not ok then fails := fails || ' [3a change password not blocked]'; end if;
  if (select password_hash from public.people where id = p1) <> extensions.crypt('0890101', (select password_hash from public.people where id = p1)) then fails := fails || ' [3b password changed]'; end if;

  -- 4. 管理員登入照常
  r := public.admin_login('freeze-test-admin', 'freeze-pw-1');
  if r->>'token' is null then fails := fails || ' [4 admin login ' || coalesce(r->>'error', '?') || ']'; end if;

  -- 5. 寫入一律擋
  ok := false; begin update public.people set name = '改名' where id = p1; exception when others then ok := sqlerrm = 'system_moved'; end;
  if not ok then fails := fails || ' [5a people update]'; end if;
  ok := false; begin update public.people set failed_logins = 3, name = '改名' where id = p1; exception when others then ok := sqlerrm = 'system_moved'; end;
  if not ok then fails := fails || ' [5b mixed update]'; end if;
  ok := false; begin delete from public.people where id = p1; exception when others then ok := sqlerrm = 'system_moved'; end;
  if not ok then fails := fails || ' [5c people delete]'; end if;
  ok := false; begin update public.admins set password_hash = 'x' where username = 'freeze-test-admin'; exception when others then ok := sqlerrm = 'system_moved'; end;
  if not ok then fails := fails || ' [5d admin update]'; end if;
  if ev is not null then
    ok := false; begin update public.events set name = name || 'x' where id = ev; exception when others then ok := sqlerrm = 'system_moved'; end;
    if not ok then fails := fails || ' [5e event update]'; end if;
  end if;
  ok := false; begin insert into public.app_settings(key, value) values ('freeze_test', 'x'); exception when others then ok := sqlerrm = 'system_moved'; end;
  if not ok then fails := fails || ' [5f settings insert]'; end if;
  ok := false; begin update public.notifications set status = status where id = (select id from public.notifications limit 1); exception when others then ok := sqlerrm = 'system_moved'; end;
  if not ok and exists (select 1 from public.notifications) then fails := fails || ' [5g notifications update]'; end if;
  ok := false; begin truncate public.line_bind_failures; exception when others then ok := sqlerrm = 'system_moved'; end;
  if not ok then fails := fails || ' [5h truncate]'; end if;
  update public.people set failed_logins = 2 where id = p1;  -- 只改登入欄位：可以

  -- 6. 一般角色叫不到凍結函式
  if exists (select 1 from unnest(array['anon', 'authenticated', 'service_role', 'public']) u, unnest(array['public.system_move_freeze()', 'public.system_move_unfreeze()', 'public.system_moved_guard()']) f
             where has_function_privilege(u, f, 'execute')) then fails := fails || ' [6 exposed]'; end if;

  if public.system_move_freeze() <> n then fails := fails || ' [6b freeze twice]'; end if;
  -- 7. 恢復後可寫，資料不齊的檢查也恢復
  n := public.system_move_unfreeze();
  if n < 30 or exists (select 1 from pg_trigger where tgname in ('system_moved', 'system_moved_truncate')) then fails := fails || ' [7a unfreeze]'; end if;
  update public.people set name = '改名' where id = p1;
  if public.person_incomplete(p1) is null then fails := fails || ' [7b incomplete check not restored]'; end if;

  if fails = '' then raise exception 'PASS 凍結測試 7 組通過'; else raise exception 'FAIL%', fails; end if;
end $$;
