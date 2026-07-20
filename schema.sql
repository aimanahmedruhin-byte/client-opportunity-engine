-- =====================================================================
-- AI Client Opportunity Engine — Core Database Schema
-- Phase 0 / Phase 3 reference implementation
-- Target: Supabase (Postgres 15+)
--
-- How to apply:
--   Option A: paste this whole file into the Supabase SQL editor and run it
--   Option B: save as supabase/migrations/0001_core_schema.sql and run
--             `supabase db push`
-- =====================================================================

create extension if not exists "pgcrypto";
create extension if not exists "pg_trgm";

-- ---------------------------------------------------------------------
-- ENUMS
-- ---------------------------------------------------------------------
create type workspace_role as enum ('owner', 'admin', 'member', 'viewer');

create type lead_status as enum (
  'new', 'researching', 'qualified', 'contacted',
  'replied', 'meeting', 'proposal', 'won', 'lost'
);

create type research_status as enum (
  'pending', 'in_progress', 'complete', 'insufficient_evidence', 'failed'
);

create type message_channel as enum ('email', 'linkedin', 'social');
create type message_status as enum ('draft', 'approved', 'sent', 'failed');
create type confidence_level as enum ('low', 'medium', 'high');

create type activity_type as enum (
  'lead_created', 'researched', 'score_updated', 'message_generated',
  'message_edited', 'contacted', 'reply_received', 'status_changed',
  'meeting_booked', 'proposal_sent', 'won', 'lost'
);

-- ---------------------------------------------------------------------
-- PROFILES  (1:1 with auth.users — Phase 2 will add a handle_new_user()
-- trigger on auth.users that creates this row automatically at signup)
-- ---------------------------------------------------------------------
create table profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  full_name   text,
  avatar_url  text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- WORKSPACES
