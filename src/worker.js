import { createClient } from '@supabase/supabase-js';

const HEADERS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET,POST,OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type,Authorization',
  'Content-Type': 'application/json; charset=utf-8'
};
const response = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: HEADERS });
const clean = (value) => String(value ?? '').trim();
const cleanIdentifier = (value) => {
  let s = clean(value);
  // Excel's leading apostrophe is a text-entry marker, not part of the barcode.
  if (s.startsWith("'")) s = s.slice(1);
  // Also unwrap CSV values exported as ="001234".
  const formula = s.match(/^="([\s\S]*)"$/);
  if (formula) s = formula[1];
  return s.trim();
};
const key = (value) => clean(value).toLowerCase().replace(/[^a-z0-9]/g, '');

function mapRow(row) {
  const entries = Object.entries(row || {});
  const pick = (...aliases) => {
    const aliasesSet = new Set(aliases.map(key));
    const match = entries.find(([name, value]) => aliasesSet.has(key(name)) && clean(value) !== '');
    return match ? clean(match[1]) : null;
  };
  return {
    itemNo: cleanIdentifier(pick('Item No', 'ItemNo', 'Item Number', 'SKU')),
    itemBarcode: cleanIdentifier(pick('Item Barcode', 'Barcode', 'EAN', 'UPC')),
    itemName: pick('Item Name', 'ItemName', 'Title', 'Description', 'Product Name'),
    itemClass: pick('Class', 'Item Class'),
    stock: pick('Stock', 'System Stock', 'Qty', 'Quantity'),
    salesIncVat: pick('Sales (Inc VAT)', 'Sales Inc VAT', 'Sales'),
    wac: pick('WAC', 'Weighted Average Cost'),
    cost: pick('Cost', 'Unit Cost', 'Purchase Cost'),
    unit: pick('Unit', 'UOM', 'Base Unit'),
    category: pick('Category'),
    productGroup: pick('Group', 'Product Group')
  };
}
function db(env) {
  const supabaseKey = env.SUPABASE_SECRET_KEY || env.SUPABASE_SERVICE_ROLE_KEY;
  if (!env.SUPABASE_URL || !supabaseKey) throw new Error('Supabase secrets are missing. Configure SUPABASE_URL and SUPABASE_SECRET_KEY.');
  return createClient(env.SUPABASE_URL, supabaseKey, { auth: { persistSession: false, autoRefreshToken: false } });
}
async function runBatch(env, body) {
  const rows = Array.isArray(body.rows) ? body.rows : [];
  if (!rows.length || rows.length > 1000) throw new Error('Batch must contain 1–1,000 rows.');
  const supabase = db(env);
  const mappedRows = rows.map(mapRow);
  const { data, error } = await supabase.rpc('import_itemmaster_batch', {
    p_rows: mappedRows,
    p_source: clean(body.source) || 'MANUAL_UPLOAD',
    p_offset: Number(body.offset || 0),
    p_branch_id: clean(body.branchId) || 'DEFAULT'
  });
  if (error) throw new Error('Supabase batch import failed: ' + error.message);
  return data;
}

async function api(request, env) {
  if (request.method === 'OPTIONS') return new Response(null, { headers: HEADERS });
  if (!env.ADMIN_CODE) return response({ error: 'ADMIN_CODE secret is not configured.' }, 503);
  if (request.headers.get('Authorization') !== `Bearer ${env.ADMIN_CODE}`) return response({ error: 'Unauthorized' }, 401);
  const url = new URL(request.url);
  try {
    if (url.pathname === '/api/health' && request.method === 'GET') {
      const rawKey = env.SUPABASE_SECRET_KEY || env.SUPABASE_SERVICE_ROLE_KEY || '';
      const supabaseKey = String(rawKey).replace(/\s/g, '');
      const rawUrl = String(env.SUPABASE_URL || '').trim();
      if (!rawUrl || !supabaseKey) {
        return response({ ok: false, stage: 'configuration', error: 'Missing SUPABASE_URL or SUPABASE_SECRET_KEY.' }, 503);
      }
      if (/[\r\n]/.test(String(rawKey))) {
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
        upstream = await fetch(baseUrl + '/rest/v1/itemmaster?select=id&limit=1', {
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
    if (url.pathname === '/api/stock/batch' && request.method === 'POST') {
      const body = await request.json();
      const rows = Array.isArray(body.rows) ? body.rows : [];
      if (!rows.length || rows.length > 1000) throw new Error('Batch must contain 1–1,000 rows.');
      const mapped = rows.map(mapRow);
      const { data, error } = await db(env).rpc('update_itemmaster_stock_batch', { p_rows: mapped, p_offset: Number(body.offset || 0) });
      if (error) throw new Error('Stock update failed: ' + error.message);
      return response(data);
    }
    if (url.pathname === '/api/product/update' && request.method === 'POST') {
      const body = await request.json();
      const { data, error } = await db(env).rpc('update_itemmaster_record', { p_id: body.productId, p_item_name: body.itemName ?? null, p_class: body.itemClass ?? null, p_cost: body.cost ?? null, p_sales_inc_vat: body.salesIncVat ?? body.netMrp ?? null, p_wac: body.wac ?? null, p_unit: body.unit ?? null, p_category: body.category ?? null, p_group: body.productGroup ?? null });
      if (error) throw new Error('ItemMaster update failed: ' + error.message);
      return response(data);
    }
    if (url.pathname === '/api/lookup' && request.method === 'GET') {
      const q = cleanIdentifier(url.searchParams.get('q')).toUpperCase();
      if (!q) return response({ error: 'Missing q parameter' }, 400);
      const { data, error } = await db(env).rpc('lookup_itemmaster', { p_identifier: q });
      if (error) throw new Error('ItemMaster lookup failed: ' + error.message);
      if (!data?.found) return response({ found: false });
      const p = data.product;
      return response({ found: true, identifier: q, identifierType: p.item_no && p.item_no.toUpperCase() === q ? 'ITEM_NO' : 'BARCODE', product: { id: p.id, item_name: p.item_name, item_class: p.class, cost: p.cost, net_mrp: p.sales_inc_vat, unit: p.unit, category: p.category, product_group: p.product_group, sales_inc_vat: p.sales_inc_vat, wac: p.wac, item_no: p.item_no, item_barcode: p.item_barcode } });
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
