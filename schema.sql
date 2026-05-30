-- NFT Stream — Supabase schema (public template, no secrets)
--
-- Two tables that bind an NFT sale/collection to a verified creator and attach
-- stream / upload / link / premiere content to its NFTs, with rarity-gated
-- visibility. Owner-scoped RLS; anon may read only public+active rows. Holder-
-- gated rows are served exclusively by a service-role watch worker after an
-- on-chain ownership + tier check, so gated playback ids never reach an
-- unauthenticated client.
--
-- Apply to a hosted Supabase project from a dynamic IP via the SESSION POOLER
--   host=aws-1-<region>.pooler.supabase.com  port=5432
--   user=postgres.<project-ref>             sslmode=require
-- (the direct db.<ref>.supabase.co host aggressively rate-limits failed auth).

-- 1. sale/collection <-> creator binding, written only by the verified creator
create table if not exists public.nft_sale_links (
  sale_address   text primary key,                -- lowercased sale/collection contract
  chain_id       integer not null default 42161,
  user_id        uuid not null references auth.users(id) on delete cascade,
  creator_wallet text not null,                    -- lowercased; == on-chain creator/admin
  network_id     uuid,                             -- optional FK to your own channels table
  verified_at    timestamptz not null default now(),
  created_at     timestamptz not null default now()
);

create index if not exists nft_sale_links_user_idx on public.nft_sale_links(user_id);

-- 2. content attached to a sale's NFTs
create table if not exists public.nft_streams (
  id                   uuid primary key default gen_random_uuid(),
  sale_address         text not null references public.nft_sale_links(sale_address) on delete cascade,
  user_id              uuid not null references auth.users(id) on delete cascade,
  creator_wallet       text not null,
  kind                 text not null check (kind in ('live','upload','link')),
  livepeer_playback_id text,
  livepeer_asset_id    text,
  external_url         text,                        -- private link (kind='link')
  title                text not null,
  description          text,
  thumbnail_url        text,
  visibility           text not null default 'public' check (visibility in ('public','holders')),
  min_tier             smallint not null default 0 check (min_tier between 0 and 2), -- 0 Bronze,1 Silver,2 Gold
  token_id             bigint,                       -- null = whole sale; set = a specific token
  is_premiere          boolean not null default false,
  premiere_date        timestamptz,
  is_active            boolean not null default true,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now()
);

create index if not exists nft_streams_sale_idx on public.nft_streams (sale_address) where is_active;
create index if not exists nft_streams_user_idx on public.nft_streams (user_id);

-- RLS: owner-scoped writes (auth.uid()), public read of public/active content.
alter table public.nft_sale_links enable row level security;
alter table public.nft_streams    enable row level security;

-- binding is public, non-sensitive -> anyone may read; only the owner may write
drop policy if exists nft_sale_links_public_read on public.nft_sale_links;
create policy nft_sale_links_public_read on public.nft_sale_links
  for select using (true);
drop policy if exists nft_sale_links_owner_write on public.nft_sale_links;
create policy nft_sale_links_owner_write on public.nft_sale_links
  for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- streams: anon may read ONLY public + active rows. Holder-gated rows are served
-- exclusively by the service-role watch worker after an on-chain check.
drop policy if exists nft_streams_public_read on public.nft_streams;
create policy nft_streams_public_read on public.nft_streams
  for select using (is_active and visibility = 'public');
drop policy if exists nft_streams_owner_all on public.nft_streams;
create policy nft_streams_owner_all on public.nft_streams
  for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

grant select on public.nft_sale_links, public.nft_streams to anon, authenticated;
grant insert, update, delete on public.nft_sale_links, public.nft_streams to authenticated;
