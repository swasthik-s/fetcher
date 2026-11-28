-- Run this migration once in Supabase SQL Editor.
-- Import batches are processed inside PostgreSQL, avoiding Cloudflare Worker subrequest limits.
create or replace function public.import_product_batch(
  p_rows jsonb,
  p_source text default 'MANUAL_UPLOAD',
  p_offset integer default 0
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
  v_cost numeric(14,4);
  v_unit text;
  v_product_id uuid;
  v_found_id uuid;
  v_match_count integer;
  v_inserted integer := 0;
  v_updated integer := 0;
  v_skipped integer := 0;
  v_errors jsonb := '[]'::jsonb;
  v_row_number integer;
  v_ident record;
  v_owner uuid;
begin
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) < 1 or jsonb_array_length(p_rows) > 1000 then
    raise exception 'p_rows must be an array containing 1–1000 rows';
  end if;

  for r in select value from jsonb_array_elements(p_rows)
  loop
    v_row_number := coalesce(p_offset,0) + v_inserted + v_updated + v_skipped + jsonb_array_length(v_errors) + 2;
    begin
      v_item_no := nullif(btrim(r->>'itemNo'),'');
      v_barcode := nullif(btrim(r->>'barcode'),'');
      v_scale_plu := nullif(btrim(r->>'scalePlu'),'');
      v_name := nullif(btrim(r->>'name'),'');
      v_unit := nullif(btrim(r->>'unit'),'');
      v_cost := case when nullif(btrim(r->>'cost'),'') is null then null
                     else replace(btrim(r->>'cost'),',','.')::numeric(14,4) end;

      if v_item_no is null and v_barcode is null and v_scale_plu is null then
        v_skipped := v_skipped + 1;
        continue;
      end if;

      select count(distinct product_id), min(product_id)
        into v_match_count, v_product_id
      from public.product_identifiers
      where (v_item_no is not null and identifier_type='ITEM_NO' and normalized_value=upper(v_item_no))
         or (v_barcode is not null and identifier_type='BARCODE' and normalized_value=upper(v_barcode))
         or (v_scale_plu is not null and identifier_type='SCALE_PLU' and normalized_value=upper(v_scale_plu));

      if v_match_count > 1 then
        raise exception 'Provided identifiers already belong to different products';
      elsif v_match_count = 0 then
        insert into public.products(item_name,cost,unit,source,source_updated_at,updated_at)
        values(v_name,v_cost,v_unit,coalesce(p_source,'MANUAL_UPLOAD'),now(),now())
        returning id into v_product_id;
        v_inserted := v_inserted + 1;
      else
        update public.products
        set item_name=coalesce(v_name,item_name),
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
    'skipped',v_skipped,
    'errors',v_errors
  );
end;
$$;

revoke all on function public.import_product_batch(jsonb,text,integer) from public, anon, authenticated;
grant execute on function public.import_product_batch(jsonb,text,integer) to service_role;
