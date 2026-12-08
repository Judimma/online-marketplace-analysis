/* ============================================================================
   PROJECT : Why Customers Don't Come Back - East Africa Marketplace (SIMULATED DATA)
   SCRIPT  : 01 - create database, schemas, staging tables, load the CSVs
   ENGINE  : SQL Server 2017+ (needs BULK INSERT ... FORMAT = 'CSV'), SSMS
   RUN IN  : SSMS, connected to your local instance (Express / Developer is fine)

   BEFORE YOU RUN
   1. Copy the 9 CSV files into a folder, e.g.  C:\DukaOnline\data\raw\
      (the SQL Server SERVICE account must be able to read that folder; if you
       get "Access is denied / Operating system error 5", grant read access to
       that folder or move the files somewhere like C:\Users\Public\)
   2. Edit @data_path below (keep the trailing backslash).

   DESIGN NOTE
   Staging tables are all VARCHAR on purpose. Raw data is landed exactly as it
   arrives, so one bad value can never make the load fail. Types are applied
   later with TRY_CAST in the warehouse build (script 03), and script 02 uses
   the same TRY_CAST logic to measure how dirty the data is.
   ========================================================================== */

IF DB_ID(N'DukaOnline') IS NULL
    CREATE DATABASE DukaOnline;
GO
USE DukaOnline;
GO

-- schemas: stg = raw landing, dq = data-quality results, dw = star schema
IF SCHEMA_ID(N'stg') IS NULL EXEC(N'CREATE SCHEMA stg');
IF SCHEMA_ID(N'dq')  IS NULL EXEC(N'CREATE SCHEMA dq');
IF SCHEMA_ID(N'dw')  IS NULL EXEC(N'CREATE SCHEMA dw');
GO

-- ---------------------------------------------------------------------------
-- Staging tables (re-runnable)
-- ---------------------------------------------------------------------------
DROP TABLE IF EXISTS stg.customers, stg.sellers, stg.products, stg.orders,
                     stg.order_items, stg.payments, stg.reviews, stg.fx_rates, stg.cities;

CREATE TABLE stg.customers   (customer_id VARCHAR(20), phone_hash VARCHAR(40), city VARCHAR(60), country_code VARCHAR(5),
                              signup_date VARCHAR(20), acquisition_channel VARCHAR(40), device_type VARCHAR(40));
CREATE TABLE stg.sellers     (seller_id VARCHAR(20), seller_name VARCHAR(120), city VARCHAR(60), country_code VARCHAR(5),
                              seller_tier VARCHAR(20), joined_date VARCHAR(20));
CREATE TABLE stg.products    (product_id VARCHAR(20), product_name VARCHAR(120), category VARCHAR(60), seller_id VARCHAR(20),
                              base_price_kes VARCHAR(20), weight_kg VARCHAR(20));
CREATE TABLE stg.orders      (order_id VARCHAR(20), customer_id VARCHAR(20), order_date VARCHAR(20), order_status VARCHAR(30),
                              payment_method VARCHAR(40), shipping_fee_local VARCHAR(20), currency_code VARCHAR(5),
                              shipped_date VARCHAR(20), estimated_delivery_date VARCHAR(20), delivered_date VARCHAR(20));
CREATE TABLE stg.order_items (order_id VARCHAR(20), order_item_id VARCHAR(10), product_id VARCHAR(20), seller_id VARCHAR(20),
                              quantity VARCHAR(10), unit_price_local VARCHAR(20), discount_pct VARCHAR(10));
CREATE TABLE stg.payments    (payment_id VARCHAR(20), order_id VARCHAR(20), payment_method VARCHAR(40), payment_status VARCHAR(30),
                              amount_local VARCHAR(20), currency_code VARCHAR(5), payment_date VARCHAR(20));
