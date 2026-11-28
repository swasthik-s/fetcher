# Fetcher

A minimal Cloudflare Pages + Worker upload tool for importing CSV/XLSX product data into Supabase.

## Architecture

- **Pages** serves the static upload UI from `public/`.
- **Worker** validates uploads and imports rows in bounded batches.
- **Supabase Postgres** stores canonical products and identifiers.
- Supabase service-role credentials are Worker secrets only; never expose them in browser code.

## First deployment

1. Create a Supabase project.
2. Run `supabase/schema.sql` in the Supabase SQL Editor.
3. Install dependencies: `npm install`.
4. Configure Worker secrets:
   ```sh
   npx wrangler secret put SUPABASE_URL
   npx wrangler secret put SUPABASE_SERVICE_ROLE_KEY
   npx wrangler secret put ADMIN_TOKEN
   ```
5. Deploy: `npm run deploy`.

The UI accepts CSV initially. XLSX parsing is included in the browser via SheetJS. Files are parsed in the browser and sent as batches; the Worker validates and writes each batch. For very large workbooks, use CSV for more predictable memory use.

## Import contract

Expected columns are flexible and mapped by header aliases:
- Item No / ItemNo
- Item Barcode / Barcode
- Item Name / Title / Description
- Cost
- Unit
- Scale Item No / PLU

At least one identifier (Item No, barcode, or scale PLU) is required per product row.

Imports upsert products and identifiers. Blank identifiers are ignored. Conflicting identifiers are reported as row errors rather than silently reassigned.

## Security

The initial version uses a single admin token for the upload interface. Configure a long random `ADMIN_TOKEN` secret and paste it into the UI. The Worker does not return the service-role key. Add Supabase Auth / role-based access before making this a multi-user admin system.
