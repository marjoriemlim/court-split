-- Badminton Payment Tracker — Supabase schema
-- Run this in Supabase Studio > SQL Editor

-- ─────────────────────────────────────────────
-- PLAYER GROUPS: optional buckets for organising the roster
-- (e.g. "Mon/Wed crew", "Sat crew"). A player is in one group or none.
-- ─────────────────────────────────────────────
create table player_groups (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  created_at timestamptz not null default now()
);

-- ─────────────────────────────────────────────
-- PLAYERS: your permanent roster
-- ─────────────────────────────────────────────
create table players (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  status text not null check (status in ('regular', 'guest')) default 'regular',
  active boolean not null default true,
  group_id uuid references player_groups(id) on delete set null,
  -- skill level, used to balance teams in the queue: newbie < beginner < intermediate < advanced
  rank text not null default 'beginner'
    check (rank in ('newbie', 'beginner', 'intermediate', 'advanced')),
  created_at timestamptz not null default now()
);

-- ─────────────────────────────────────────────
-- SHUTTLE TYPES: the brands/grades you buy (e.g. "Yonex Mavis 350",
-- "RSL Tourney"). `base_price` is just the default suggested when a session
-- picks this type — each session stores its own `shuttle_price_each`, so the
-- actual price paid can still vary session to session (bulk deals, price
-- hikes, etc.) without changing this default.
-- ─────────────────────────────────────────────
create table shuttle_types (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  base_price numeric(10,2) not null default 0,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

-- ─────────────────────────────────────────────
-- SESSIONS: one row per playing block. A date can have several (e.g. a
-- morning and an evening game) — distinguish them with `label`.
--
-- Shuttles are a list of lines in `shuttles`, one per type used, e.g.
--   [{"id":"…","type_id":"<uuid>","name":"Mavis 350","count":9,"price_each":95},
--    {"id":"…","type_id":"<uuid>","name":"RSL","count":5,"price_each":110}]
-- Each line's price_each is the actual price paid this session, seeded from
-- the type's base_price but independent of it. `name` is a snapshot so the
-- line still reads right if the type is deleted.
-- Shuttle cost per person is DERIVED, not stored: it's
--   sum(count * price_each over the lines) / (sum of headcounts this session)
-- shuttle_type_id / shuttle_count / shuttle_price_each are the older
-- single-shuttle columns, kept mirrored (total count, average price) and used
-- only when `shuttles` is empty.
--
-- Court fee is one of two modes:
--   'per_person' → everyone pays court_fee_per_slot
--   'split'      → court_fee_total is divided by the sum of headcounts
-- ─────────────────────────────────────────────
create table sessions (
  id uuid primary key default gen_random_uuid(),
  session_date date not null,
  label text,                                               -- e.g. "Morning" / "Evening"; blank shows as "Session N"
  court_fee_mode text not null check (court_fee_mode in ('per_person', 'split')) default 'per_person',
  court_fee_per_slot numeric(10,2) not null default 175,   -- used when court_fee_mode = 'per_person'
  court_fee_total numeric(10,2) not null default 0,         -- used when court_fee_mode = 'split'
  shuttle_type_id uuid references shuttle_types(id) on delete set null,
  shuttle_count numeric(10,2) not null default 0,           -- shuttles used this session
  shuttle_price_each numeric(10,2) not null default 0,      -- price per shuttle, this session
  shuttles jsonb not null default '[]'::jsonb,              -- shuttle lines, see above
  guest_fixed_rate numeric(10,2) not null default 300,
  court_count int not null default 2 check (court_count between 1 and 20), -- courts booked, for the queue
  notes text,
  created_at timestamptz not null default now()
);

-- ─────────────────────────────────────────────
-- PAYMENT GROUPS: one row per "who pays" line on the sheet
-- e.g. Carl covering himself + 4 friends = headcount 5
-- ─────────────────────────────────────────────
create table payment_groups (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references sessions(id) on delete cascade,
  payer_id uuid not null references players(id) on delete restrict,
  payer_status_snapshot text not null check (payer_status_snapshot in ('regular', 'guest')),
  headcount int not null default 1 check (headcount > 0),
  members text, -- free-text note of who's covered, e.g. "Carl, wife, 3 friends"
  paid_at timestamptz, -- when they settled up; null = still owes
  created_at timestamptz not null default now()
);

-- ─────────────────────────────────────────────
-- EXTRA COSTS: free-form line items on a session (water, penalties,
-- parking, snacks…). Each item is either charged in full to one payment
-- group, or — when payment_group_id is null — split by headcount across
-- everyone (split_scope 'everyone') or across regulars only ('regulars').
-- Extras are pass-through: collected and paid straight back out, so they
-- don't change "funds generated".
-- ─────────────────────────────────────────────
create table extra_costs (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references sessions(id) on delete cascade,
  label text not null,
  amount numeric(10,2) not null default 0,
  payment_group_id uuid references payment_groups(id) on delete cascade, -- null = split (see split_scope)
  split_scope text not null default 'everyone'
    check (split_scope in ('everyone', 'regulars')),
  created_at timestamptz not null default now()
);

-- ─────────────────────────────────────────────
-- FUND SETTINGS: a single row of figures that aren't derived from sessions.
-- `opening_balance` is money already in the kitty before the first session
-- this app tracks, so "total accumulated funds" is truthful from day one.
-- ─────────────────────────────────────────────
create table fund_settings (
  id boolean primary key default true check (id),  -- the check pins this to one row
  opening_balance numeric(12,2) not null default 0,
  opening_as_of date,                              -- balance is as of the END of this day
  updated_at timestamptz not null default now()
);

-- ─────────────────────────────────────────────
-- FUND WITHDRAWALS: manual fund adjustments. kind = 'withdrawal' is money
-- taken out of the kitty (new shuttles, a court deposit, a team dinner) and
-- is subtracted from "total accumulated funds"; kind = 'deposit' is money
-- put in outside a session (a donation, a top-up) and is added to it.
-- amount is always positive; kind gives the direction.
-- ─────────────────────────────────────────────
create table fund_withdrawals (
  id uuid primary key default gen_random_uuid(),
  amount numeric(12,2) not null check (amount > 0),
  kind text not null default 'withdrawal' check (kind in ('withdrawal', 'deposit')),
  note text not null default '',
  withdrawn_on date not null default current_date,
  created_at timestamptz not null default now()
);

-- ─────────────────────────────────────────────
-- QUEUE ENTRIES: who is checked in to play this session. player_id links to
-- the roster when there is one; quick-added friends just have a name.
-- `rank` is a per-night copy of the player's rank, so it can be overridden.
-- "Playing" isn't stored: it's whoever is in an in-progress match.
--   waiting → in the queue, ordered by available_since (oldest first)
--   resting → sitting out; back in the queue once resting_until passes
--             (null resting_until = until the queue master brings them back)
--   left    → gone for the night, stats kept
-- ─────────────────────────────────────────────
create table queue_entries (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references sessions(id) on delete cascade,
  player_id uuid references players(id) on delete set null,
  display_name text not null,
  rank text not null default 'beginner'
    check (rank in ('newbie', 'beginner', 'intermediate', 'advanced')),
  state text not null default 'waiting'
    check (state in ('waiting', 'resting', 'left')),
  available_since timestamptz not null default now(),
  resting_until timestamptz,
  created_at timestamptz not null default now()
);

create index queue_entries_session_idx on queue_entries (session_id);
create index queue_entries_player_idx on queue_entries (player_id);
-- A roster player can only be checked in once per session.
create unique index queue_entries_session_player_key
  on queue_entries (session_id, player_id) where player_id is not null;

-- ─────────────────────────────────────────────
-- MATCHES: one game on one court. Scores stay null until the game ends.
-- Games run to 31; from 30-all play continues until a 2-point lead,
-- capped at 35.
-- ─────────────────────────────────────────────
create table matches (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references sessions(id) on delete cascade,
  court_no int not null check (court_no > 0),
  status text not null default 'in_progress'
    check (status in ('in_progress', 'done', 'void')),
  team_a_score int check (team_a_score between 0 and 99),
  team_b_score int check (team_b_score between 0 and 99),
  winner text check (winner in ('a', 'b')),
  started_at timestamptz not null default now(),
  ended_at timestamptz,
  created_at timestamptz not null default now()
);

create index matches_session_idx on matches (session_id);

-- MATCH PLAYERS: who was on which side of each match.
create table match_players (
  match_id uuid not null references matches(id) on delete cascade,
  entry_id uuid not null references queue_entries(id) on delete restrict,
  team text not null check (team in ('a', 'b')),
  primary key (match_id, entry_id)
);

create index match_players_entry_idx on match_players (entry_id);

-- Helpful view: everything pre-calculated, mirrors your spreadsheet.
-- Per-person court + shuttle rates are derived from session totals divided by
-- the sum of headcounts in that session.
create view session_summary with (security_invoker = on) as
with head_totals as (
  select
    session_id,
    sum(headcount) as total_headcount,
    sum(headcount) filter (where payer_status_snapshot <> 'guest') as regular_headcount
  from payment_groups
  group by session_id
),
rates as (
  select
    s.id as session_id,
    case
      when s.court_fee_mode = 'split'
        then s.court_fee_total / nullif(ht.total_headcount, 0)
      else s.court_fee_per_slot
    end as court_unit_cost,
    -- sum of every shuttle line; sessions without lines fall back to the
    -- single-shuttle columns
    coalesce(
      (select sum(coalesce((l->>'count')::numeric, 0) * coalesce((l->>'price_each')::numeric, 0))
         from jsonb_array_elements(s.shuttles) l),
      s.shuttle_count * s.shuttle_price_each
    ) / nullif(ht.total_headcount, 0) as shuttle_unit_cost
  from sessions s
  left join head_totals ht on ht.session_id = s.id
),
split_extras as (
  select
    session_id,
    sum(amount) filter (where split_scope <> 'regulars') as split_total,
    sum(amount) filter (where split_scope = 'regulars')  as regular_split_total
  from extra_costs
  where payment_group_id is null
  group by session_id
),
direct_extras as (
  select payment_group_id, sum(amount) as direct_total
  from extra_costs
  where payment_group_id is not null
  group by payment_group_id
),
-- each group's direct items + its share of the everyone-split ones
-- + (regulars only) its share of the regulars-only ones
group_extras as (
  select
    pg.id as group_id,
    coalesce(de.direct_total, 0)
      + coalesce(se.split_total / nullif(ht.total_headcount, 0), 0) * pg.headcount
      + case
          when pg.payer_status_snapshot = 'guest' then 0
          else coalesce(se.regular_split_total / nullif(ht.regular_headcount, 0), 0) * pg.headcount
        end as extras_total
  from payment_groups pg
  left join head_totals   ht on ht.session_id = pg.session_id
  left join split_extras  se on se.session_id = pg.session_id
  left join direct_extras de on de.payment_group_id = pg.id
)
select
  pg.id as group_id,
  s.id as session_id,
  s.session_date,
  s.label as session_label,
  p.name as payer_name,
  pg.payer_status_snapshot as status,
  pg.headcount,
  coalesce(r.court_unit_cost, 0) * pg.headcount as court_total,
  coalesce(r.shuttle_unit_cost, 0) * pg.headcount as shuttle_total,
  ge.extras_total,
  (coalesce(r.court_unit_cost, 0) + coalesce(r.shuttle_unit_cost, 0)) * pg.headcount
    + ge.extras_total as actual_cost,
  case
    when pg.payer_status_snapshot = 'guest'
      then s.guest_fixed_rate * pg.headcount + ge.extras_total
    else (coalesce(r.court_unit_cost, 0) + coalesce(r.shuttle_unit_cost, 0)) * pg.headcount
           + ge.extras_total
  end as amount_to_pay,
  case
    when pg.payer_status_snapshot = 'guest'
      then (s.guest_fixed_rate * pg.headcount)
           - ((coalesce(r.court_unit_cost, 0) + coalesce(r.shuttle_unit_cost, 0)) * pg.headcount)
    else 0
  end as funds_generated
from payment_groups pg
join sessions s on s.id = pg.session_id
join players p on p.id = pg.payer_id
left join rates r on r.session_id = s.id
join group_extras ge on ge.group_id = pg.id;

-- ─────────────────────────────────────────────
-- Row Level Security
-- Simple model: any authenticated user (you + co-admins) can read/write.
-- Tighten later if you add public read-only views.
-- ─────────────────────────────────────────────
alter table players enable row level security;
alter table player_groups enable row level security;
alter table shuttle_types enable row level security;
alter table sessions enable row level security;
alter table payment_groups enable row level security;
alter table extra_costs enable row level security;
alter table fund_settings enable row level security;
alter table fund_withdrawals enable row level security;
alter table queue_entries enable row level security;
alter table matches enable row level security;
alter table match_players enable row level security;

create policy "authenticated read players" on players for select using (auth.role() = 'authenticated');
create policy "authenticated write players" on players for all using (auth.role() = 'authenticated');

create policy "authenticated read shuttle_types" on shuttle_types for select using (auth.role() = 'authenticated');
create policy "authenticated write shuttle_types" on shuttle_types for all using (auth.role() = 'authenticated');

create policy "authenticated read player_groups" on player_groups for select using (auth.role() = 'authenticated');
create policy "authenticated write player_groups" on player_groups for all using (auth.role() = 'authenticated');

create policy "authenticated read sessions" on sessions for select using (auth.role() = 'authenticated');
create policy "authenticated write sessions" on sessions for all using (auth.role() = 'authenticated');

create policy "authenticated read groups" on payment_groups for select using (auth.role() = 'authenticated');
create policy "authenticated write groups" on payment_groups for all using (auth.role() = 'authenticated');

create policy "authenticated read extras" on extra_costs for select using (auth.role() = 'authenticated');
create policy "authenticated write extras" on extra_costs for all using (auth.role() = 'authenticated');

create policy "authenticated read fund_settings" on fund_settings for select using (auth.role() = 'authenticated');
create policy "authenticated write fund_settings" on fund_settings for all using (auth.role() = 'authenticated');

create policy "authenticated read fund_withdrawals" on fund_withdrawals for select using (auth.role() = 'authenticated');
create policy "authenticated write fund_withdrawals" on fund_withdrawals for all using (auth.role() = 'authenticated');

create policy "authenticated read queue_entries" on queue_entries for select using (auth.role() = 'authenticated');
create policy "authenticated write queue_entries" on queue_entries for all using (auth.role() = 'authenticated');

create policy "authenticated read matches" on matches for select using (auth.role() = 'authenticated');
create policy "authenticated write matches" on matches for all using (auth.role() = 'authenticated');

create policy "authenticated read match_players" on match_players for select using (auth.role() = 'authenticated');
create policy "authenticated write match_players" on match_players for all using (auth.role() = 'authenticated');

-- ─────────────────────────────────────────────
-- ALREADY HAVE A DATABASE?
-- Do not re-run this file — it creates tables from scratch.
-- Run supabase/migrate.sql instead: it adds every column and table
-- introduced since, backfills old data, and is safe to run twice.
-- ─────────────────────────────────────────────
