-- Fetcher bulk ItemMaster import (50,000 rows per request)
-- Run this once in Supabase SQL Editor before deploying the updated Worker.
-- Existing public.itemmaster records are preserved.

create extension if not exists pgcrypto;

-- Fast matching on normalized barcode and Item No.
create index if not exists itemmaster_barcode_norm_idx
  on public.itemmaster (upper(btrim(item_barcode)))
  where item_barcode is not null and btrim(item_barcode) <> '';

create index if not exists itemmaster_itemno_norm_idx
  on public.itemmaster (upper(btrim(item_no)))
  where item_no is not null and btrim(item_no) <> '';

create or replace function public.parse_import_numeric(p_value text)
returns numeric
language plpgsql
immutable
as $fn$
declare
  s text := btrim(coalesce(p_value, ''));
  last_dot integer;
  last_comma integer;
begin
  if s = '' then return null; end if;
  if left(s,1) = '(' and right(s,1) = ')' then
    s := '-' || substr(s,2,length(s)-2);
  end if;
  s := regexp_replace(s, '[^0-9,.-]', '', 'g');
  if s in ('', '-', '.', ',') then return null; end if;

  if position('.' in s) > 0 and position(',' in s) > 0 then
    last_dot := length(s) - strpos(reverse(s), '.') + 1;
    last_comma := length(s) - strpos(reverse(s), ',') + 1;
    if last_dot > last_comma then
      s := replace(s, ',', '');
    else
      s := replace(s, '.', '');
      s := replace(s, ',', '.');
    end if;
  elsif position(',' in s) > 0 then
    last_comma := length(s) - strpos(reverse(s), ',') + 1;
    if length(s) - last_comma = 3 then
      s := replace(s, ',', '');
    else
      s := replace(s, ',', '.');
    end if;
  elsif length(s) - length(replace(s, '.', '')) > 1 then
    last_dot := length(s) - strpos(reverse(s), '.') + 1;
    s := replace(substr(s,1,last_dot-1), '.', '') || substr(s,last_dot);
  end if;
  return s::numeric;
exception when others then
  raise exception 'Invalid numeric value: "%"', p_value;
end;
$fn$;

