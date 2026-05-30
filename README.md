# NFT Stream — Reusable Template for NFT Sales

Attach a **stream / upload / private link / scheduled premiere** to the Position
NFTs of any NFT sale, with **rarity-gated visibility**: common-tier NFTs surface a
PUBLIC stream anyone can watch; rare-tier NFTs hold PRIVATE, holder-gated content
that is only revealed after an on-chain ownership + tier check.

This document is the generalized pattern, distilled from the first live deployment
(the "Shadow Reborn" SDM sale). It contains **no secrets, keys, or API tokens** —
everything here is public-safe.

---

## Architecture

Three independent layers, each reusable as-is for a new sale:

```
   ┌─────────────────────────┐     tokenURI() returns metadata JSON with
   │  1. On-chain Renderer   │     external_url + animation_url =
   │  (Solidity, per sale)   │ ──▶ https://<watch-worker>/<sale>/<tokenId>
   └─────────────────────────┘
                │  wallet / marketplace opens the deep-link
                ▼
   ┌─────────────────────────┐     reads on-chain card (tokenURI, tier) +
   │  2. Watch Worker        │ ──▶ attached streams from the DB. Public streams
   │  (Cloudflare Worker)    │     embed inline; holder-gated reveal via /api/unlock
   └─────────────────────────┘     (recover signature → ownerOf + tier check).
                │  service-role reads, never exposes gated ids to anon
                ▼
   ┌─────────────────────────┐     nft_sale_links  (sale ⇄ creator, verified)
   │  3. Supabase (Postgres) │     nft_streams     (content attached to a sale/NFT)
   │  RLS-gated tables       │     owner-scoped writes, public-read public rows only
   └─────────────────────────┘
                ▲  creator attaches via a signed-message verify flow
   ┌─────────────────────────┐
   │  4. Creator Attach UI   │     wallet personal_sign → server recovers signer →
   │  (dashboard tab)        │     require signer == on-chain sale admin/creator →
   └─────────────────────────┘     insert nft_sale_links + nft_streams
```

The Worker is **already multi-sale**: `GET /<sale>/<tokenId>` works for any sale
address. A new sale needs only (a) its own renderer pointing at the same Worker and
(b) its rows in the DB. You do **not** redeploy the Worker per sale.

---

## 1. On-chain renderer (per sale)

A stateless renderer whose `render(presale, tokenId)` builds the metadata JSON and
injects the watch deep-link. The only sale-specific knowledge is the base URL.

```solidity
// inside render(address presale, uint256 tokenId) -> string memory json
string memory watchUrl = string.concat(
    "https://<watch-worker-domain>/",
    Strings.toHexString(uint160(presale), 20), // lowercase 0x-address
    "/",
    Strings.toString(tokenId)
);
// inject into the metadata JSON, after "image", before "attributes":
//   "external_url":  "<watchUrl>",
//   "animation_url": "<watchUrl>",
```

Notes / gotchas:
- `Strings.toHexString` emits a **lowercase** address. The Worker normalizes case,
  but keep your route regex case-insensitive (`/^0x[0-9a-fA-F]{40}$/`) and
  checksum with `getAddress()` only where the RPC requires it (strict checksum).
- Keep the renderer **under the 24 KB EIP-170 limit**. The financial-art renderer
  plus this deep-link came in ~20 KB.

Deploy + point the sale at it (the renderer swap is reversible — keep the old
address recorded so you can `setTokenRenderer` back):

```
npx hardhat run scripts/deploy-renderer-v2.ts --network <chain>
# deploys renderer, calls sale.setTokenRenderer(renderer) (OPERATOR_ROLE-gated),
# verifies on the explorer. Record the address in your deployed-*.json.
```

---

## 2. Watch Worker (shared, multi-sale)

A single Cloudflare Worker (`src/index.js`) serving:

| Route | Behavior |
|---|---|
| `GET /` | gallery / landing |
| `GET /<tokenId>` | watch page for the **default** sale |
| `GET /<sale>/<tokenId>` | watch page for any sale |
| `POST /api/unlock` | holder-gated reveal (signature → `ownerOf` + tier check) |

Read path:
1. `readCard()` — `tokenURI(tokenId)` (decode base64 JSON → image + tier from
   `positions()`).
2. `fetchStreams()` — query the DB for active streams of this sale that match this
   token (whole-sale rows have `token_id = null`):
   ```
   /rest/v1/nft_streams?select=*&is_active=eq.true
     &sale_address=eq.<saleLower>
     &or=(token_id.is.null,token_id.eq.<tokenId>)
     &order=created_at.desc
   ```
   **Always lowercase the sale address before querying** — rows are stored lowercase.
3. **Public** streams (`visibility='public'`) embed the player inline
   (e.g. `https://lvpr.tv/?v=<playbackId>`).
4. **Holder-gated** streams (`visibility='holders'`) emit **no** playbackId/url in
   the HTML — only the stream id + `min_tier`. The content is revealed solely by
   `POST /api/unlock`, which recovers the `personal_sign` signer and checks
   `ownerOf(tokenId) == signer && tier >= min_tier` on-chain before returning it.
