-- Fetcher schema: canonical product records plus many-to-one identifiers.
create extension if not exists pgcrypto;

create table if not exists public.products (
  id uuid primary key default gen_random_uuid(),
  item_name text,
  cost numeric(14,4),
  unit text,
  source text,
  source_updated_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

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

-- Keep direct client access disabled. Worker uses service-role credentials.
alter table public.products enable row level security;
alter table public.product_identifiers enable row level security;
alter table public.import_jobs enable row level security;
alter table public.import_errors enable row level security;