-- ---------------------------------------------------------------------
create table workspaces (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  slug        text not null unique,
  created_by  uuid not null references auth.users(id),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table workspace_members (
  id           uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references workspaces(id) on delete cascade,
  user_id      uuid not null references auth.users(id) on delete cascade,
  role         workspace_role not null default 'member',
  created_at   timestamptz not null default now(),
  unique (workspace_id, user_id)
);

create index workspace_members_user_idx on workspace_members (user_id);

-- Bootstraps a workspace + owner membership atomically. This exists because
-- RLS alone can't solve the chicken-and-egg problem of "insert the first
-- member row for a workspace that has no members yet" — the function runs
-- as security definer so it can do both inserts in one trusted step.
create or replace function create_workspace(workspace_name text, workspace_slug text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  new_workspace_id uuid;
begin
  insert into workspaces (name, slug, created_by)
  values (workspace_name, workspace_slug, auth.uid())
  returning id into new_workspace_id;

  insert into workspace_members (workspace_id, user_id, role)
  values (new_workspace_id, auth.uid(), 'owner');

  return new_workspace_id;
end;
$$;

-- ---------------------------------------------------------------------
-- CAMPAIGNS
-- ---------------------------------------------------------------------
create table campaigns (
  id                        uuid primary key default gen_random_uuid(),
  workspace_id              uuid not null references workspaces(id) on delete cascade,
  name                      text not null,
  description               text,
  target_industry           text,
  target_locations          text[] not null default '{}',
  target_services           text[] not null default '{}',
  ideal_client_description  text,
  minimum_score             int not null default 0 check (minimum_score between 0 and 100),
  status                    text not null default 'active',
  created_at                timestamptz not null default now(),
  updated_at                timestamptz not null default now()
);

create index campaigns_workspace_idx on campaigns (workspace_id);

-- ---------------------------------------------------------------------
-- LEADS
-- ---------------------------------------------------------------------
create table leads (
  id                    uuid primary key default gen_random_uuid(),
  workspace_id          uuid not null references workspaces(id) on delete cascade,
  campaign_id           uuid references campaigns(id) on delete set null,
  business_name         text not null,
  industry              text,
  location              text,
  website_url           text,
  phone                 text,
  public_contact_route  text,
  source                text not null,
  source_reference      text,
  status                lead_status not null default 'new',
  opportunity_score     int check (opportunity_score between 0 and 100),
  assigned_to           uuid references auth.users(id),
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now()
);

-- one lead per known website per workspace (case-insensitive)
create unique index leads_unique_website_idx
  on leads (workspace_id, lower(website_url))
  where website_url is not null;

create index leads_workspace_idx on leads (workspace_id);
create index leads_campaign_idx on leads (campaign_id);
create index leads_status_idx on leads (workspace_id, status);
create index leads_name_trgm_idx on leads using gin (business_name gin_trgm_ops);

-- ---------------------------------------------------------------------
-- LEAD RESEARCH
-- workspace_id is denormalized from leads (auto-filled by trigger below)
-- purely so RLS policies stay a single indexed lookup instead of a join.
-- ---------------------------------------------------------------------
create table lead_research (
  id                            uuid primary key default gen_random_uuid(),
  lead_id                       uuid not null references leads(id) on delete cascade,
  workspace_id                  uuid not null references workspaces(id) on delete cascade,
  business_summary              text,
  website_observations          text,
  brand_observations            text,
  social_presence_observations  text,
  identified_problems           text[] not null default '{}',
  recommended_services          text[] not null default '{}',
  recommended_outreach_angle    text,
  evidence                      text[] not null default '{}',
  confidence                    confidence_level,
  research_status               research_status not null default 'pending',
  researched_at                 timestamptz,
  created_at                    timestamptz not null default now()
);

create index lead_research_lead_idx on lead_research (lead_id);
create index lead_research_workspace_idx on lead_research (workspace_id);

-- ---------------------------------------------------------------------
-- LEAD SCORES
-- ---------------------------------------------------------------------
create table lead_scores (
  id                         uuid primary key default gen_random_uuid(),
  lead_id                    uuid not null references leads(id) on delete cascade,
  workspace_id               uuid not null references workspaces(id) on delete cascade,
  service_fit_score          int check (service_fit_score between 0 and 100),
  need_score                 int check (need_score between 0 and 100),
  business_potential_score   int check (business_potential_score between 0 and 100),
  timing_score               int check (timing_score between 0 and 100),
  reachability_score         int check (reachability_score between 0 and 100),
  overall_score              int check (overall_score between 0 and 100),
  score_reasoning            text[] not null default '{}',
  weights_used               jsonb,
  created_at                 timestamptz not null default now()
);

create index lead_scores_lead_idx on lead_scores (lead_id);
create index lead_scores_workspace_idx on lead_scores (workspace_id);

-- ---------------------------------------------------------------------
-- OUTREACH MESSAGES
-- ---------------------------------------------------------------------
create table outreach_messages (
  id                uuid primary key default gen_random_uuid(),
  lead_id           uuid not null references leads(id) on delete cascade,
  workspace_id      uuid not null references workspaces(id) on delete cascade,
  channel           message_channel not null,
  subject           text,
  message_body      text not null,
  status            message_status not null default 'draft',
  generated_by_ai   boolean not null default true,
  reviewed_by_user  boolean not null default false,
  sent_at           timestamptz,
  created_at        timestamptz not null default now()
);

create index outreach_lead_idx on outreach_messages (lead_id);
create index outreach_workspace_idx on outreach_messages (workspace_id);

-- Auto-fill workspace_id on the three child tables above from their parent lead.
create or replace function set_workspace_id_from_lead()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  select workspace_id into new.workspace_id from leads where id = new.lead_id;
  return new;
end;
$$;

create trigger trg_lead_research_workspace
  before insert on lead_research
  for each row execute function set_workspace_id_from_lead();

create trigger trg_lead_scores_workspace
  before insert on lead_scores
  for each row execute function set_workspace_id_from_lead();

create trigger trg_outreach_workspace
  before insert on outreach_messages
  for each row execute function set_workspace_id_from_lead();

-- ---------------------------------------------------------------------
-- ACTIVITIES — append-only audit trail (no update/delete policies below,
-- so rows are immutable once written, by default-deny)
-- ---------------------------------------------------------------------
create table activities (
  id            uuid primary key default gen_random_uuid(),
  workspace_id  uuid not null references workspaces(id) on delete cascade,
  lead_id       uuid references leads(id) on delete cascade,
  user_id       uuid references auth.users(id),
  type          activity_type not null,
  metadata      jsonb,
  created_at    timestamptz not null default now()
);

create index activities_workspace_idx on activities (workspace_id);
create index activities_lead_idx on activities (lead_id);

-- ---------------------------------------------------------------------
-- TASKS
-- ---------------------------------------------------------------------
create table tasks (
  id            uuid primary key default gen_random_uuid(),
  workspace_id  uuid not null references workspaces(id) on delete cascade,
  lead_id       uuid references leads(id) on delete cascade,
  assigned_to   uuid references auth.users(id),
  title         text not null,
  due_at        timestamptz,
  completed     boolean not null default false,
  created_at    timestamptz not null default now()
);

create index tasks_workspace_idx on tasks (workspace_id);
create index tasks_open_due_idx on tasks (workspace_id, due_at) where completed = false;

-- ---------------------------------------------------------------------
-- SUBSCRIPTIONS + USAGE  (billing scaffolding only — no Stripe wiring yet)
-- ---------------------------------------------------------------------
create table subscriptions (
  id                   uuid primary key default gen_random_uuid(),
  workspace_id         uuid not null unique references workspaces(id) on delete cascade,
  plan                 text not null default 'free',
  status               text not null default 'active',
  current_period_end   timestamptz,
  created_at           timestamptz not null default now()
);

create table usage_records (
  id            uuid primary key default gen_random_uuid(),
  workspace_id  uuid not null references workspaces(id) on delete cascade,
  metric        text not null,
  quantity      int not null default 1,
  recorded_at   timestamptz not null default now()
);

create index usage_records_workspace_idx on usage_records (workspace_id, metric);

-- ---------------------------------------------------------------------
-- updated_at helper
-- ---------------------------------------------------------------------
create or replace function handle_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

create trigger set_updated_at before update on profiles   for each row execute function handle_updated_at();
create trigger set_updated_at before update on workspaces for each row execute function handle_updated_at();
create trigger set_updated_at before update on campaigns  for each row execute function handle_updated_at();
create trigger set_updated_at before update on leads      for each row execute function handle_updated_at();

-- =====================================================================
-- ROW LEVEL SECURITY
-- Pattern used throughout: a row is visible/writable only if its
-- workspace_id appears in the caller's own workspace_members rows.
-- =====================================================================

alter table profiles          enable row level security;
alter table workspaces        enable row level security;
alter table workspace_members enable row level security;
alter table campaigns         enable row level security;
alter table leads             enable row level security;
alter table lead_research     enable row level security;
alter table lead_scores       enable row level security;
alter table outreach_messages enable row level security;
alter table activities        enable row level security;
alter table tasks             enable row level security;
alter table subscriptions     enable row level security;
alter table usage_records     enable row level security;

-- profiles
create policy "profiles_select_own" on profiles for select to authenticated
  using (auth.uid() = id);
create policy "profiles_insert_own" on profiles for insert to authenticated
  with check (auth.uid() = id);
create policy "profiles_update_own" on profiles for update to authenticated
  using (auth.uid() = id);

-- workspaces
create policy "workspaces_select" on workspaces for select to authenticated
  using (id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "workspaces_update" on workspaces for update to authenticated
  using (id in (select workspace_id from workspace_members where user_id = auth.uid() and role in ('owner','admin')));
create policy "workspaces_delete" on workspaces for delete to authenticated
  using (id in (select workspace_id from workspace_members where user_id = auth.uid() and role = 'owner'));

-- workspace_members (insert happens through create_workspace() for the
-- first row; this policy covers subsequent invites)
create policy "members_select" on workspace_members for select to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "members_insert" on workspace_members for insert to authenticated
  with check (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid() and role in ('owner','admin')));
create policy "members_delete" on workspace_members for delete to authenticated
  using (
    user_id = auth.uid()
    or workspace_id in (select workspace_id from workspace_members where user_id = auth.uid() and role in ('owner','admin'))
  );

-- campaigns
create policy "campaigns_select" on campaigns for select to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "campaigns_insert" on campaigns for insert to authenticated
  with check (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "campaigns_update" on campaigns for update to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "campaigns_delete" on campaigns for delete to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid() and role in ('owner','admin')));

-- leads
create policy "leads_select" on leads for select to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "leads_insert" on leads for insert to authenticated
  with check (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "leads_update" on leads for update to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "leads_delete" on leads for delete to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid() and role in ('owner','admin')));

-- lead_research
create policy "lead_research_select" on lead_research for select to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "lead_research_insert" on lead_research for insert to authenticated
  with check (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "lead_research_update" on lead_research for update to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));

-- lead_scores
create policy "lead_scores_select" on lead_scores for select to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "lead_scores_insert" on lead_scores for insert to authenticated
  with check (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));

-- outreach_messages
create policy "outreach_select" on outreach_messages for select to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "outreach_insert" on outreach_messages for insert to authenticated
  with check (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "outreach_update" on outreach_messages for update to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));

-- activities (append-only: select + insert only)
create policy "activities_select" on activities for select to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "activities_insert" on activities for insert to authenticated
  with check (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));

-- tasks
create policy "tasks_select" on tasks for select to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "tasks_insert" on tasks for insert to authenticated
  with check (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "tasks_update" on tasks for update to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "tasks_delete" on tasks for delete to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid() and role in ('owner','admin')));

-- subscriptions / usage_records — read-only from the app; written by a
-- server-role billing job later, so no insert/update/delete policy yet
create policy "subscriptions_select" on subscriptions for select to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
create policy "usage_records_select" on usage_records for select to authenticated
  using (workspace_id in (select workspace_id from workspace_members where user_id = auth.uid()));
