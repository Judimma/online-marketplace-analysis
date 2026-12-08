/* ============================================================================
   SCRIPT 02 - data quality profiling on the RAW staging tables
   Writes one row per check into dq.check_results, then shows the scoreboard.
   Nothing is modified here: this script only measures. The fixes are applied
   (and documented) in script 03 when the star schema is built.
   Counts are on RAW rows, so a duplicated order row is counted as a row.
   ========================================================================== */
USE DukaOnline;
GO

DROP TABLE IF EXISTS dq.check_results;
CREATE TABLE dq.check_results (
    check_id    INT IDENTITY(1,1) PRIMARY KEY,
    table_name  VARCHAR(40),
    check_name  VARCHAR(140),
    issue_rows  INT,
    total_rows  INT,
    severity    VARCHAR(10),          -- High = breaks metrics, Medium = distorts them, Low = cosmetic
    checked_at  DATETIME2 DEFAULT SYSDATETIME()
);
GO

-- ============================== ORDERS =====================================
INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'orders', 'Duplicate rows (same order_id appears more than once)',
       COUNT(*) - COUNT(DISTINCT order_id), COUNT(*), 'High'
FROM stg.orders;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'orders', 'order_date is not a valid date',
       SUM(CASE WHEN TRY_CAST(order_date AS DATE) IS NULL THEN 1 ELSE 0 END), COUNT(*), 'High'
FROM stg.orders;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'orders', 'order_date outside expected window 2024-01-01 .. 2025-12-31',
       SUM(CASE WHEN TRY_CAST(order_date AS DATE) NOT BETWEEN '2024-01-01' AND '2025-12-31' THEN 1 ELSE 0 END), COUNT(*), 'Medium'
FROM stg.orders;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'orders', 'delivered_date is earlier than shipped_date',
       SUM(CASE WHEN TRY_CAST(NULLIF(delivered_date, '') AS DATE) < TRY_CAST(NULLIF(shipped_date, '') AS DATE) THEN 1 ELSE 0 END),
       COUNT(*), 'High'
FROM stg.orders;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'orders', 'estimated_delivery_date is missing',
       SUM(CASE WHEN NULLIF(estimated_delivery_date, '') IS NULL THEN 1 ELSE 0 END), COUNT(*), 'Medium'
FROM stg.orders;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'orders', 'status delivered/returned but delivered_date is empty',
       SUM(CASE WHEN order_status IN ('delivered', 'returned') AND NULLIF(delivered_date, '') IS NULL THEN 1 ELSE 0 END),
       COUNT(*), 'High'
FROM stg.orders;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'orders', 'delivered_date filled on a canceled / failed / in-transit order',
       SUM(CASE WHEN order_status IN ('canceled', 'failed_delivery', 'in_transit', 'processing')
                 AND NULLIF(delivered_date, '') IS NOT NULL THEN 1 ELSE 0 END), COUNT(*), 'High'
FROM stg.orders;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'orders', 'order_status not in the known list',
       SUM(CASE WHEN order_status NOT IN ('delivered', 'returned', 'failed_delivery', 'canceled', 'in_transit', 'processing')
                  OR order_status IS NULL THEN 1 ELSE 0 END), COUNT(*), 'High'
FROM stg.orders;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'orders', 'customer_id has no match in customers (orphan)',
       (SELECT COUNT(*) FROM stg.orders o
         WHERE NOT EXISTS (SELECT 1 FROM stg.customers c WHERE c.customer_id = o.customer_id)),
       (SELECT COUNT(*) FROM stg.orders), 'High';

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'orders', 'order has no payment row (distinct orders)',
       (SELECT COUNT(DISTINCT o.order_id) FROM stg.orders o
         WHERE NOT EXISTS (SELECT 1 FROM stg.payments p WHERE p.order_id = o.order_id)),
       (SELECT COUNT(DISTINCT order_id) FROM stg.orders), 'Medium';

-- ============================== ORDER ITEMS ================================
INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'order_items', 'unit_price_local is zero, negative or not numeric',
       SUM(CASE WHEN TRY_CAST(unit_price_local AS DECIMAL(18,2)) IS NULL
                  OR TRY_CAST(unit_price_local AS DECIMAL(18,2)) <= 0 THEN 1 ELSE 0 END), COUNT(*), 'High'
