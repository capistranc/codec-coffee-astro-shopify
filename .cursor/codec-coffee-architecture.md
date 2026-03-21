# Codec Coffee — Architecture Spec

## Stack

| Layer        | Technology                | Role                              |
| ------------ | ------------------------- | --------------------------------- |
| Frontend     | Astro 5 + React islands   | Storefront + rewards dashboard    |
| Commerce     | Shopify Storefront API    | Products, cart, checkout          |
| Database     | Supabase PostgreSQL       | Users, points, referrals, orders  |
| Auth         | Supabase Auth             | Email/password + session cookies  |
| Hosting      | Netlify (free tier)       | Static CDN + serverless functions |
| Email        | Resend (free tier, 100/day) | Referral invite emails          |

---

## Rendering Strategy

Astro's hybrid rendering is the key architectural decision. Pages are
**static by default** and opt into SSR only when they need auth or
real-time data.

### Static (prerendered at build, served from CDN)

- `/` — Landing page, featured products
- `/products/` — Product listing grid
- `/products/[handle]` — Individual product pages
- `/collections/[handle]` — Collection pages

These pages fetch from Shopify's Storefront API **at build time**. They
ship zero JavaScript unless a React island is present (cart button,
variant selector). Rebuild triggered by Shopify webhook on product
change, or on deploy.

### SSR (rendered per-request as Netlify Functions)

- `/dashboard/*` — Rewards dashboard (auth-gated)
- `/auth/*` — Login, signup, callback, logout
- `/api/*` — All server endpoints

Dashboard pages check the Supabase session cookie in middleware. If no
valid session, redirect to `/auth/login`. The middleware runs on
Netlify Edge Functions for lowest latency.

### React Islands (hydrated client-side components)

Interactive components that need client state:

- `CartDrawer.tsx` — Shopify cart state via nanostores
- `VariantSelector.tsx` — Product option selection
- `QuantityPicker.tsx` — Bulk discount quantity UI
- `PointsBalance.tsx` — Real-time points display
- `TierProgress.tsx` — Progress bar toward L2 unlock
- `ReferralTree.tsx` — Visual referral hierarchy
- `ReferralInvite.tsx` — Email invite form
- `CommissionTable.tsx` — Commission earnings list
- `OrderHistory.tsx` — Past orders from Supabase
- `LoginForm.tsx` / `SignUpForm.tsx` — Auth forms

Usage in `.astro` files:

```astro
---
import CartDrawer from '../components/shopify/CartDrawer.tsx';
---
<CartDrawer client:load />
```

`client:load` hydrates immediately. Use `client:visible` for
below-the-fold components like `ReferralTree` to keep initial JS
payload small.

---

## Shopify Integration

### Storefront API Client (`src/lib/shopify/client.ts`)