5. **Premiere** streams swap the player in client-side at `premiere_date` (countdown).

Config (Worker `wrangler.toml`):
```toml
[vars]
SUPABASE_URL     = "https://<your-project>.supabase.co"  # public, non-secret
ARBITRUM_RPC_URL = "https://arb1.arbitrum.io/rpc"        # or your chain RPC
# SUPABASE_SERVICE_KEY is a SECRET — set out of band, never in the repo:
#   echo "$SERVICE_ROLE_KEY" | wrangler secret put SUPABASE_SERVICE_KEY
```
The service-role key lives **only** as a Worker secret; it is what lets the Worker
read holder-gated rows that RLS hides from anon. It must never reach the client.

Deploy: `wrangler deploy` (needs a Cloudflare API token with Workers Scripts:Edit).

---

## 3. Supabase schema (shared project)

Two tables, owner-scoped RLS, public-read only for public/active rows. Gated rows
are reachable **only** through the service-role Worker after an on-chain check.

```sql
-- sale <-> creator binding, written only by the verified creator
create table if not exists public.nft_sale_links (
  sale_address   text primary key,                -- lowercased sale contract
  chain_id       integer not null default 42161,
  user_id        uuid not null references auth.users(id) on delete cascade,
  creator_wallet text not null,                    -- lowercased; == on-chain sale admin
  network_id     uuid,                             -- optional FK to your channels table
  verified_at    timestamptz not null default now(),
  created_at     timestamptz not null default now()
);

-- content attached to a sale's NFTs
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
  min_tier             smallint not null default 0 check (min_tier between 0 and 2),
  token_id             bigint,                       -- null = whole sale; set = one Position
  is_premiere          boolean not null default false,
  premiere_date        timestamptz,
  is_active            boolean not null default true,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now()
);

alter table public.nft_sale_links enable row level security;
alter table public.nft_streams    enable row level security;

-- binding: anyone may read; only the owner (auth.uid()) may write
create policy nft_sale_links_public_read on public.nft_sale_links for select using (true);
create policy nft_sale_links_owner_write on public.nft_sale_links
  for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- streams: anon may read ONLY public+active; gated rows served by service role
create policy nft_streams_public_read on public.nft_streams
  for select using (is_active and visibility = 'public');
create policy nft_streams_owner_all on public.nft_streams
  for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
```

Applying DDL to a hosted Supabase project from a dynamic IP: prefer the **session
pooler** (`aws-1-<region>.pooler.supabase.com:5432`, user `postgres.<project-ref>`)
over the direct `db.<ref>.supabase.co` host, which aggressively rate-limits failed
auth attempts. Note the pooler prefix is `aws-1-` for newer projects.

---

## 4. Creator attach flow (dashboard tab)

The only step that must be a human action. The creator:
1. Connects a wallet and signs a freshness-bounded message (`personal_sign`).
2. Server recovers the signer (`recoverMessageAddress`) and requires it to equal the
   **on-chain sale admin/creator** (e.g. `hasRole(DEFAULT_ADMIN_ROLE, signer)` read
   over the chain RPC) before upserting `nft_sale_links`.
3. Once linked, the creator attaches streams: live `playbackId`, a catalog upload,
   or a private link; choose `public` or `holders + min_tier`; optional premiere
   datetime. Writes go through the owner-scoped server fns (RLS enforces `auth.uid()`).

This keeps signing keys client-side and ensures only the real sale creator can bind
content to a sale.

---

## Clone checklist for a NEW sale

1. **Renderer** — deploy your renderer with `watchUrl` pointing at the shared Worker
   domain; `setTokenRenderer(renderer)` on the new sale; record old + new addresses.
2. **DB** — schema already exists (shared project). Nothing to deploy.
3. **Link** — creator opens the attach tab, signs, verifies → row in `nft_sale_links`.
4. **Attach** — creator adds streams (public and/or holder-gated).
5. **Verify** — open `https://<watch-worker>/<sale>/<tokenId>`; public streams embed,
   gated streams reveal only after `/api/unlock` with an owning wallet.

The Worker, DB schema, and attach UI are all sale-agnostic — only step 1 (a tiny
renderer deploy) and steps 3–4 (creator data) are per-sale.

---

## Security model (summary)

- **RLS is the gate.** Project-wide default grants may show broad table privileges
  for `anon`/`authenticated`; RLS policies (above) are what actually allow/deny REST
  access. Anon can read only public+active rows; writes require `auth.uid()` ownership.
- **Gated content never reaches anon.** Holder-only `playbackId`/`url` are withheld
  from page HTML and returned only by the service-role Worker after `ownerOf` + tier.
- **Creator binding is signature-verified** against the on-chain sale admin.
- **Secrets stay out of the repo**: service-role key = Worker secret; Cloudflare/RPC
  tokens via env, never committed.