FROM stg.order_items;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'order_items', 'order_id has no match in orders (orphan)',
       (SELECT COUNT(*) FROM stg.order_items i
         WHERE NOT EXISTS (SELECT 1 FROM stg.orders o WHERE o.order_id = i.order_id)),
       (SELECT COUNT(*) FROM stg.order_items), 'High';

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'order_items', 'product_id has no match in products (orphan)',
       (SELECT COUNT(*) FROM stg.order_items i
         WHERE NOT EXISTS (SELECT 1 FROM stg.products p WHERE p.product_id = i.product_id)),
       (SELECT COUNT(*) FROM stg.order_items), 'High';

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'order_items', 'quantity or discount_pct not valid (qty < 1, discount outside 0-90)',
       SUM(CASE WHEN TRY_CAST(quantity AS INT) IS NULL OR TRY_CAST(quantity AS INT) < 1
                  OR TRY_CAST(discount_pct AS DECIMAL(5,2)) IS NULL
                  OR TRY_CAST(discount_pct AS DECIMAL(5,2)) NOT BETWEEN 0 AND 90 THEN 1 ELSE 0 END), COUNT(*), 'Medium'
FROM stg.order_items;

-- ====================== RECONCILIATION: items + shipping vs payment ==========
-- Does what the customer paid equal the sum of the lines plus shipping?
-- (tolerance of 5 local-currency units absorbs per-line rounding)
;WITH it AS (
    SELECT order_id,
           SUM(ROUND(TRY_CAST(unit_price_local AS DECIMAL(18,2)) * TRY_CAST(quantity AS INT)
                     * (1 - TRY_CAST(discount_pct AS DECIMAL(5,2)) / 100.0), 0)) AS items_total
    FROM stg.order_items GROUP BY order_id
), o AS (
    SELECT DISTINCT order_id, TRY_CAST(shipping_fee_local AS DECIMAL(18,2)) AS ship FROM stg.orders
), p AS (
    SELECT order_id, MAX(TRY_CAST(amount_local AS DECIMAL(18,2))) AS paid FROM stg.payments GROUP BY order_id
)
INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'orders+items+payments', 'payment amount <> items total + shipping (off by more than 5)',
       SUM(CASE WHEN ABS(it.items_total + o.ship - p.paid) > 5 THEN 1 ELSE 0 END), COUNT(*), 'High'
FROM o JOIN it ON it.order_id = o.order_id JOIN p ON p.order_id = o.order_id;

-- ============================== CUSTOMERS ==================================
INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'customers', 'duplicate accounts: same phone_hash on more than one customer_id',
       COUNT(*) - COUNT(DISTINCT phone_hash), COUNT(*), 'High'
FROM stg.customers;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'customers', 'city spelling not identical to reference list (case, spaces, hyphens)',
       (SELECT COUNT(*) FROM stg.customers c
         WHERE c.city COLLATE Latin1_General_BIN2 NOT IN (SELECT city COLLATE Latin1_General_BIN2 FROM stg.cities)
            OR DATALENGTH(c.city) <> DATALENGTH(LTRIM(RTRIM(c.city)))),
       (SELECT COUNT(*) FROM stg.customers), 'Medium';

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'customers', 'signup_date is not a valid date',
       SUM(CASE WHEN TRY_CAST(signup_date AS DATE) IS NULL THEN 1 ELSE 0 END), COUNT(*), 'High'
FROM stg.customers;

-- ============================== REVIEWS ====================================
INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'reviews', 'review_score outside 1-5 (or not a number)',
       SUM(CASE WHEN TRY_CAST(review_score AS INT) IS NULL OR TRY_CAST(review_score AS INT) NOT BETWEEN 1 AND 5 THEN 1 ELSE 0 END),
       COUNT(*), 'Medium'
FROM stg.reviews;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'reviews', 'review exists for a CANCELED order (item was never delivered)',
       (SELECT COUNT(*) FROM stg.reviews r
         WHERE EXISTS (SELECT 1 FROM stg.orders o WHERE o.order_id = r.order_id AND o.order_status = 'canceled')),
       (SELECT COUNT(*) FROM stg.reviews), 'Medium';

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'reviews', 'more than one review for the same order',
       COUNT(*) - COUNT(DISTINCT order_id), COUNT(*), 'Low'
FROM stg.reviews;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'reviews', 'review dated before the order was placed',
       SUM(CASE WHEN TRY_CAST(r.review_creation_date AS DATE) < TRY_CAST(o.order_date AS DATE) THEN 1 ELSE 0 END),
       COUNT(*), 'Medium'
FROM stg.reviews r JOIN (SELECT DISTINCT order_id, order_date FROM stg.orders) o ON o.order_id = r.order_id;

-- ============================== PAYMENTS / PRODUCTS / SELLERS ==============
INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'payments', 'payment_status not in the known list',
       SUM(CASE WHEN payment_status NOT IN ('captured', 'failed', 'refunded', 'cod_collected', 'cod_not_collected', 'pending_cod')
                  OR payment_status IS NULL THEN 1 ELSE 0 END), COUNT(*), 'Medium'
