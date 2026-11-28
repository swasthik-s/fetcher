-- Prepare a text-only staging table for direct CSV import from Supabase Table Editor.
-- IMPORTANT: import the CSV into itemmaster_raw, never directly into products.
-- Text columns preserve values such as 1,149.00 without numeric parsing failures.

create table if not exists public.itemmaster_raw (
  "Item Barcode" text,
  "Item No" text,
  "Item Name" text,
  "Class" text,
  "Stock" text,
  "Net MRP2" text,
  "Unit" text,
  "Cost" text,
  "Category" text,
  "Group" text
);

-- If the earlier draft staging table was created with "Net MRP", retain it
-- for compatibility and add the actual source header "Net MRP2".
alter table public.itemmaster_raw add column if not exists "Net MRP2" text;

-- Force every imported source column to text, even if the table was previously
-- created with inferred numeric types. Existing numeric values are converted
-- to text before the next import.
alter table public.itemmaster_raw
  alter column "Item Barcode" type text using "Item Barcode"::text,
  alter column "Item No" type text using "Item No"::text,
  alter column "Item Name" type text using "Item Name"::text,
  alter column "Class" type text using "Class"::text,
  alter column "Stock" type text using "Stock"::text,
  alter column "Net MRP2" type text using "Net MRP2"::text,
  alter column "Unit" type text using "Unit"::text,
  alter column "Cost" type text using "Cost"::text,
  alter column "Category" type text using "Category"::text,
  alter column "Group" type text using "Group"::text;

