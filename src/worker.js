import { createClient } from '@supabase/supabase-js';

const HEADERS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET,POST,OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type,Authorization',
  'Content-Type': 'application/json; charset=utf-8'
};
const response = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: HEADERS });
const clean = (value) => String(value ?? '').trim();
const key = (value) => clean(value).toLowerCase().replace(/[^a-z0-9]/g, '');

function mapRow(row) {
  const entries = Object.entries(row || {});
  const pick = (...aliases) => {
    const aliasesSet = new Set(aliases.map(key));
    const match = entries.find(([name, value]) => aliasesSet.has(key(name)) && clean(value) !== '');
    return match ? clean(match[1]) : null;
  };
  return {
    itemNo: pick('Item No', 'ItemNo', 'Item Number', 'SKU'),
    barcode: pick('Item Barcode', 'Barcode', 'EAN', 'UPC'),
    scalePlu: pick('Scale Item No', 'Scale ItemNo', 'PLU', 'Scale PLU'),
    name: pick('Item Name', 'ItemName', 'Title', 'Description', 'Product Name'),
    cost: pick('Cost', 'Unit Cost', 'Purchase Cost'),
    unit: pick('Unit', 'UOM', 'Base Unit')
  };
}
function db(env) {
  const supabaseKey = env.SUPABASE_SECRET_KEY || env.SUPABASE_SERVICE_ROLE_KEY;
  if (!env.SUPABASE_URL || !supabaseKey) throw new Error('Supabase secrets are missing. Configure SUPABASE_URL and SUPABASE_SECRET_KEY.');
  return createClient(env.SUPABASE_URL, supabaseKey, { auth: { persistSession: false, autoRefreshToken: false } });
}
async function runBatch(env, body) {
  const rows = Array.isArray(body.rows) ? body.rows : [];
  if (!rows.length || rows.length > 250) throw new Error('Batch must contain 1–250 rows.');
  const supabase = db(env);
  const results = [];
  for (let index = 0; index < rows.length; index++) {
    const rowNumber = Number(body.offset || 0) + index + 2;
    const item = mapRow(rows[index]);
    const ids = [['ITEM_NO', item.itemNo], ['BARCODE', item.barcode], ['SCALE_PLU', item.scalePlu]].filter(([, value]) => value);
    if (!ids.length) { results.push({ row: rowNumber, status: 'skipped', reason: 'No identifier' }); continue; }
    const normalized = ids.map(([type, value]) => ({ type, value, normalized: value.toUpperCase() }));

    // Resolve every supplied identifier and reject a row if they point to different products.
    const matches = new Set();
    for (const identifier of normalized) {
      const { data, error } = await supabase.from('product_identifiers')
        .select('product_id')
        .eq('identifier_type', identifier.type)
        .eq('normalized_value', identifier.normalized)
        .maybeSingle();
      if (error) throw new Error('Lookup failed on row ' + rowNumber + ': ' + error.message);
      if (data?.product_id) matches.add(data.product_id);
    }
    if (matches.size > 1) {
      results.push({ row: rowNumber, status: 'error', reason: 'Provided identifiers already belong to different products; resolve the conflict first.' });
      continue;
    }
    const existingId = [...matches][0] || null;
    const parsedCost = item.cost ? Number(item.cost.replace(/,/g, '.')) : null;
    const payload = {
      item_name: item.name,
      cost: Number.isFinite(parsedCost) ? parsedCost : null,
      unit: item.unit,
      source: clean(body.source) || 'MANUAL_UPLOAD',
      source_updated_at: new Date().toISOString(),
      updated_at: new Date().toISOString()
    };
    let product;
    if (existingId) {
      const { data, error } = await supabase.from('products').update(payload).eq('id', existingId).select('id').single();
      if (error) { results.push({ row: rowNumber, status: 'error', reason: error.message }); continue; }
      product = data;
    } else {
      const { data, error } = await supabase.from('products').insert(payload).select('id').single();
      if (error) { results.push({ row: rowNumber, status: 'error', reason: error.message }); continue; }
      product = data;
    }

    let identifierError = null;
    for (const identifier of normalized) {
      const { data: owner, error: ownerError } = await supabase.from('product_identifiers')
        .select('product_id').eq('identifier_type', identifier.type)
        .eq('normalized_value', identifier.normalized).maybeSingle();
      if (ownerError) { identifierError = ownerError.message; break; }
      if (owner && owner.product_id !== product.id) {
        identifierError = identifier.type + ' ' + identifier.value + ' already belongs to another product';
        break;
      }
      if (!owner) {
        const { error } = await supabase.from('product_identifiers').insert({
          product_id: product.id, identifier_type: identifier.type, identifier_value: identifier.value
        });
        if (error) { identifierError = error.message; break; }
      }
    }
    if (identifierError) results.push({ row: rowNumber, status: 'error', reason: identifierError });
    else results.push({ row: rowNumber, status: existingId ? 'updated' : 'inserted' });
  }
  return {
    received: rows.length,
    inserted: results.filter(x => x.status === 'inserted').length,
    updated: results.filter(x => x.status === 'updated').length,
    skipped: results.filter(x => x.status === 'skipped').length,
    errors: results.filter(x => x.status === 'error')
  };
}
async function api(request, env) {
  if (request.method === 'OPTIONS') return new Response(null, { headers: HEADERS });
  if (!env.ADMIN_CODE) return response({ error: 'ADMIN_CODE secret is not configured.' }, 503);
  if (request.headers.get('Authorization') !== `Bearer ${env.ADMIN_CODE}`) return response({ error: 'Unauthorized' }, 401);
  const url = new URL(request.url);
  try {
    if (url.pathname === '/api/health' && request.method === 'GET') {
      const rawKey = env.SUPABASE_SECRET_KEY || env.SUPABASE_SERVICE_ROLE_KEY || '';
      const supabaseKey = String(rawKey).replace(/\\s/g, '');
      const rawUrl = String(env.SUPABASE_URL || '').trim();
      if (!rawUrl || !supabaseKey) {
        return response({ ok: false, stage: 'configuration', error: 'Missing SUPABASE_URL or SUPABASE_SECRET_KEY.' }, 503);
      }
      if (/[\\r\\n]/.test(String(rawKey).trim())) {
        return response({ ok: false, stage: 'configuration', error: 'SUPABASE_SECRET_KEY contains line breaks. Re-enter it as one uninterrupted value in Cloudflare.' }, 503);
      }
      if (!supabaseKey.startsWith('sb_secret_')) {
        return response({ ok: false, stage: 'configuration', error: 'SUPABASE_SECRET_KEY must be the full sb_secret_ key, not the publishable key.' }, 503);
      }
      let baseUrl;
      try { baseUrl = new URL(rawUrl).origin; }
      catch { return response({ ok: false, stage: 'configuration', error: 'SUPABASE_URL is not a valid URL.' }, 503); }
      let upstream;
      try {
        upstream = await fetch(baseUrl + '/rest/v1/products?select=id&limit=1', {
          method: 'GET',
          headers: { apikey: supabaseKey, Accept: 'application/json' }
        });
      } catch (networkError) {
        return response({ ok: false, stage: 'network', error: networkError?.message || String(networkError) }, 502);
      }
      const bodyText = await upstream.text();
      if (!upstream.ok) {
        return response({
          ok: false,
          stage: 'supabase',
          status: upstream.status,
          error: bodyText.slice(0, 1800) || upstream.statusText || 'Supabase returned an empty error response'
        }, 502);
      }
      return response({ ok: true, database: 'connected', check: 'products table readable' });
    }
    if (url.pathname === '/api/import/batch' && request.method === 'POST') {
      const body = await request.json();
      return response(await runBatch(env, body));
    }
    if (url.pathname === '/api/lookup' && request.method === 'GET') {
      const q = clean(url.searchParams.get('q')).toUpperCase();
      if (!q) return response({ error: 'Missing q parameter' }, 400);
      const supabase = db(env);
      const types = ['ITEM_NO', 'BARCODE', 'SCALE_PLU'];
      for (const type of types) {
        const { data, error } = await supabase.from('product_identifiers')
          .select('identifier_type,identifier_value,products(id,item_name,cost,unit)')
          .eq('identifier_type', type).eq('normalized_value', q).maybeSingle();
        if (error) throw error;
        if (data) return response({ found: true, identifier: data.identifier_value, identifierType: data.identifier_type, product: data.products });
      }
      return response({ found: false });
    }
    return response({ error: 'Not found' }, 404);
  } catch (error) {
    console.error('Fetcher API error:', error);
    const details = {
      message: error?.message || error?.error_description || (typeof error === 'string' ? error : null),
      code: error?.code || null,
      details: error?.details || null,
      hint: error?.hint || null,
      name: error?.name || null
    };
    const message = [details.message, details.code && 'Code: ' + details.code, details.details, details.hint && 'Hint: ' + details.hint].filter(Boolean).join(' | ') || JSON.stringify(error);
    return response({ error: message || 'Unknown server error', details }, 500);
  }
}
export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname.startsWith('/api/')) return api(request, env);
    return env.ASSETS.fetch(request);
  }
};