FROM stg.payments;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'payments', 'orders with more than one payment row (retries: expected, handle in model)',
       COUNT(*) - COUNT(DISTINCT order_id), COUNT(*), 'Low'
FROM stg.payments;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'products', 'base_price_kes missing or <= 0',
       SUM(CASE WHEN TRY_CAST(base_price_kes AS INT) IS NULL OR TRY_CAST(base_price_kes AS INT) <= 0 THEN 1 ELSE 0 END),
       COUNT(*), 'Medium'
FROM stg.products;

INSERT dq.check_results (table_name, check_name, issue_rows, total_rows, severity)
SELECT 'sellers', 'seller city missing or not in reference list',
       (SELECT COUNT(*) FROM stg.sellers s
         WHERE NOT EXISTS (SELECT 1 FROM stg.cities c WHERE c.city = s.city)),
       (SELECT COUNT(*) FROM stg.sellers), 'Medium';
GO

-- ============================================================================
-- SCOREBOARD: problems first, biggest first
-- ============================================================================
SELECT table_name, check_name, issue_rows, total_rows,
       CAST(100.0 * issue_rows / NULLIF(total_rows, 0) AS DECIMAL(7,3)) AS pct_of_rows,
       severity,
       CASE WHEN issue_rows = 0 THEN 'PASS' ELSE 'ISSUE' END AS result
FROM dq.check_results
ORDER BY CASE WHEN issue_rows = 0 THEN 1 ELSE 0 END,
         CASE severity WHEN 'High' THEN 1 WHEN 'Medium' THEN 2 ELSE 3 END,
         issue_rows DESC;

-- ============================================================================
-- DRILL-DOWN: look at real examples before deciding on a fix
-- (run these one at a time)
-- ============================================================================
-- delivered before shipped
--SELECT TOP 10 order_id, order_status, order_date, shipped_date, estimated_delivery_date, delivered_date
-- FROM stg.orders
--WHERE TRY_CAST(NULLIF(delivered_date,'') AS DATE) < TRY_CAST(NULLIF(shipped_date,'') AS DATE);

--duplicated orders
-- SELECT order_id, COUNT(*) AS copies FROM stg.orders GROUP BY order_id HAVING COUNT(*) > 1;

-- duplicate accounts: who are they and when did each account order?
-- SELECT TOP 20 c.phone_hash, c.customer_id, c.signup_date, MIN(o.order_date) AS first_order, COUNT(o.order_id) AS orders
-- FROM stg.customers c LEFT JOIN stg.orders o ON o.customer_id = c.customer_id
-- WHERE c.phone_hash IN (SELECT phone_hash FROM stg.customers GROUP BY phone_hash HAVING COUNT(*) > 1)
-- GROUP BY c.phone_hash, c.customer_id, c.signup_date ORDER BY c.phone_hash, c.signup_date;

-- city spellings that do not match the reference list
-- SELECT '[' + city + ']' AS city_raw, COUNT(*) AS customers FROM stg.customers
-- WHERE city COLLATE Latin1_General_BIN2 NOT IN (SELECT city COLLATE Latin1_General_BIN2 FROM stg.cities)
--    OR DATALENGTH(city) <> DATALENGTH(LTRIM(RTRIM(city)))
-- GROUP BY city ORDER BY customers DESC;

-- bad prices
-- SELECT TOP 10 * FROM stg.order_items WHERE TRY_CAST(unit_price_local AS DECIMAL(18,2)) <= 0;

/* ============================================================================
   TREATMENT DECISIONS (applied in script 03 - write these into your README)
   ----------------------------------------------------------------------------
   Duplicate order rows ........ keep one row per order_id (ROW_NUMBER, rn = 1)
   Duplicate accounts .......... customer dimension is one row per PERSON (phone_hash);
                                 every source customer_id maps to that person, so repeat
                                 behaviour is measured per person, not per account
   delivered < shipped ......... keep raw dates, set has_date_anomaly = 1 and leave delivery
                                 metrics (days_to_deliver, days_late, is_late) NULL
   missing estimated date ...... keep order, delivery-lateness metrics NULL
   orders without payment ...... keep order, payment_status_final = 'unknown'
   zero/negative item price .... keep the line, is_valid_price = 0, line revenue = 0,
                                 order flagged has_price_issue
   city spelling variants ...... match on country_code + trimmed, hyphen-normalised name
   score outside 1-5 ........... review_score set to NULL
   review on canceled order .... review ignored
   multiple payment rows ....... one final status per order (non-failed row wins) plus a
                                 had_failed_payment_attempt flag
   ============================================================================ */
