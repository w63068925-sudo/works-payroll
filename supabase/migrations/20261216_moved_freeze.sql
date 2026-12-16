-- WORKS 已改用排班通（2026-12-16）：舊系統只能看。
-- 業務資料表加觸發器，新增、修改、刪除一律回 system_moved；登入用的 sessions、admin_sessions、audit_log 不擋，
-- people／admins 只准改登入失敗次數與鎖定時間（登入、輸錯密碼照常），其他欄位一律擋（改密碼也擋）。
-- 凍結期間 person_incomplete 一律回 null：資料不齊的人原本要先補資料才看得到薪資，凍結後補不了，改成直接可看（解除凍結自動恢復）。
-- 這支檔只建函式；真的凍結是 select public.system_move_freeze()，恢復是 select public.system_move_unfreeze()。
-- 回滾（連函式一起拿掉）：20261216_moved_freeze_rollback.sql
create or replace function public.system_moved_guard()
 returns trigger
 language plpgsql
 set search_path to ''
as $function$
declare v_keep text[] := array['failed_logins', 'locked_until'];
begin
  if tg_op = 'UPDATE' and tg_table_name in ('people', 'admins')
     and (to_jsonb(new) - v_keep) = (to_jsonb(old) - v_keep) then
    return new;
  end if;
  raise exception 'system_moved' using errcode = 'P0001', hint = 'WORKS 已改用排班通';
end $function$;

-- 凍結的表：public 裡除了登入證與操作紀錄以外的每一張表（之後新加的表不會自動凍結）
create or replace function public.system_move_freeze()
 returns int
 language plpgsql
 set search_path to ''
as $function$
declare t text; n int := 0;
begin
  for t in select c.relname from pg_class c join pg_namespace s on s.oid = c.relnamespace
           where s.nspname = 'public' and c.relkind = 'r'
             and c.relname not in ('sessions', 'admin_sessions', 'audit_log')
           order by 1 loop
    execute format('drop trigger if exists system_moved on public.%I', t);
    execute format('create trigger system_moved before insert or update or delete on public.%I for each row execute function public.system_moved_guard()', t);
    execute format('drop trigger if exists system_moved_truncate on public.%I', t);
    execute format('create trigger system_moved_truncate before truncate on public.%I for each statement execute function public.system_moved_guard()', t);
    n := n + 1;
  end loop;
  return n;
end $function$;

create or replace function public.system_move_unfreeze()
 returns int
 language plpgsql
 set search_path to ''
as $function$
declare t text; n int := 0;
begin
  for t in select distinct c.relname from pg_trigger g join pg_class c on c.oid = g.tgrelid join pg_namespace s on s.oid = c.relnamespace
           where s.nspname = 'public' and g.tgname in ('system_moved', 'system_moved_truncate') loop
    execute format('drop trigger if exists system_moved on public.%I', t);
    execute format('drop trigger if exists system_moved_truncate on public.%I', t);
    n := n + 1;
  end loop;
  return n;
end $function$;

revoke all on function public.system_moved_guard() from public, anon, authenticated, service_role;
revoke all on function public.system_move_freeze() from public, anon, authenticated, service_role;
revoke all on function public.system_move_unfreeze() from public, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.person_incomplete(p_person uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- 只領現金的人不需要匯款帳戶與存摺
  -- 凍結（已改用排班通）時不擋：補資料寫不進去，舊薪資要讓每個人都看得到
  select case when exists (select 1 from pg_catalog.pg_trigger g where g.tgname = 'system_moved') then null
    when docs = '[]'::jsonb and (bank_ok or not need_bank) then null
    else jsonb_build_object('docs', docs, 'bank', need_bank and not bank_ok) end
  from (select public.person_missing_docs(p.id, nb.need_bank) docs, nb.need_bank,
      coalesce(p.bank_code,'') ~ '^\d{3}$' and coalesce(p.bank_account,'') ~ '^\d{6,16}$' bank_ok
    from public.people p, lateral (select public.person_needs_bank(p.id) need_bank) nb where p.id = p_person) t;
$function$;