create or replace function public.import_itemmaster_batch(
  p_rows jsonb,
  p_source text default 'ITEMMASTER',
  p_offset integer default 0
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_received integer;
  v_inserted integer := 0;
  v_updated integer := 0;
  v_skipped integer := 0;
  v_conflict_count integer := 0;
begin
  if jsonb_typeof(p_rows) <> 'array' then
    raise exception 'p_rows must be a JSON array';
  end if;

  v_received := jsonb_array_length(p_rows);
  if v_received < 1 or v_received > 50000 then
    raise exception 'Batch must contain 1 to 50,000 rows';
  end if;

  create temporary table if not exists fetcher_itemmaster_stage (
    source_row integer,
    item_barcode text,
    item_no text,
    item_name text,
    class text,
    stock_text text,
    cost_text text,
    sales_text text,
    wac_text text,
    unit text,
    category text,
    product_group text
  ) on commit drop;

  truncate table fetcher_itemmaster_stage;

  insert into fetcher_itemmaster_stage (
    source_row, item_barcode, item_no, item_name, class,
    stock_text, cost_text, sales_text, wac_text,
    unit, category, product_group
  )
  select
    ordinality::integer,
    nullif(btrim(regexp_replace(coalesce(x."itemBarcode",''), '^''', '')), ''),
    nullif(btrim(regexp_replace(coalesce(x."itemNo",''), '^''', '')), ''),
    nullif(btrim(x."itemName"), ''),
    nullif(btrim(x."itemClass"), ''),
    nullif(btrim(x.stock), ''),
    nullif(btrim(x.cost), ''),
    nullif(btrim(x."salesIncVat"), ''),
    nullif(btrim(x.wac), ''),
    nullif(btrim(x.unit), ''),
    nullif(btrim(x.category), ''),
    nullif(btrim(x."productGroup"), '')
  from jsonb_array_elements(p_rows) with ordinality as a(value, ordinality)
  cross join lateral jsonb_to_record(a.value) as x(
    "itemBarcode" text, "itemNo" text, "itemName" text, "itemClass" text,
    stock text, cost text, "salesIncVat" text, wac text,
    unit text, category text, "productGroup" text
  );

  select count(*) into v_skipped
  from fetcher_itemmaster_stage
  where item_barcode is null and item_no is null;

  -- Refuse ambiguous identifiers that point to two different existing products.
  select count(*) into v_conflict_count
  from fetcher_itemmaster_stage s
  join public.itemmaster b
    on s.item_barcode is not null
   and upper(btrim(b.item_barcode)) = upper(s.item_barcode)
  join public.itemmaster n
    on s.item_no is not null
   and upper(btrim(n.item_no)) = upper(s.item_no)
  where b.id <> n.id;

  if v_conflict_count > 0 then
    raise exception '% rows have a barcode and Item No that point to different existing products; resolve these before importing this batch', v_conflict_count;
  end if;

  -- Collapse duplicate identifiers inside the uploaded batch, keeping the last row.
  create temporary table fetcher_itemmaster_dedup on commit drop as
  select distinct on (
    coalesce('B:' || upper(item_barcode), 'I:' || upper(item_no))
  ) *
  from fetcher_itemmaster_stage
  where item_barcode is not null or item_no is not null
  order by
    coalesce('B:' || upper(item_barcode), 'I:' || upper(item_no)),
    source_row desc;

  -- Update existing products in one set-based operation.
  with matched as (
    select distinct on (t.id)
      t.id, s.*
    from public.itemmaster t
    join fetcher_itemmaster_dedup s
      on (s.item_barcode is not null
          and upper(btrim(t.item_barcode)) = upper(s.item_barcode))
      or (s.item_no is not null
          and upper(btrim(t.item_no)) = upper(s.item_no))
    order by t.id, s.source_row desc
  )
  update public.itemmaster t
  set
    item_barcode = coalesce(m.item_barcode, t.item_barcode),
    item_no = coalesce(m.item_no, t.item_no),
    item_name = coalesce(m.item_name, t.item_name),
    class = coalesce(m.class, t.class),
    stock = coalesce(public.parse_import_numeric(m.stock_text), t.stock),
    cost = coalesce(public.parse_import_numeric(m.cost_text), t.cost),
    sales_inc_vat = coalesce(public.parse_import_numeric(m.sales_text), t.sales_inc_vat),
    wac = coalesce(public.parse_import_numeric(m.wac_text), t.wac),
    unit = coalesce(m.unit, t.unit),
    category = coalesce(m.category, t.category),
    product_group = coalesce(m.product_group, t.product_group),
    updated_at = now()
  from matched m
  where t.id = m.id;

  get diagnostics v_updated = row_count;

  -- Insert only rows that do not match an existing product.
  insert into public.itemmaster (
    item_barcode, item_no, item_name, class, stock, cost,
    sales_inc_vat, wac, unit, category, product_group
  )
  select
    s.item_barcode, s.item_no, s.item_name, s.class,
    public.parse_import_numeric(s.stock_text),
    public.parse_import_numeric(s.cost_text),
    public.parse_import_numeric(s.sales_text),
    public.parse_import_numeric(s.wac_text),
    s.unit, s.category, s.product_group
  from fetcher_itemmaster_dedup s
  where not exists (
    select 1
    from public.itemmaster t
    where
      (s.item_barcode is not null
       and upper(btrim(t.item_barcode)) = upper(s.item_barcode))
      or
      (s.item_no is not null
       and upper(btrim(t.item_no)) = upper(s.item_no))
  );

  get diagnostics v_inserted = row_count;

  return jsonb_build_object(
    'received', v_received,
    'inserted', v_inserted,
    'updated', v_updated,
    'skipped', v_skipped,
    'errors', '[]'::jsonb,
    'source', coalesce(p_source, 'ITEMMASTER'),
    'offset', coalesce(p_offset, 0)
  );
end;
$fn$;

revoke all on function public.import_itemmaster_batch(jsonb,text,integer)
  from public, anon, authenticated;
grant execute on function public.import_itemmaster_batch(jsonb,text,integer)
  to service_role;