CREATE TABLE stg.reviews     (review_id VARCHAR(20), order_id VARCHAR(20), review_score VARCHAR(10), review_creation_date VARCHAR(20));
CREATE TABLE stg.fx_rates    (month_start VARCHAR(20), currency_code VARCHAR(5), units_per_usd VARCHAR(20));
CREATE TABLE stg.cities      (city VARCHAR(60), country_code VARCHAR(5), country VARCHAR(40), currency_code VARCHAR(5),
                              city_tier VARCHAR(20), latitude VARCHAR(20), longitude VARCHAR(20));
GO

-- ---------------------------------------------------------------------------
-- Load: one BULK INSERT per file (file name = table name)
-- ---------------------------------------------------------------------------
DECLARE @data_path NVARCHAR(400) = N'C:\DukaOnline\data\raw\';     -- <<< CHANGE THIS (keep trailing \)

DECLARE @t SYSNAME, @sql NVARCHAR(MAX);
DECLARE load_cur CURSOR LOCAL FAST_FORWARD FOR
    SELECT tbl FROM (VALUES (N'cities'), (N'fx_rates'), (N'customers'), (N'sellers'), (N'products'),
                            (N'orders'), (N'order_items'), (N'payments'), (N'reviews')) v(tbl);
OPEN load_cur;
FETCH NEXT FROM load_cur INTO @t;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @sql = N'TRUNCATE TABLE stg.' + QUOTENAME(@t) + N';
                 BULK INSERT stg.' + QUOTENAME(@t) + N'
                 FROM ''' + @data_path + @t + N'.csv''
                 WITH (FORMAT = ''CSV'', FIRSTROW = 2, FIELDTERMINATOR = '','', ROWTERMINATOR = ''0x0a'',
                       CODEPAGE = ''65001'', KEEPNULLS, TABLOCK);';
    PRINT N'Loading ' + @t + N' ...';
    EXEC sys.sp_executesql @sql;
    FETCH NEXT FROM load_cur INTO @t;
END
CLOSE load_cur;
DEALLOCATE load_cur;
GO

-- ---------------------------------------------------------------------------
-- Check the load. Your counts must match the "expected" column.
-- ---------------------------------------------------------------------------
SELECT x.table_name, x.row_count, x.expected,
       CASE WHEN x.row_count = x.expected THEN 'OK' ELSE 'MISMATCH' END AS result
FROM (
    SELECT 'customers'   AS table_name, COUNT(*) AS row_count, 79778  AS expected FROM stg.customers   UNION ALL
    SELECT 'sellers',                   COUNT(*),               400              FROM stg.sellers     UNION ALL
    SELECT 'products',                  COUNT(*),               3143             FROM stg.products    UNION ALL
    SELECT 'orders',                    COUNT(*),               100840           FROM stg.orders      UNION ALL
    SELECT 'order_items',               COUNT(*),               144933           FROM stg.order_items UNION ALL
    SELECT 'payments',                  COUNT(*),               103701           FROM stg.payments    UNION ALL
    SELECT 'reviews',                   COUNT(*),               44270            FROM stg.reviews     UNION ALL
    SELECT 'fx_rates',                  COUNT(*),               96               FROM stg.fx_rates    UNION ALL
    SELECT 'cities',                    COUNT(*),               10               FROM stg.cities
) x;

-- Eyeball a few raw rows (note: everything is text at this stage)
SELECT TOP 5 * FROM stg.orders ORDER BY order_id;
SELECT TOP 5 * FROM stg.customers ORDER BY customer_id;

/* TROUBLESHOOTING
   - "Cannot bulk load because the file ... could not be opened. Operating system error code 5":
       the SQL Server service account cannot read the folder. Grant it read access, or move the files.
   - "Cannot bulk load. ... FORMAT" error: you are on SQL Server 2016 or older. Use SSMS:
       right-click DukaOnline > Tasks > Import Flat File..., and import each CSV into stg.<name>
       with every column as varchar.
   - Row count is off by one or the last column has odd characters: the CSV was re-saved with
       Windows line endings (CRLF). Change ROWTERMINATOR to '0x0d0a' and rerun.
*/
