/*
# Steward trial counter — durable, per-IP, per-UTC-day

## Why
The public "Chat with <Steward>" door on the first page spends the app's single
shared Gemini key on people who have no account. The old guard was an in-memory
Map inside the route: on serverless every cold instance starts its own counter,
so one visitor refreshing could drain the shared key, and a restart erased the
day's usage. That is the last real hole between "a stranger can test WOA" and
"not safe to open".

## Design
- `steward_trial_hits` stores only a salted HMAC-SHA256 of the IP, never the IP.
- RLS is enabled with NO policies, and table privileges are revoked from anon and
  authenticated: holding the anon key gives no direct read or write on the table.
- `steward_hit(...)` is SECURITY DEFINER, so it owns the increment. The count is
  atomic (insert ... on conflict do update returning), and the caller only ever
  learns `allowed` and `hits` — never anyone else's rows.
- Execute is granted to anon because the trial door is unauthenticated by design.
  Worst case an attacker calls it with made-up hashes and burns fake quotas; it
  cannot read data, and it cannot spend Gemini tokens without going through the
  real route (which itself checks the same function).
*/

create table if not exists steward_trial_hits (
  ip_hash text not null,
  day date not null,
  hits integer not null default 0,
  first_hit_at timestamptz not null default now(),
  last_hit_at timestamptz not null default now(),
  primary key (ip_hash, day)
);

alter table steward_trial_hits enable row level security;

-- No policies on purpose. Deny by default for every client role.
revoke all on table steward_trial_hits from anon, authenticated;

create index if not exists idx_steward_trial_hits_day
  on steward_trial_hits(day);

-- ===== atomic counter =====
create or replace function steward_hit(
  p_ip_hash text,
  p_day date,
  p_limit integer default 10
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_hits integer;
  v_limit integer := greatest(coalesce(p_limit, 10), 1);
begin
  if p_ip_hash is null or length(p_ip_hash) < 16 or p_day is null then
    return jsonb_build_object('allowed', false, 'hits', 0, 'reason', 'bad_input');
  end if;

  insert into steward_trial_hits (ip_hash, day, hits, last_hit_at)
  values (p_ip_hash, p_day, 1, now())
  on conflict (ip_hash, day) do update
    set hits = steward_trial_hits.hits + 1,
        last_hit_at = now()
  returning steward_trial_hits.hits into v_hits;

  return jsonb_build_object('allowed', v_hits <= v_limit, 'hits', v_hits);
end;
$$;

revoke all on function steward_hit(text, date, integer) from public;
grant execute on function steward_hit(text, date, integer) to anon, authenticated;

-- ===== housekeeping (owner-only; run from the SQL editor or a cron) =====
create or replace function steward_trial_prune(p_keep_days integer default 30)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_deleted integer;
begin
  delete from steward_trial_hits
   where day < (current_date - greatest(coalesce(p_keep_days, 30), 1));
  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$$;

revoke all on function steward_trial_prune(integer) from public, anon, authenticated;
