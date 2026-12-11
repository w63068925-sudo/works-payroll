-- 後台「在這台裝置保持登入 30 天」（2026-12-11，Sean 決定 30 天）
-- 比照工讀生的 payroll_remember：只有登入後 5 分鐘內選擇保持登入、或本來就是保持登入的 session 才能延長；
-- 沒勾選的 8 小時登入，事後拿到憑證也不能延長。每次打開後台會再延長到 30 天後（有在用就不會過期）。
-- 登出、改密碼、被重設密碼、被移除或改角色時，原本刪 session 的規則不變。
alter table public.admin_sessions add column if not exists remember boolean not null default false;

create or replace function public.admin_remember(p_token text) returns jsonb
  language plpgsql security definer set search_path to ''
as $function$
declare v_actor text := public.admin_actor(p_token, 'any'); v_was boolean;
begin
  if v_actor is null then return jsonb_build_object('ok', false, 'error', 'session'); end if;
  select remember into v_was from public.admin_sessions where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex');
  update public.admin_sessions set remember = true, expires_at = greatest(expires_at, now() + interval '30 days')
  where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex') and expires_at > now()
    and (remember or created_at > now() - interval '5 minutes');
  if not found then return jsonb_build_object('ok', false, 'error', 'not_allowed'); end if;
  -- 只在第一次改成保持登入時記一筆（之後每次打開的延長不記）
  if not v_was then insert into public.audit_log(actor, action, table_name) values (v_actor, 'admin_remember', 'admin_sessions'); end if;
  return jsonb_build_object('ok', true);
end $function$;
revoke all on function public.admin_remember(text) from public;
grant execute on function public.admin_remember(text) to anon, authenticated, service_role;
