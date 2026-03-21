-- ============================================
-- Codec Coffee — Supabase Migrations
-- Run in order in Supabase SQL Editor
-- ============================================

-- 001: Profiles
-- Extends auth.users with rewards-specific fields
-- ============================================

create extension if not exists pgcrypto;

-- Simple nanoid generator for referral codes
create or replace function nanoid(size int default 8)
returns text as $$
declare
  id text := '';
  i int := 0;
  chars text := 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789';
begin
  while i < size loop
    id := id || substr(chars, floor(random() * length(chars) + 1)::int, 1);
    i := i + 1;
  end loop;
  return id;
end;
$$ language plpgsql;

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  referral_code text unique not null default nanoid(8),
  referred_by uuid references public.profiles(id),
  total_points int not null default 0,
  referral_count int not null default 0,
  tier text not null default 'L1' check (tier in ('L1', 'L2')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index idx_profiles_referral_code on public.profiles(referral_code);
create index idx_profiles_referred_by on public.profiles(referred_by);

-- Auto-create profile on auth.users insert
create or replace function public.handle_new_user()
returns trigger as $$
begin
  insert into public.profiles (id, email)
  values (new.id, new.email);
  return new;
end;
$$ language plpgsql security definer;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();


-- 002: Referrals
-- Tracks referral relationships (1 or 2 levels deep)
-- ============================================

create table public.referrals (
  id uuid primary key default gen_random_uuid(),
  referrer_id uuid not null references public.profiles(id),
  referred_id uuid not null references public.profiles(id),
  level int not null check (level in (1, 2)),
  created_at timestamptz not null default now(),
  unique (referrer_id, referred_id)
);

create index idx_referrals_referrer on public.referrals(referrer_id);
create index idx_referrals_referred on public.referrals(referred_id);


-- 003: Orders
-- Synced from Shopify webhook (source of truth = Shopify)
-- ============================================

create table public.orders (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id),
  shopify_order_id text unique not null,
  shopify_order_number text,
  quantity int not null default 1,
  total_amount numeric(10,2) not null,
  currency text not null default 'USD',
  status text not null default 'completed',
  created_at timestamptz not null default now()
);

create index idx_orders_user on public.orders(user_id);
create index idx_orders_shopify on public.orders(shopify_order_id);


-- 004: Points Ledger
-- Append-only. Never update or delete rows.
-- ============================================

create table public.points_ledger (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id),
  order_id uuid references public.orders(id),
  points int not null,
  type text not null check (type in ('earn', 'redeem')),
  description text,
  created_at timestamptz not null default now()
);

create index idx_points_user on public.points_ledger(user_id);
create index idx_points_order on public.points_ledger(order_id);

-- Keep profiles.total_points in sync automatically
create or replace function public.update_total_points()
returns trigger as $$
begin
  update public.profiles
  set total_points = (
    select coalesce(sum(
      case when type = 'earn' then points else -points end
    ), 0)
    from public.points_ledger
    where user_id = new.user_id
  ),
  updated_at = now()
  where id = new.user_id;
  return new;
end;
$$ language plpgsql security definer;

create trigger on_points_changed
  after insert on public.points_ledger
  for each row execute function public.update_total_points();


-- 005: Commissions
-- Calculated when orders come in via webhook
-- ============================================

create table public.commissions (
  id uuid primary key default gen_random_uuid(),
  beneficiary_id uuid not null references public.profiles(id),
  order_id uuid not null references public.orders(id),
  source_user_id uuid not null references public.profiles(id),
  level int not null check (level in (1, 2)),
  rate numeric(3,2) not null,
  amount numeric(10,2) not null,
  status text not null default 'pending' check (status in ('pending', 'paid')),
  created_at timestamptz not null default now(),
  paid_at timestamptz
);

create index idx_commissions_beneficiary on public.commissions(beneficiary_id);
create index idx_commissions_order on public.commissions(order_id);


-- 006: RLS Policies
-- Users read their own data. All writes via service role key.
-- ============================================

alter table public.profiles enable row level security;
alter table public.referrals enable row level security;
alter table public.orders enable row level security;
alter table public.points_ledger enable row level security;
alter table public.commissions enable row level security;

-- Profiles: read own
create policy "Users read own profile"
  on public.profiles for select
  using (auth.uid() = id);

-- Profiles: update own (limited fields)
create policy "Users update own profile"
  on public.profiles for update
  using (auth.uid() = id)
  with check (auth.uid() = id);

-- Orders: read own
create policy "Users read own orders"
  on public.orders for select
  using (auth.uid() = user_id);

-- Points: read own
create policy "Users read own points"
  on public.points_ledger for select
  using (auth.uid() = user_id);

-- Commissions: read own
create policy "Users read own commissions"
  on public.commissions for select
  using (auth.uid() = beneficiary_id);

-- Referrals: read where you are the referrer
create policy "Users read referrals they made"
  on public.referrals for select
  using (auth.uid() = referrer_id);

-- Referrals: also read where you were referred (for display)
create policy "Users read their own referral record"
  on public.referrals for select
  using (auth.uid() = referred_id);


-- 007: Tier auto-upgrade function
-- Check after every points update and referral insert
-- ============================================

create or replace function public.check_tier_upgrade()
returns trigger as $$
declare
  profile_record public.profiles;
begin
  select * into profile_record
  from public.profiles
  where id = new.user_id;

  if profile_record.tier = 'L1'
    and profile_record.total_points >= 1200
    and profile_record.referral_count >= 12
  then
    update public.profiles
    set tier = 'L2', updated_at = now()
    where id = new.user_id;
  end if;

  return new;
end;
$$ language plpgsql security definer;

create trigger on_points_check_tier
  after insert on public.points_ledger
  for each row execute function public.check_tier_upgrade();

-- Also update referral_count and check tier on new referral
create or replace function public.update_referral_count()
returns trigger as $$
begin
  update public.profiles
  set referral_count = (
    select count(*) from public.referrals
    where referrer_id = new.referrer_id and level = 1
  ),
  updated_at = now()
  where id = new.referrer_id;

  -- Check tier upgrade for referrer
  perform public.check_tier_upgrade_for(new.referrer_id);
  return new;
end;
$$ language plpgsql security definer;

create or replace function public.check_tier_upgrade_for(uid uuid)
returns void as $$
declare
  profile_record public.profiles;
begin
  select * into profile_record
  from public.profiles where id = uid;

  if profile_record.tier = 'L1'
    and profile_record.total_points >= 1200
    and profile_record.referral_count >= 12
  then
    update public.profiles
    set tier = 'L2', updated_at = now()
    where id = uid;
  end if;
end;
$$ language plpgsql security definer;

create trigger on_referral_count_update
  after insert on public.referrals
  for each row execute function public.update_referral_count();
