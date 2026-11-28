-- Fetcher operational tools: stock-only updates and controlled product edits.
-- Run once in Supabase SQL Editor.

create or replace function public.update_stock_batch(
  p_rows jsonb,
  p_branch_id text default 'DEFAULT',
  p_source text default 'STOCK_UPLOAD',
  p_offset integer default 0
)
returns jsonb
language plpgsql
security definer
set search_path=public
as $$
declare
  r jsonb;
  v_item_no text;
  v_barcode text;
  v_scale_plu text;
  v_stock numeric(18,4);
  v_product_id uuid;
  v_matches integer;
  v_row integer := 0;
  v_updated integer := 0;
  v_unknown integer := 0;
  v_errors jsonb := '[]'::jsonb;
begin
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows)<1 or jsonb_array_length(p_rows)>1000 then
    raise exception 'p_rows must contain 1–1000 rows';
  end if;
  for r in select value from jsonb_array_elements(p_rows) loop
    v_row:=v_row+1;
    begin
      v_item_no:=nullif(btrim(r->>'itemNo'),'');
      v_barcode:=nullif(btrim(r->>'barcode'),'');
      v_scale_plu:=nullif(btrim(r->>'scalePlu'),'');
      if nullif(btrim(r->>'stock'),'') is null then
        v_errors:=v_errors||jsonb_build_array(jsonb_build_object('row',coalesce(p_offset,0)+v_row+1,'reason','Stock quantity is blank'));
        continue;
      end if;
      v_stock:=public.parse_import_numeric(r->>'stock')::numeric(18,4);
      select count(distinct product_id),(array_agg(distinct product_id))[1]
        into v_matches,v_product_id
      from public.product_identifiers
      where (v_item_no is not null and identifier_type='ITEM_NO' and normalized_value=upper(v_item_no))
         or (v_barcode is not null and identifier_type='BARCODE' and normalized_value=upper(v_barcode))
         or (v_scale_plu is not null and identifier_type='SCALE_PLU' and normalized_value=upper(v_scale_plu));
      if v_matches=0 then
        v_unknown:=v_unknown+1;
        v_errors:=v_errors||jsonb_build_array(jsonb_build_object('row',coalesce(p_offset,0)+v_row+1,'reason','Product identifier not found','status','unknown'));
      elsif v_matches>1 then
        v_errors:=v_errors||jsonb_build_array(jsonb_build_object('row',coalesce(p_offset,0)+v_row+1,'reason','Identifiers match different products'));
      else
        insert into public.inventory_snapshot(product_id,branch_id,system_stock,source,snapshot_at)
        values(v_product_id,coalesce(nullif(btrim(p_branch_id),''),'DEFAULT'),v_stock,p_source,now())
        on conflict(product_id,branch_id) do update
          set system_stock=excluded.system_stock,source=excluded.source,snapshot_at=now();
        v_updated:=v_updated+1;
      end if;
    exception when others then
      v_errors:=v_errors||jsonb_build_array(jsonb_build_object('row',coalesce(p_offset,0)+v_row+1,'reason',sqlerrm));
    end;
  end loop;
  return jsonb_build_object('received',jsonb_array_length(p_rows),'stock_updated',v_updated,'unknown',v_unknown,'errors',v_errors);
end;
$$;

create or replace function public.update_product_record(
  p_product_id uuid,
  p_item_name text default null,
  p_item_class text default null,
  p_cost numeric default null,
  p_net_mrp numeric default null,
  p_unit text default null,
  p_category text default null,
  p_product_group text default null
)
returns jsonb
language plpgsql
security definer
set search_path=public
as $$
declare v_count integer;
begin
  update public.products set
    item_name=coalesce(p_item_name,item_name),
    item_class=coalesce(p_item_class,item_class),
    cost=coalesce(p_cost,cost),
    net_mrp=coalesce(p_net_mrp,net_mrp),
    unit=coalesce(p_unit,unit),
    category=coalesce(p_category,category),
    product_group=coalesce(p_product_group,product_group),
    updated_at=now()
  where id=p_product_id;
  get diagnostics v_count=row_count;
  if v_count=0 then raise exception 'Product not found'; end if;
  return jsonb_build_object('updated',true,'product_id',p_product_id);
end;
$$;

revoke all on function public.update_stock_batch(jsonb,text,text,integer) from public,anon,authenticated;
grant execute on function public.update_stock_batch(jsonb,text,text,integer) to service_role;
revoke all on function public.update_product_record(uuid,text,text,numeric,numeric,text,text,text) from public,anon,authenticated;
grant execute on function public.update_product_record(uuid,text,text,numeric,numeric,text,text,text) to service_role;
