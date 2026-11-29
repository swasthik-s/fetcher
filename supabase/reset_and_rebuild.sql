-- Fetcher: destructive clean rebuild for the supplied 11-column XLSX.
-- WARNING: This drops the old product schema and ALL its data.

begin;

drop function if exists public.import_product_batch(jsonb,text,integer,text) cascade;
drop function if exists public.update_stock_batch(jsonb,text,text,integer) cascade;
drop function if exists public.update_product_record(uuid,text,text,numeric,numeric,text,text,text) cascade;
drop function if exists public.parse_import_numeric(text) cascade;

drop view if exists public."ItemMaster" cascade;
drop table if exists public.import_errors cascade;
drop table if exists public.import_jobs cascade;
drop table if exists public.inventory_snapshot cascade;
drop table if exists public.product_identifiers cascade;
drop table if exists public.products cascade;
drop table if exists public.itemmaster cascade;

create extension if not exists pgcrypto;

create table public.itemmaster (
  id uuid primary key default gen_random_uuid(),
  item_barcode text,
  item_no text,
  item_name text,
  class text,
  stock numeric(18,4),
  cost numeric(14,4),
  sales_inc_vat numeric(14,4),
  wac numeric(14,4),
  unit text,
  category text,
  product_group text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index itemmaster_barcode_uq
  on public.itemmaster (upper(btrim(item_barcode)))
  where nullif(btrim(item_barcode),'') is not null;
create unique index itemmaster_item_no_uq
  on public.itemmaster (upper(btrim(item_no)))
  where nullif(btrim(item_no),'') is not null;
create index itemmaster_name_idx
  on public.itemmaster using gin (to_tsvector('simple', coalesce(item_name,'')));

-- AppSheet-friendly view with the source column labels.
create view public."ItemMaster" as
select
  id as "ProductID",
  item_barcode as "Item Barcode",
  item_no as "Item No",
  item_name as "Item Name",
  class as "Class",
  stock as "Stock",
  cost as "Cost",
  sales_inc_vat as "Sales (Inc VAT)",
  wac as "WAC",
  unit as "Unit",
  category as "Category",
  product_group as "Group"
from public.itemmaster;

create table public.import_jobs (
  id uuid primary key default gen_random_uuid(),
  file_name text not null,
  source_type text not null default 'ITEMMASTER',
  status text not null default 'PROCESSING',
  rows_received integer not null default 0,
  rows_inserted integer not null default 0,
  rows_updated integer not null default 0,
  rows_skipped integer not null default 0,
  error_count integer not null default 0,
  started_at timestamptz not null default now(),
  finished_at timestamptz
);

create table public.import_errors (
  id bigint generated always as identity primary key,
  import_job_id uuid references public.import_jobs(id) on delete cascade,
  row_number integer,
  message text not null,
  row_data jsonb,
  created_at timestamptz not null default now()
);

create or replace function public.parse_import_numeric(p_value text)
returns numeric
language plpgsql immutable
as $$fn$
declare
  s text := btrim(coalesce(p_value,''));
  decimal_pos integer;
  decimals integer;
begin
  if s = '' then return null; end if;
  if left(s,1)='(' and right(s,1)=')' then s := '-' || substr(s,2,length(s)-2); end if;
  s := regexp_replace(s, '[^0-9,.-]', '', 'g');
  if s in ('','-','.') then return null; end if;

  if position('.' in s)>0 and position(',' in s)>0 then
    if strpos(reverse(s),'.') < strpos(reverse(s),',') then
      decimal_pos := length(s)-strpos(reverse(s),'.')+1;
      s := replace(substr(s,1,decimal_pos-1),',','') || '.' || replace(substr(s,decimal_pos+1),'.','');
    else
      decimal_pos := length(s)-strpos(reverse(s),',')+1;
      s := replace(substr(s,1,decimal_pos-1),'.','') || '.' || replace(substr(s,decimal_pos+1),',','');
    end if;
  elsif position(',' in s)>0 then
    decimal_pos := length(s)-strpos(reverse(s),',')+1;
    decimals := length(s)-decimal_pos;
    if decimals=3 then s := replace(s,',',''); else s := replace(s,',','.'); end if;
  elsif position('.' in s)>0 then
    decimal_pos := length(s)-strpos(reverse(s),'.')+1;
    decimals := length(s)-decimal_pos;
    if length(s)-length(replace(s,'.',''))>1 or decimals=3 then s := replace(s,'.',''); end if;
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
set search_path = public
as $$
declare
  r jsonb;
  v_barcode text; v_item_no text; v_name text; v_class text;
  v_unit text; v_category text; v_group text;
  v_stock numeric(18,4); v_cost numeric(14,4);
  v_sales numeric(14,4); v_wac numeric(14,4);
  v_id uuid; v_count integer; v_inserted integer:=0;
  v_updated integer:=0; v_skipped integer:=0;
  v_errors jsonb:='[]'::jsonb; v_i integer:=0; v_row integer;
begin
  if jsonb_typeof(p_rows)<>'array' or jsonb_array_length(p_rows)<1 or jsonb_array_length(p_rows)>1000 then
    raise exception 'Batch must contain 1–1,000 rows';
  end if;

  for r in select value from jsonb_array_elements(p_rows) loop
    v_i:=v_i+1; v_row:=coalesce(p_offset,0)+v_i+1;
    begin
      v_barcode:=nullif(btrim(r->>'itemBarcode'),'');
      v_item_no:=nullif(btrim(r->>'itemNo'),'');
      v_name:=nullif(btrim(r->>'itemName'),'');
      v_class:=nullif(btrim(r->>'itemClass'),'');
      v_unit:=nullif(btrim(r->>'unit'),'');
      v_category:=nullif(btrim(r->>'category'),'');
      v_group:=nullif(btrim(r->>'productGroup'),'');
      v_stock:=case when nullif(btrim(r->>'stock'),'') is null then null else public.parse_import_numeric(r->>'stock')::numeric(18,4) end;
      v_cost:=case when nullif(btrim(r->>'cost'),'') is null then null else public.parse_import_numeric(r->>'cost')::numeric(14,4) end;
      v_sales:=case when nullif(btrim(r->>'salesIncVat'),'') is null then null else public.parse_import_numeric(r->>'salesIncVat')::numeric(14,4) end;
      v_wac:=case when nullif(btrim(r->>'wac'),'') is null then null else public.parse_import_numeric(r->>'wac')::numeric(14,4) end;

      if v_barcode is null and v_item_no is null then
        v_skipped:=v_skipped+1; continue;
      end if;

      select count(distinct id), min(id) into v_count,v_id
      from public.itemmaster
      where (v_barcode is not null and upper(btrim(item_barcode))=upper(v_barcode))
         or (v_item_no is not null and upper(btrim(item_no))=upper(v_item_no));

      if v_count>1 then raise exception 'Barcode and Item No match different existing records'; end if;

      if v_count=0 then
        insert into public.itemmaster(item_barcode,item_no,item_name,class,stock,cost,sales_inc_vat,wac,unit,category,product_group)
        values(v_barcode,v_item_no,v_name,v_class,v_stock,v_cost,v_sales,v_wac,v_unit,v_category,v_group)
        returning id into v_id;
        v_inserted:=v_inserted+1;
      else
        update public.itemmaster set
          item_barcode=coalesce(v_barcode,item_barcode),
          item_no=coalesce(v_item_no,item_no),
          item_name=coalesce(v_name,item_name),
          class=coalesce(v_class,class),
          stock=coalesce(v_stock,stock),
          cost=coalesce(v_cost,cost),
          sales_inc_vat=coalesce(v_sales,sales_inc_vat),
          wac=coalesce(v_wac,wac),
          unit=coalesce(v_unit,unit),
          category=coalesce(v_category,category),
          product_group=coalesce(v_group,product_group),
          updated_at=now()
        where id=v_id;
        v_updated:=v_updated+1;
      end if;
    exception when others then
      v_errors:=v_errors||jsonb_build_array(jsonb_build_object('row',v_row,'status','error','reason',sqlerrm));
    end;
  end loop;

  return jsonb_build_object('received',jsonb_array_length(p_rows),'inserted',v_inserted,'updated',v_updated,'skipped',v_skipped,'errors',v_errors);
end;
$$;

create or replace function public.update_itemmaster_stock_batch(
  p_rows jsonb,
  p_offset integer default 0
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r jsonb; v_barcode text; v_item_no text; v_stock numeric(18,4);
  v_count integer; v_id uuid; v_updated integer:=0; v_missing integer:=0;
  v_errors jsonb:='[]'::jsonb; v_i integer:=0; v_row integer;
begin
  if jsonb_typeof(p_rows)<>'array' or jsonb_array_length(p_rows)<1 or jsonb_array_length(p_rows)>1000 then
    raise exception 'Batch must contain 1–1,000 rows';
  end if;
  for r in select value from jsonb_array_elements(p_rows) loop
    v_i:=v_i+1; v_row:=coalesce(p_offset,0)+v_i+1;
    begin
      v_barcode:=nullif(btrim(r->>'itemBarcode'),'');
      v_item_no:=nullif(btrim(r->>'itemNo'),'');
      if nullif(btrim(r->>'stock'),'') is null then raise exception 'Stock is blank'; end if;
      v_stock:=public.parse_import_numeric(r->>'stock')::numeric(18,4);
      select count(distinct id),min(id) into v_count,v_id from public.itemmaster
      where (v_barcode is not null and upper(btrim(item_barcode))=upper(v_barcode))
         or (v_item_no is not null and upper(btrim(item_no))=upper(v_item_no));
      if v_count=0 then v_missing:=v_missing+1;
      elsif v_count>1 then raise exception 'Barcode and Item No match different records';
      else update public.itemmaster set stock=v_stock,updated_at=now() where id=v_id; v_updated:=v_updated+1;
      end if;
    exception when others then
      v_errors:=v_errors||jsonb_build_array(jsonb_build_object('row',v_row,'status','error','reason',sqlerrm));
    end;
  end loop;
  return jsonb_build_object('received',jsonb_array_length(p_rows),'updated',v_updated,'not_found',v_missing,'errors',v_errors);
end;
$$;

create or replace function public.lookup_itemmaster(p_identifier text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_item public.itemmaster%rowtype;
begin
  select * into v_item from public.itemmaster
  where upper(btrim(item_no))=upper(btrim(p_identifier))
     or upper(btrim(item_barcode))=upper(btrim(p_identifier))
  limit 1;
  if not found then return jsonb_build_object('found',false); end if;
  return jsonb_build_object('found',true,'product',to_jsonb(v_item));
end;
$$;

create or replace function public.update_itemmaster_record(
  p_id uuid,
  p_item_name text default null,
  p_class text default null,
  p_cost numeric default null,
  p_sales_inc_vat numeric default null,
  p_wac numeric default null,
  p_unit text default null,
  p_category text default null,
  p_group text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.itemmaster set
    item_name = coalesce(p_item_name, item_name),
    class = coalesce(p_class, class),
    cost = coalesce(p_cost, cost),
    sales_inc_vat = coalesce(p_sales_inc_vat, sales_inc_vat),
    wac = coalesce(p_wac, wac),
    unit = coalesce(p_unit, unit),
    category = coalesce(p_category, category),
    product_group = coalesce(p_group, product_group),
    updated_at = now()
  where id = p_id;

  if not found then
    raise exception 'ItemMaster record not found';
  end if;

  return jsonb_build_object('updated', true, 'id', p_id);
end;
$$;

revoke all on function public.import_itemmaster_batch(jsonb,text,integer) from public, anon, authenticated;
revoke all on function public.update_itemmaster_stock_batch(jsonb,integer) from public, anon, authenticated;
revoke all on function public.lookup_itemmaster(text) from public, anon, authenticated;
revoke all on function public.update_itemmaster_record(uuid,text,text,numeric,numeric,numeric,text,text,text) from public, anon, authenticated;

grant execute on function public.import_itemmaster_batch(jsonb,text,integer) to service_role;
grant execute on function public.update_itemmaster_stock_batch(jsonb,integer) to service_role;
grant execute on function public.lookup_itemmaster(text) to service_role;
grant execute on function public.update_itemmaster_record(uuid,text,text,numeric,numeric,numeric,text,text,text) to service_role;

alter table public.itemmaster enable row level security;
alter table public.import_jobs enable row level security;
alter table public.import_errors enable row level security;

commit;