```typescript
const SHOPIFY_DOMAIN = import.meta.env.PUBLIC_SHOPIFY_DOMAIN;
const SHOPIFY_TOKEN = import.meta.env.PUBLIC_SHOPIFY_TOKEN;

export async function shopifyFetch<T>(query: string, variables?: Record<string, unknown>): Promise<T> {
  const res = await fetch(`https://${SHOPIFY_DOMAIN}/api/2025-01/graphql.json`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'X-Shopify-Storefront-Access-Token': SHOPIFY_TOKEN,
    },
    body: JSON.stringify({ query, variables }),
  });
  const { data, errors } = await res.json();
  if (errors) throw new Error(errors.map((e: any) => e.message).join('\n'));
  return data;
}
```

### Key Queries (`src/lib/shopify/queries.ts`)

- `GET_PRODUCTS` — All products with variants, images, prices
- `GET_PRODUCT_BY_HANDLE` — Single product detail
- `GET_COLLECTION_BY_HANDLE` — Products in a collection
- `CREATE_CART` / `ADD_TO_CART` / `UPDATE_CART` — Cart mutations
- `GET_CART` — Current cart state

### Cart State

Use `nanostores` for cross-island cart state (works with Astro islands):

```typescript
// src/lib/shopify/cart-store.ts
import { atom } from 'nanostores';
export const cartId = atom<string | null>(null);
export const cartItems = atom<CartItem[]>([]);
export const cartOpen = atom<boolean>(false);
```

Both `CartButton` and `CartDrawer` islands subscribe to the same store.

### Shopify Webhook → Order Sync

Shopify sends `orders/create` webhook to `/api/webhooks/shopify-order`.

The handler:
1. Verifies HMAC signature (Shopify shared secret)
2. Looks up user by email in Supabase `profiles`
3. Inserts row into `orders` table
4. Awards points: `quantity × 25` → `points_ledger`
5. Updates `profiles.total_points`
6. Walks referral tree → inserts `commissions` rows
7. Checks tier unlock conditions

---

## Supabase Schema

### profiles

Extends Supabase Auth `auth.users`. Created via trigger on signup.

```sql
create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  referral_code text unique not null default nanoid(8),
  referred_by uuid references public.profiles(id),
  total_points int not null default 0,
  referral_count int not null default 0,
  tier text not null default 'L1' check (tier in ('L1', 'L2')),
  created_at timestamptz not null default now()
);
```

### referrals

Tracks the referral graph. `level` = depth from original referrer.

```sql
create table public.referrals (
  id uuid primary key default gen_random_uuid(),
  referrer_id uuid not null references public.profiles(id),
  referred_id uuid not null references public.profiles(id),
  level int not null check (level in (1, 2)),
  created_at timestamptz not null default now(),
  unique (referrer_id, referred_id)
);
```

### orders

Synced from Shopify webhook. Source of truth stays in Shopify; this is
for rewards calculation only.

```sql
create table public.orders (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id),
  shopify_order_id text unique not null,
  quantity int not null,
  total_amount numeric(10,2) not null,
  status text not null default 'completed',
  created_at timestamptz not null default now()
);
```

### points_ledger

Append-only ledger. Never update/delete — always insert.

```sql
create table public.points_ledger (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id),
  order_id uuid references public.orders(id),
  points int not null,
  type text not null check (type in ('earn', 'redeem')),
  description text,
  created_at timestamptz not null default now()
);
```

### commissions

```sql
create table public.commissions (
  id uuid primary key default gen_random_uuid(),
  beneficiary_id uuid not null references public.profiles(id),
  order_id uuid not null references public.orders(id),
  source_user_id uuid not null references public.profiles(id),
  level int not null check (level in (1, 2)),
  rate numeric(3,2) not null,
  amount numeric(10,2) not null,
  status text not null default 'pending' check (status in ('pending', 'paid')),
  created_at timestamptz not null default now()
);
```

### RLS Policies

```sql
-- Users can only read their own profile
alter table public.profiles enable row level security;
create policy "Users read own profile"
  on public.profiles for select
  using (auth.uid() = id);

-- Users can only read their own orders
alter table public.orders enable row level security;
create policy "Users read own orders"
  on public.orders for select
  using (auth.uid() = user_id);

-- Users can only read their own points
alter table public.points_ledger enable row level security;
create policy "Users read own points"
  on public.points_ledger for select
  using (auth.uid() = user_id);

-- Users can only read their own commissions
alter table public.commissions enable row level security;
create policy "Users read own commissions"
  on public.commissions for select
  using (auth.uid() = beneficiary_id);

-- Users can read referrals they made
alter table public.referrals enable row level security;
create policy "Users read own referrals"
  on public.referrals for select
  using (auth.uid() = referrer_id);
```

All **writes** go through API routes using the Supabase **service role
key** (server-side only). No client-side inserts.

---

## Rewards Business Logic

### Points (`src/lib/rewards/points.ts`)

```typescript
export const POINTS_PER_BAG = 25;

export function calculatePoints(quantity: number): number {
  return quantity * POINTS_PER_BAG;
}
```

### Tier Unlock (`src/lib/rewards/tiers.ts`)

```typescript
export const L2_REQUIREMENTS = {
  referrals: 12,
  points: 1200,
};

