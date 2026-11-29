-- Run this migration in Supabase SQL Editor.
-- Normalize common numeric formats such as 1,300.00, 1.300,00 and 1.300.00.
create or replace function public.parse_import_numeric(p_value text)
returns numeric
language plpgsql
immutable
as $fn$
declare
  s text := btrim(coalesce(p_value,''));
  last_dot integer;
  last_comma integer;
  decimal_pos integer;
  decimals integer;
begin
  if s = '' then return null; end if;

  -- Parentheses indicate a negative amount.
  if left(s,1)='(' and right(s,1)=')' then
    s := '-' || substr(s,2,length(s)-2);
  end if;

  -- Remove spaces, currency labels/symbols; preserve digits, separators and minus.
  s := regexp_replace(s, '[^0-9,.-]', '', 'g');
  if s = '' or s = '-' then return null; end if;

  last_dot := nullif(length(s) - length(replace(s,'.','')),0);
  last_comma := nullif(length(s) - length(replace(s,',','')),0);

  if position('.' in s) > 0 and position(',' in s) > 0 then
    -- Whichever separator appears last is the decimal separator.
    decimal_pos := greatest(
      coalesce(length(s) - strpos(reverse(s),'.') + 1,0),
      coalesce(length(s) - strpos(reverse(s),',') + 1,0)
    );
    if substring(s from decimal_pos for 1)='.' then
      s := replace(substr(s,1,decimal_pos-1),',','') || '.' || replace(substr(s,decimal_pos+1),'.','');
    else
      s := replace(substr(s,1,decimal_pos-1),'.','') || '.' || replace(substr(s,decimal_pos+1),',','');
    end if;
  elsif position('.' in s) > 0 or position(',' in s) > 0 then
    if position('.' in s) > 0 then
      decimal_pos := length(s) - strpos(reverse(s),'.') + 1;
      decimals := length(s) - decimal_pos;
      if length(s) - length(replace(s,'.','')) > 1 then
        s := replace(substr(s,1,decimal_pos-1),'.','') || '.' || substr(s,decimal_pos+1);
      elsif decimals = 3 then
        s := replace(s,'.','');
      else
        s := replace(s,',','');
      end if;
    else
      decimal_pos := length(s) - strpos(reverse(s),',') + 1;
      decimals := length(s) - decimal_pos;
      if length(s) - length(replace(s,',','')) > 1 then
        s := replace(substr(s,1,decimal_pos-1),',','') || '.' || substr(s,decimal_pos+1);
      elsif decimals = 3 then
        s := replace(s,',','');
      else
        s := replace(s,',','.');
      end if;
    end if;
  end if;

  return s::numeric;
exception when others then
  raise exception 'Invalid numeric value: "%"', p_value;
end;
$fn$;

-- Imports the latest ItemMaster headers:
-- Item Barcode, Item No, Item Name, Class, Stock, Net MRP, Unit, Cost, Category, Group.
-- Product attributes are stored in products; Stock is stored separately in inventory_snapshot.

alter table public.products add column if not exists item_class text;
alter table public.products add column if not exists net_mrp numeric(14,4);
alter table public.products add column if not exists sales_inc_vat numeric(14,4);
alter table public.products add column if not exists wac numeric(14,4);
alter table public.products add column if not exists category text;
alter table public.products add column if not exists product_group text;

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

