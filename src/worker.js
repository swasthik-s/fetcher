import { createClient } from '@supabase/supabase-js';

const CORS_HEADERS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET,POST,OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type,Authorization',
  'Content-Type': 'application/json; charset=utf-8'
};
const json = (data, status = 200) => new Response(JSON.stringify(data), { status, headers: CORS_HEADERS });
const normalize = (v) => String(v ?? '').trim();
const headerKey = (v) => normalize(v).toLowerCase().replace(/[^a-z0-9]/g, '');

function mapRow(row) {
  const pairs = Object.entries(row || {});
  const find = (...aliases) => {
    const wanted = new Set(aliases.map(headerKey));
    const pair = pairs.find(([key, value]) => wanted.has(headerKey(key)) && normalize(value) !== '');
    return pair ? normalize(pair[1]) : null;
  };
  return {
    item_no: find('Item No', 'ItemNo', 'Item Number', 'SKU'),
    barcode: find('Item Barcode', 'Barcode', 'EAN', 'UPC'),
    scale_plu: find('Scale Item No', 'Scale ItemNo', 'PLU', 'Scale PLU'),
    item_name: find('Item Name', 'ItemName', 'Title', 'Description', 'Product Name'),
    cost: find('Cost', 'Unit Cost', 'Purchase Cost'),
    unit: find('Unit', 'UOM', 'Base Unit')
  };
}

function getSupabase(env) {
  if (!env.SUPABASE_URL || !env.SUPABASE_SERVICE_ROLE_KEY) throw new Error('Supabase is not configured. Add Worker secrets.');
  return createClient(env.SUPABASE_URL, env.SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });
}

async function importBatch(env, body) {
  const supabase = getSupabase(env);
  const rows = Array.isArray(body.rows) ? body.rows : [];
  if (!rows.length || rows.length > 500) throw new Error('Each batch must contain 1–500 rows.');
  let inserted = 0, updated = 0, skipped = 0;
  const errors = [];
  for (let i = 0; i < rows.length; i++) {
    const mapped = mapRow(rows[i]);
    const identifiers = [
      ['ITEM_NO', mapped.item_no],
      ['BARCODE', mapped.barcode],
      ['SCALE_PLU', mapped.scale_plu]
    ].filter(([, value]) => value);
    if (!identifiers.length) { skipped++; continue; }

    let productId = null;
    for (const [type, value] of identifiers) {
      const { data, error } = await supabase.from('product_identifiers')
        .select('product_id').eq('identifier_type', type).eq('normalized_value', value.toUpperCase()).maybeSingle();
      if (error) { errors.push({ row: body.offset + i + 1, message: error.message }); break; }
      if (data?.product_id) { productId = data.product_id; break; }
    }
    if (errors.length && errors[errors.length - 1].row === body.offset + i + 1) continue;

    const productPayload = {
      item_name: mapped.item_name,
      cost: mapped.cost && Number.isFinite(Number(mapped.cost.replace(',', '.'))) ? Number(mapped.cost.replace(',', '.')) : null,
      unit: mapped.unit,
      source: body.source || 'MANUAL_UPLOAD',
      source_updated_at: new Date().toISOString(),
      updated_at: new Date().toISOString()
    };
    let saved;
    if (productId) {
      const result = await supabase.from('products').update(productPayload).eq('id', productId).select('id').single();
      if (result.error) { errors.push({ row: body.offset + i + 1, message: result.error.message }); continue; }
      saved = result.data; updated++;
    } else {
      const result = await supabase.from('products').insert(productPayload).select('id').single();
      if (result.error) { errors.push({ row: body.offset + i + 1, message: result.error.message }); continue; }
      saved = result.data; inserted++;
    }
    for (const [type, value] of identifiers) {
      const result = await supabase.from('product_identifiers').upsert(
        { product_id: saved.id, identifier_type: type, identifier_value: value },
        { onConflict: 'identifier_type,normalized_value', ignoreDuplicates: false }
      );
      if (result.error) errors.push({ row: body.offset + i + 1, message: result.error.message });
    }
  }
  return { received: rows.length, inserted, updated, skipped, errors };
}

async function handleApi(request, env) {
  const url = new URL(request.url);
  if (request.method === 'OPTIONS') return new Response(null, { headers: CORS_HEADERS });
  if (!env.ADMIN_TOKEN) return json({ error: 'ADMIN_TOKEN secret is not configured.' }, 503);
  if (request.headers.get('Authorization') !== `Bearer ${env.ADMIN_TOKEN}`) return json({ error: 'Unauthorized' }, 401);

  if (url.pathname === '/api/health' && request.method === 'GET') {
    try {
      const sb = getSupabase(env);
      const { error } = await sb.from('products').select('id', { head: true, count: 'exact' });
      if (error) throw error;
      return json({ ok: true, database: 'connected' });
    } catch (e) { return json({ ok: false, error: e.message }, 500); }
  }
  if (url.pathname === '/api/import/batch' && request.method === 'POST') {
    try {
      const body = await request.json();
      return json(await importBatch(env, body));
    } catch (e) { return json({ error: e.message }, 400); }
  }
  if (url.pathname === '/api/lookup' && request.method === 'GET') {
    try {
      const q = normalize(url.searchParams.get('q'));
      if (!q) return json({ error: 'Missing q parameter' }, 400);
      const sb = getSupabase(env);
      const types = ['ITEM_NO','BARCODE','SCALE_PLU'];
      for (const type of types) {
        const { data, error } = await sb.from('product_identifiers')
          .select('identifier_type,identifier_value,products(id,item_name,cost,unit)')
          .eq('identifier_type', type).eq('normalized_value', q.toUpperCase()).maybeSingle();
        if (error) throw error;
        if (data) return json({ found: true, identifier: data.identifier_value, identifierType: data.identifier_type, product: data.products });
      }
      return json({ found: false });
    } catch (e) { return json({ error: e.message }, 500); }
  }
  return json({ error: 'Not found' }, 404);
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname.startsWith('/api/')) return handleApi(request, env);
    return env.ASSETS.fetch(request);
  }
};
