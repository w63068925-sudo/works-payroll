-- LINE 綁定方式與 LINE 登入（2026-11-30）。資料庫已套用；此檔供重建環境用（可重複執行）。函式本體在 supabase/functions.sql。
insert into public.app_settings(key, value) values ('line_bind_method', 'code') on conflict (key) do nothing;
insert into public.app_settings(key, value) values ('mail_notify', 'true'), ('mail_notify_kinds', 'accepted') on conflict (key) do nothing;

create table if not exists public.line_login_states (
  state_hash text primary key,
  person_id uuid not null references public.people(id) on delete cascade,
  code_verifier text not null,
  nonce text not null,
  return_to jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  used_at timestamptz,
  line_user text,
  finish_hash text
);
alter table public.line_login_states enable row level security;
revoke all on public.line_login_states from public, anon, authenticated;
create index if not exists line_login_states_person on public.line_login_states(person_id);
create unique index if not exists line_login_states_finish on public.line_login_states(finish_hash) where finish_hash is not null;