create or replace function public.import_product_batch(
  p_rows jsonb,
  p_source text default 'ITEMMASTER',
  p_offset integer default 0,
  p_branch_id text default 'DEFAULT'
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r jsonb;
  v_item_no text;
  v_barcode text;
  v_scale_plu text;
  v_name text;
  v_class text;
  v_category text;
  v_group text;
  v_cost numeric(14,4);
  v_net_mrp numeric(14,4);
  v_sales_inc_vat numeric(14,4);
  v_wac numeric(14,4);
  v_stock numeric(18,4);
  v_unit text;
  v_product_id uuid;
  v_match_count integer;
  v_inserted integer := 0;
  v_updated integer := 0;
  v_stock_updated integer := 0;
  v_skipped integer := 0;
  v_errors jsonb := '[]'::jsonb;
  v_row_number integer;
  v_row_index integer := 0;
  v_ident record;
  v_owner uuid;
begin
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) < 1 or jsonb_array_length(p_rows) > 1000 then
    raise exception 'p_rows must be an array containing 1–1000 rows';
  end if;

  for r in select value from jsonb_array_elements(p_rows)
  loop
    v_row_index := v_row_index + 1;
    v_row_number := coalesce(p_offset,0) + v_row_index + 1;
    begin
      v_item_no := nullif(btrim(r->>'itemNo'),'');
      v_barcode := nullif(btrim(r->>'barcode'),'');
      v_scale_plu := nullif(btrim(r->>'scalePlu'),'');
      v_name := nullif(btrim(r->>'name'),'');
      v_class := nullif(btrim(r->>'itemClass'),'');
      v_category := nullif(btrim(r->>'category'),'');
      v_group := nullif(btrim(r->>'productGroup'),'');
      v_unit := nullif(btrim(r->>'unit'),'');
      v_cost := case when nullif(btrim(r->>'cost'),'') is null then null else public.parse_import_numeric(r->>'cost')::numeric(14,4) end;
      v_net_mrp := case when nullif(btrim(r->>'netMrp'),'') is null then null else public.parse_import_numeric(r->>'netMrp')::numeric(14,4) end;
      v_sales_inc_vat := case when nullif(btrim(r->>'salesIncVat'),'') is null then null else public.parse_import_numeric(r->>'salesIncVat')::numeric(14,4) end;
      v_wac := case when nullif(btrim(r->>'wac'),'') is null then null else public.parse_import_numeric(r->>'wac')::numeric(14,4) end;
      v_stock := case when nullif(btrim(r->>'stock'),'') is null then null else public.parse_import_numeric(r->>'stock')::numeric(18,4) end;

      if v_item_no is null and v_barcode is null and v_scale_plu is null then
        v_skipped := v_skipped + 1;
        continue;
      end if;

      select count(distinct product_id), (array_agg(distinct product_id))[1]
        into v_match_count, v_product_id
      from public.product_identifiers
      where (v_item_no is not null and identifier_type='ITEM_NO' and normalized_value=upper(v_item_no))
         or (v_barcode is not null and identifier_type='BARCODE' and normalized_value=upper(v_barcode))
         or (v_scale_plu is not null and identifier_type='SCALE_PLU' and normalized_value=upper(v_scale_plu));

      if v_match_count > 1 then
        raise exception 'Provided identifiers already belong to different products';
      elsif v_match_count = 0 then
        insert into public.products(item_name,item_class,net_mrp,sales_inc_vat,wac,category,product_group,cost,unit,source,source_updated_at,updated_at)
        values(v_name,v_class,v_net_mrp,v_sales_inc_vat,v_wac,v_category,v_group,v_cost,v_unit,coalesce(p_source,'ITEMMASTER'),now(),now())
        returning id into v_product_id;
        v_inserted := v_inserted + 1;
      else
        update public.products
        set item_name=coalesce(v_name,item_name),
            item_class=coalesce(v_class,item_class),
            net_mrp=coalesce(v_net_mrp,net_mrp),
            sales_inc_vat=coalesce(v_sales_inc_vat,sales_inc_vat),
            wac=coalesce(v_wac,wac),
            category=coalesce(v_category,category),
            product_group=coalesce(v_group,product_group),
            cost=coalesce(v_cost,cost),
            unit=coalesce(v_unit,unit),
            source=coalesce(p_source,source),
            source_updated_at=now(),
            updated_at=now()
        where id=v_product_id;
        v_updated := v_updated + 1;
      end if;

      for v_ident in
        select 'ITEM_NO'::text as typ, v_item_no as val where v_item_no is not null
        union all select 'BARCODE', v_barcode where v_barcode is not null
        union all select 'SCALE_PLU', v_scale_plu where v_scale_plu is not null
      loop
        select product_id into v_owner
        from public.product_identifiers
        where identifier_type=v_ident.typ and normalized_value=upper(v_ident.val)
        limit 1;

        if v_owner is not null and v_owner <> v_product_id then
          raise exception '% % already belongs to another product', v_ident.typ, v_ident.val;
        elsif v_owner is null then
          insert into public.product_identifiers(product_id,identifier_type,identifier_value)
          values(v_product_id,v_ident.typ,v_ident.val);
        end if;
        v_owner := null;
      end loop;

      -- Import the Stock column as an initial/current snapshot when it is present.
      -- A blank Stock cell never overwrites an existing quantity.
      if v_stock is not null then
        insert into public.inventory_snapshot(product_id,branch_id,system_stock,source,snapshot_at)
        values(v_product_id,coalesce(nullif(btrim(p_branch_id),''),'DEFAULT'),v_stock,coalesce(p_source,'ITEMMASTER'),now())
        on conflict(product_id,branch_id) do update
          set system_stock=excluded.system_stock,
              source=excluded.source,
              snapshot_at=now();
        v_stock_updated := v_stock_updated + 1;
      end if;
    exception when others then
      v_errors := v_errors || jsonb_build_array(jsonb_build_object(
        'row',v_row_number,'status','error','reason',sqlerrm
      ));
    end;
  end loop;

  return jsonb_build_object(
    'received',jsonb_array_length(p_rows),
    'inserted',v_inserted,
    'updated',v_updated,
    'stock_updated',v_stock_updated,
    'skipped',v_skipped,
    'errors',v_errors
  );
end;
$$;

revoke all on function public.import_product_batch(jsonb,text,integer,text) from public, anon, authenticated;
grant execute on function public.import_product_batch(jsonb,text,integer,text) to service_role;
