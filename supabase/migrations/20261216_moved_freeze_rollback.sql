-- 回滾 20261216_moved_freeze.sql：先拿掉觸發器（恢復可寫），再刪函式
select public.system_move_unfreeze();
drop function if exists public.system_move_freeze();
drop function if exists public.system_move_unfreeze();
drop function if exists public.system_moved_guard();

-- person_incomplete 還原成凍結前的版本
CREATE OR REPLACE FUNCTION public.person_incomplete(p_person uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- 只領現金的人不需要匯款帳戶與存摺
  select case when docs = '[]'::jsonb and (bank_ok or not need_bank) then null
    else jsonb_build_object('docs', docs, 'bank', need_bank and not bank_ok) end
  from (select public.person_missing_docs(p.id, nb.need_bank) docs, nb.need_bank,
      coalesce(p.bank_code,'') ~ '^\d{3}$' and coalesce(p.bank_account,'') ~ '^\d{6,16}$' bank_ok
    from public.people p, lateral (select public.person_needs_bank(p.id) need_bank) nb where p.id = p_person) t;
$function$;
