-- Fetcher schema: canonical product records plus many-to-one identifiers and stock snapshots.
create extension if not exists pgcrypto;

create table if not exists public.products (
  id uuid primary key default gen_random_uuid(),
  item_name text,
  item_class text,
  net_mrp numeric(14,4),
  sales_inc_vat numeric(14,4),
  wac numeric(14,4),
  category text,
  product_group text,
  cost numeric(14,4),
  unit text,
  source text,
  source_updated_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Additive migration for projects that already created the earlier schema.
alter table public.products add column if not exists item_class text;
alter table public.products add column if not exists net_mrp numeric(14,4);
alter table public.products add column if not exists sales_inc_vat numeric(14,4);
alter table public.products add column if not exists wac numeric(14,4);
alter table public.products add column if not exists category text;
alter table public.products add column if not exists product_group text;

create table if not exists public.product_identifiers (
  id bigint generated always as identity primary key,
  product_id uuid not null references public.products(id) on delete cascade,
  identifier_type text not null check (identifier_type in ('ITEM_NO','BARCODE','SCALE_PLU')),
  identifier_value text not null,
  normalized_value text generated always as (upper(btrim(identifier_value))) stored,
  created_at timestamptz not null default now(),
  unique (identifier_type, normalized_value)
);

create index if not exists idx_product_identifiers_lookup
  on public.product_identifiers(identifier_type, normalized_value);
create index if not exists idx_products_name
  on public.products using gin (to_tsvector('simple', coalesce(item_name,'')));

-- Current stock is kept separately from product master data.
create table if not exists public.inventory_snapshot (
  id bigint generated always as identity primary key,
  product_id uuid not null references public.products(id) on delete cascade,
  branch_id text not null default 'DEFAULT',
  system_stock numeric(18,4) not null,
  source text,
  snapshot_at timestamptz not null default now(),
  unique(product_id, branch_id)
);
create index if not exists idx_inventory_snapshot_branch on public.inventory_snapshot(branch_id);

create table if not exists public.import_jobs (
  id uuid primary key default gen_random_uuid(),
  file_name text not null,
  source_type text not null default 'PRODUCT_MASTER',
  status text not null default 'PROCESSING',
  rows_received integer not null default 0,
  rows_inserted integer not null default 0,
  rows_updated integer not null default 0,
  rows_skipped integer not null default 0,
  error_count integer not null default 0,
  started_at timestamptz not null default now(),
  finished_at timestamptz
);

create table if not exists public.import_errors (
  id bigint generated always as identity primary key,
  import_job_id uuid not null references public.import_jobs(id) on delete cascade,
  row_number integer,
  message text not null,
  row_data jsonb,
  created_at timestamptz not null default now()
);

alter table public.products enable row level security;
alter table public.product_identifiers enable row level security;
alter table public.inventory_snapshot enable row level security;
alter table public.import_jobs enable row level security;
alter table public.import_errors enable row level security;