export function checkTierUnlock(profile: Profile): boolean {
  return (
    profile.tier === 'L1' &&
    profile.referral_count >= L2_REQUIREMENTS.referrals &&
    profile.total_points >= L2_REQUIREMENTS.points
  );
}
```

### Commission Calculation (`src/lib/rewards/commissions.ts`)

```typescript
export const COMMISSION_RATES = {
  L1: 0.05,  // 5% from direct referrals
  L2: 0.10,  // 10% from second-level referrals
};

export async function processCommissions(
  order: Order,
  supabase: SupabaseClient
) {
  // Get the buyer's profile
  const buyer = await getProfile(order.user_id, supabase);
  if (!buyer.referred_by) return; // No referrer, no commission

  // L1: Direct referrer always gets 5%
  const l1Referrer = await getProfile(buyer.referred_by, supabase);
  await insertCommission({
    beneficiary_id: l1Referrer.id,
    order_id: order.id,
    source_user_id: buyer.id,
    level: 1,
    rate: COMMISSION_RATES.L1,
    amount: order.total_amount * COMMISSION_RATES.L1,
  }, supabase);

  // L2: Referrer's referrer gets 10% IF they've unlocked L2
  if (l1Referrer.referred_by) {
    const l2Referrer = await getProfile(l1Referrer.referred_by, supabase);
    if (l2Referrer.tier === 'L2') {
      await insertCommission({
        beneficiary_id: l2Referrer.id,
        order_id: order.id,
        source_user_id: buyer.id,
        level: 2,
        rate: COMMISSION_RATES.L2,
        amount: order.total_amount * COMMISSION_RATES.L2,
      }, supabase);
    }
  }
}
```

---

## Middleware (`src/middleware/index.ts`)

```typescript
import { defineMiddleware } from 'astro:middleware';
import { createServerClient } from './lib/supabase/server';

export const onRequest = defineMiddleware(async (context, next) => {
  // Only protect /dashboard/* routes
  if (!context.url.pathname.startsWith('/dashboard')) {
    return next();
  }

  const supabase = createServerClient(context);
  const { data: { session } } = await supabase.auth.getSession();

  if (!session) {
    return context.redirect('/auth/login');
  }

  // Attach user to locals for downstream pages
  context.locals.user = session.user;
  context.locals.supabase = supabase;

  return next();
});
```

---

## Astro Config (`astro.config.mjs`)

```javascript
import { defineConfig } from 'astro/config';
import netlify from '@astrojs/netlify';
import react from '@astrojs/react';
import tailwind from '@astrojs/tailwind';

export default defineConfig({
  output: 'server',
  adapter: netlify({
    edgeMiddleware: true,
  }),
  integrations: [react(), tailwind()],
});
```

Setting `output: 'server'` makes SSR the default. Static pages opt in
with `export const prerender = true` in their frontmatter.

---

## Environment Variables (`.env.example`)

```env
# Shopify Storefront API
PUBLIC_SHOPIFY_DOMAIN=codec-coffee.myshopify.com
PUBLIC_SHOPIFY_TOKEN=your-storefront-access-token
SHOPIFY_WEBHOOK_SECRET=your-webhook-hmac-secret

# Supabase
PUBLIC_SUPABASE_URL=https://xxx.supabase.co
PUBLIC_SUPABASE_ANON_KEY=your-anon-key
SUPABASE_SERVICE_ROLE_KEY=your-service-role-key

# Email (Resend)
RESEND_API_KEY=your-resend-key

# Site
PUBLIC_SITE_URL=https://codecoffee.com
```

---

## Build Order (suggested implementation sequence)

1. **Scaffold** — Clone astro-shopify starter, add Netlify adapter + Supabase
2. **Auth** — Supabase signup/login with referral code in URL
3. **Schema** — Run Supabase migrations, set up RLS
4. **Webhook** — Shopify order webhook → order sync + points
5. **Dashboard** — Points balance, order history, tier display
6. **Referrals** — Invite flow, referral tree, L2 unlock logic
7. **Commissions** — Commission calc on order, payout history
8. **Polish** — Bulk discount UI, email templates, error handling
